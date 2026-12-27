import Foundation

/// One file-system change reported by FSEvents, reduced to what Parity needs to know.
public struct FileChange: Sendable, Hashable {
    public enum Kind: Sendable, Hashable {
        /// Created, removed or renamed (APFS clones and moves included).
        case structural
        /// File contents written.
        case contentModified
        /// Only attributes changed (xattrs, Finder info, ownership): never affects a scan.
        case metadataOnly
        /// FSEvents dropped or coalesced events below this path: the snapshot can't be trusted.
        case mustRescan
    }

    public var path: String
    public var isDirectory: Bool
    public var kind: Kind

    public init(path: String, isDirectory: Bool, kind: Kind) {
        self.path = path
        self.isDirectory = isDirectory
        self.kind = kind
    }
}

extension ProjectScanner {
    public enum UpdateOutcome: Sendable {
        /// No change touched a tracked file.
        case unchanged
        case updated(ProjectSnapshot)
        /// The set of sessions may have changed, or events were lost: run `scan` instead.
        case needsFullScan
    }

    /// Applies FSEvents changes to `snapshot`, re-reading only the paths that changed. The result is the
    /// same as a full `scan` of the snapshot's sessions would produce (file order aside).
    public static func apply(_ changes: [FileChange], to snapshot: ProjectSnapshot, store: IndexStore?,
                             now: Date = Date()) -> UpdateOutcome {
        var touched: [String: SessionRef] = [:]
        var dirs: [String: SessionRef] = [:]

        for change in changes {
            if change.kind == .mustRescan { return .needsFullScan }
            let path = normalize(change.path)
            let name = (path as NSString).lastPathComponent

            if name.lowercased().hasSuffix(".cosessiondb") {
                guard change.kind == .structural else { continue }  // Capture One rewrites its database constantly
                if sessionSetChanged(near: path, sessions: snapshot.sessions) { return .needsFullScan }
                continue
            }

            guard let session = session(containing: path, in: snapshot.sessions) else {
                // A folder appearing in a project root may be a new (or copied-in) session.
                if change.isDirectory, change.kind == .structural { return .needsFullScan }
                continue
            }
            if path == session.url.path {
                if change.kind == .structural { return .needsFullScan }  // the session itself moved or vanished
                continue
            }
            guard isTracked(path, in: session) else { continue }

            if change.isDirectory {
                if change.kind == .structural { dirs[path] = session }
            } else if change.kind == .structural || change.kind == .contentModified,
                      Noise.isRaw(URL(fileURLWithPath: path)) || Noise.isCountedImage(URL(fileURLWithPath: path)) {
                touched[path] = session
            }
        }

        // FSEvents flags on a path stay set for a while after the change that caused them, so a later
        // xattr or Spotlight touch can still look like a write. Keep intact files whose size and modification
        // date are unchanged; non-intact files (proxy stubs, corrupt/truncated, or offline placeholders)
        // are always re-read so a finished write or cloud download is never stuck stale.
        let tracked = snapshot.files + snapshot.otherImages
        let known = Dictionary(tracked.map { (normalize($0.url.path), $0) }, uniquingKeysWith: { a, _ in a })
        for (path, _) in touched {
            guard let old = known[path], old.health == .intact,
                  let rv = try? URL(fileURLWithPath: path).resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
                  let fileSize = rv.fileSize, fileSize >= 0,
                  UInt64(fileSize) == old.size, rv.contentModificationDate == old.modified else { continue }
            if let oldStamp = old.stamp,
               let curStamp = FileStamp.of(URL(fileURLWithPath: path)),
               !(curStamp.size == oldStamp.size && FileStamp.same(curStamp.mtime, oldStamp.mtime) && FileStamp.same(curStamp.ctime, oldStamp.ctime)) {
                continue
            }
            touched[path] = nil
        }

        guard !touched.isEmpty || !dirs.isEmpty else { return .unchanged }

        let dirPrefixes = dirs.keys.map { $0 + "/" }
        var files = tracked.filter { f in
            let p = normalize(f.url.path)
            return touched[p] == nil && dirs[p] == nil && !dirPrefixes.contains { p.hasPrefix($0) }
        }

        var collector = Collector()
        let fm = FileManager.default
        for (dir, session) in dirs.sorted(by: { $0.key < $1.key }) {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: dir, isDirectory: &isDir), isDir.boolValue {
                collector.enumerate(URL(fileURLWithPath: dir, isDirectory: true), in: session)
            } else if fm.fileExists(atPath: dir) {
                collector.add(URL(fileURLWithPath: dir), in: session)  // reported as a folder, now a file
            }
        }
        for (path, session) in touched.sorted(by: { $0.key < $1.key }) {
            collector.add(URL(fileURLWithPath: path), in: session)
        }
        files += process(collector.found, store: store, bypassCache: true)
        return .updated(ProjectSnapshot(sessions: snapshot.sessions, files: files.filter { Noise.isRaw($0.url) },
                                        otherImages: files.filter { !Noise.isRaw($0.url) }, scannedAt: now))
    }

    /// Matches the form of `SessionRef` paths: FSEvents reports `/private/var/...`, while resolved
    /// session URLs drop the `/private` prefix. Paths of removed files can't be resolved, so do it by hand.
    static func normalize(_ path: String) -> String {
        var p = path
        while p.count > 1, p.hasSuffix("/") { p.removeLast() }
        for prefix in ["/private/var/", "/private/tmp/", "/private/etc/"] where p.hasPrefix(prefix) {
            return String(p.dropFirst("/private".count))
        }
        return p
    }

    /// The innermost session whose folder contains `path`.
    static func session(containing path: String, in sessions: [SessionRef]) -> SessionRef? {
        sessions
            .filter { path == $0.url.path || path.hasPrefix($0.url.path + "/") }
            .max { $0.url.path.count < $1.url.path.count }
    }

    /// Mirrors what `scan` enumerates: no hidden items, nothing inside CaptureOne/ or Output/.
    static func isTracked(_ path: String, in session: SessionRef) -> Bool {
        let rel = path.dropFirst(session.url.path.count + 1)
        for component in rel.split(separator: "/") {
            let name = String(component)
            if name.hasPrefix(".") || isExcludedFolder(name) { return false }
        }
        return true
    }

    /// True when a `.cosessiondb` appearing or disappearing at `dbPath` changes which folders are sessions.
    static func sessionSetChanged(near dbPath: String, sessions: [SessionRef]) -> Bool {
        let folder = (dbPath as NSString).deletingLastPathComponent
        let isKnownSession = sessions.contains { $0.url.path == folder }
        let items = (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
        let isSessionNow = items.contains { $0.lowercased().hasSuffix(".cosessiondb") }
        return isKnownSession != isSessionNow
    }
}

extension ProjectSnapshot {
    /// Path, health, bucket, folder, size and identity of every file, for comparing two snapshots.
    public var consistencySignature: Set<String> {
        Set((files + otherImages).map { f in
            [ProjectScanner.normalize(f.url.path), f.health.map { "\($0)" } ?? "offline", "\(f.bucket)",
             f.relativeFolder, "\(f.size)", f.key?.description ?? "-",
             f.metadata?.shotCounter.map { "\($0.value)" } ?? "-"].joined(separator: "|")
        })
    }

    /// The earliest moment a grace period measured from a file's modification time runs out, after `now`.
    /// Wireless transfers settle (or are flagged) and dropped-frame gaps surface at these moments, even
    /// when nothing else changes on disk.
    public func nextGraceDeadline(after now: Date, gracePeriod: TimeInterval) -> Date? {
        let horizon = now.addingTimeInterval(-gracePeriod)
        var earliest: Date?
        for list in [files, otherImages] {
            for f in list where f.modified > horizon {
                let deadline = f.modified.addingTimeInterval(gracePeriod)
                if earliest.map({ deadline < $0 }) ?? true { earliest = deadline }
            }
        }
        return earliest
    }
}
