import Foundation

/// Plan for reclaiming space from an active session's `_Parity` archive folder on one backup drive.
/// Rotates oldest eligible files first while refusing to delete camera RAWs or video clips that no
/// longer have an intact copy in the master session's `Capture` or `Selects` folders.
public struct ArchiveReclaimPlan: Sendable, Hashable {
    public struct Entry: Sendable, Hashable {
        public var url: URL
        public var relativePath: String
        public var size: UInt64
        public var archivedAt: Date
        public var isProtected: Bool

        public init(url: URL, relativePath: String, size: UInt64, archivedAt: Date, isProtected: Bool) {
            self.url = url
            self.relativePath = relativePath
            self.size = size
            self.archivedAt = archivedAt
            self.isProtected = isProtected
        }
    }

    public var destinationID: String
    public var volumeName: String
    /// The master session the plan was checked against, so `execute` can check it again.
    public var primaryRoot: URL
    public var archiveRoot: URL
    public var targetBytesToFree: UInt64
    /// Oldest eligible files selected for removal (stopped once `targetBytesToFree` is reached).
    public var entriesToRemove: [Entry]
    /// Total bytes across all eligible files in `_Parity` (including newer ones kept for now).
    public var totalEligibleBytes: UInt64
    /// Number of archived camera RAWs/videos refused for rotation because no intact copy exists in Capture/Selects.
    public var protectedCount: Int
    /// Total bytes of protected camera RAWs/videos kept in `_Parity`.
    public var protectedBytes: UInt64

    public var reclaimableBytes: UInt64 {
        entriesToRemove.reduce(UInt64(0)) { $0 &+ $1.size }
    }

    public var canReclaim: Bool { !entriesToRemove.isEmpty }
    public var satisfiesTarget: Bool { reclaimableBytes >= targetBytesToFree }
}

public struct ArchiveReclaimResult: Sendable, Hashable {
    public var removedCount: Int = 0
    public var bytesFreed: UInt64 = 0
    public var skippedProtectedCount: Int = 0
    /// Approved files left in place because, by the time of deleting, they no longer passed the
    /// plan's checks: the master copy went (or moved to Trash), or the archived file changed.
    public var skippedChangedCount: Int = 0
    public var errors: [String] = []

    public var succeeded: Bool { errors.isEmpty }
}

public enum BackupArchiveReclaimer {
    /// Subfolders inside `_Parity` that are never touched by archive rotation.
    private static let preservedSubfolders: Set<String> = [
        TransferLog.folderName,
        BackupExclusions.sessionDatabaseHistoryFolderName,
    ]

    /// Builds a rotation plan for `<backupRoot>/_Parity` (active session only) that frees at least
    /// `targetBytesToFree` by removing oldest eligible archived files first while protecting any
    /// camera RAW or video clip that has no intact copy in the master session's `Capture` or `Selects`.
    public static func plan(
        primaryRoot: URL,
        backupRoot: URL,
        destinationID: String,
        volumeName: String,
        targetBytesToFree: UInt64,
        store: IndexStore?
    ) -> ArchiveReclaimPlan {
        let fm = FileManager.default
        let archiveRoot = backupRoot.appendingPathComponent(BackupExclusions.archiveFolderName, isDirectory: true).standardizedFileURL

        guard fm.fileExists(atPath: archiveRoot.path) else {
            return ArchiveReclaimPlan(
                destinationID: destinationID, volumeName: volumeName, primaryRoot: primaryRoot, archiveRoot: archiveRoot,
                targetBytesToFree: targetBytesToFree, entriesToRemove: [],
                totalEligibleBytes: 0, protectedCount: 0, protectedBytes: 0
            )
        }

        // 1. Enumerate candidate files inside `<backupRoot>/_Parity` excluding Logs & Session Database History.
        let rootParts = archiveRoot.pathComponents
        var rawCandidates: [(url: URL, relPath: String, size: UInt64, archivedAt: Date, isCR3: Bool, isNonCR3Media: Bool)] = []
        if let e = fm.enumerator(
            at: archiveRoot,
            includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey],
            options: [.skipsPackageDescendants]
        ) {
            for case let rawURL as URL in e {
                let rv = try? rawURL.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey])
                let url = rawURL.standardizedFileURL
                let parts = url.pathComponents
                guard parts.starts(with: rootParts), parts.count > rootParts.count else { continue }
                let relParts = Array(parts.dropFirst(rootParts.count))
                if rv?.isSymbolicLink == true {
                    if rv?.isDirectory == true { e.skipDescendants() }
                    continue
                }
                if rv?.isDirectory == true {
                    if let first = relParts.first, preservedSubfolders.contains(first) {
                        e.skipDescendants()
                    }
                    continue
                }
                guard rv?.isRegularFile == true else { continue }
                let relPath = relParts.joined(separator: "/")
                let size = UInt64(max(0, rv?.fileSize ?? 0))
                let mtime = rv?.contentModificationDate ?? .distantPast
                let archivedAt = runTimestamp(from: relParts.first) ?? mtime
                let ext = url.pathExtension.lowercased()
                let isCR3 = ext == "cr3"
                let isNonCR3Media = !isCR3 && BackupPlanner.isNonCR3CameraCapture(relPath)
                rawCandidates.append((url, relPath, size, archivedAt, isCR3, isNonCR3Media))
            }
        }

        guard !rawCandidates.isEmpty else {
            return ArchiveReclaimPlan(
                destinationID: destinationID, volumeName: volumeName, primaryRoot: primaryRoot, archiveRoot: archiveRoot,
                targetBytesToFree: targetBytesToFree, entriesToRemove: [],
                totalEligibleBytes: 0, protectedCount: 0, protectedBytes: 0
            )
        }

        // 2. Only scan primary Capture/Selects if _Parity actually contains any camera RAWs or videos.
        let needsCR3Index = rawCandidates.contains(where: \.isCR3)
        let needsMediaIndex = rawCandidates.contains(where: \.isNonCR3Media)
        let (sessionCR3Keys, sessionMediaBySize) = (needsCR3Index || needsMediaIndex)
            ? indexPrimaryCaptures(primaryRoot: primaryRoot, needCR3: needsCR3Index, needMedia: needsMediaIndex, store: store)
            : (Set<String>(), [UInt64: [URL]]())

        // Lazy cache of fast head+tail quickHashes for primary non-CR3 RAW/video files, keyed by URL.
        var primaryQuickHashCache: [URL: UInt64?] = [:]
        func primaryHasMatchingMedia(archivedURL: URL, size: UInt64) -> Bool {
            guard let candidates = sessionMediaBySize[size], !candidates.isEmpty else { return false }
            guard let archivedQuick = BackupPlanner.quickHash(archivedURL, size: size) else { return false }
            for primaryURL in candidates {
                let ph: UInt64?
                if let cached = primaryQuickHashCache[primaryURL] {
                    ph = cached
                } else {
                    let computed = BackupPlanner.quickHash(primaryURL, size: size)
                    primaryQuickHashCache[primaryURL] = computed
                    ph = computed
                }
                if ph == archivedQuick { return true }
            }
            return false
        }

        // 3. Classify each candidate and sort oldest-first.
        var eligible: [ArchiveReclaimPlan.Entry] = []
        var protectedCount = 0
        var protectedBytes: UInt64 = 0

        let sorted = rawCandidates.sorted {
            if $0.archivedAt != $1.archivedAt { return $0.archivedAt < $1.archivedAt }
            return $0.relPath < $1.relPath
        }

        for c in sorted {
            let isProtected: Bool
            if c.isCR3 {
                // Only rotate an archived CR3 if we can positively verify an intact copy with the exact
                // same FrameKey exists in the master session's Capture or Selects folder.
                if let ins = try? CR3Inspector.inspect(url: c.url),
                   ins.health == .intact,
                   let fk = ins.key?.description,
                   sessionCR3Keys.contains(fk) {
                    isProtected = false
                } else {
                    isProtected = true
                }
            } else if c.isNonCR3Media {
                isProtected = !primaryHasMatchingMedia(archivedURL: c.url, size: c.size)
            } else {
                isProtected = false
            }

            if isProtected {
                protectedCount += 1
                protectedBytes &+= c.size
            } else {
                eligible.append(ArchiveReclaimPlan.Entry(
                    url: c.url, relativePath: c.relPath, size: c.size,
                    archivedAt: c.archivedAt, isProtected: false
                ))
            }
        }

        // 4. Select only enough oldest eligible entries to satisfy `targetBytesToFree`.
        let totalEligibleBytes = eligible.reduce(UInt64(0)) { $0 &+ $1.size }
        var selected: [ArchiveReclaimPlan.Entry] = []
        var accumulated: UInt64 = 0
        for entry in eligible {
            selected.append(entry)
            accumulated &+= entry.size
            if targetBytesToFree > 0 && accumulated >= targetBytesToFree {
                break
            }
        }

        return ArchiveReclaimPlan(
            destinationID: destinationID,
            volumeName: volumeName,
            primaryRoot: primaryRoot,
            archiveRoot: archiveRoot,
            targetBytesToFree: targetBytesToFree,
            entriesToRemove: selected,
            totalEligibleBytes: totalEligibleBytes,
            protectedCount: protectedCount,
            protectedBytes: protectedBytes
        )
    }

    /// Deletes the planned eligible archived files from `_Parity`, writes audit entries, and prunes
    /// any timestamped folders under `_Parity` that become empty.
    ///
    /// The plan was checked when it was made, but the session can change while the confirmation is
    /// on screen: a frame deleted or trashed in Capture One no longer counts as having a master copy.
    /// So every approved file is checked again, the same way the plan checked it, against the disk as
    /// it is now. Only files that were approved and still pass, at the same size, are deleted: never
    /// more than was confirmed, and nothing that has become protected since.
    public static func execute(plan: ArchiveReclaimPlan, audit: AuditLog?, store: IndexStore? = nil) -> ArchiveReclaimResult {
        let fm = FileManager.default
        var result = ArchiveReclaimResult(skippedProtectedCount: plan.protectedCount)

        let current = Self.plan(
            primaryRoot: plan.primaryRoot,
            backupRoot: plan.archiveRoot.deletingLastPathComponent(),
            destinationID: plan.destinationID,
            volumeName: plan.volumeName,
            targetBytesToFree: 0, // every eligible file, not just the oldest few
            store: store
        )
        let stillEligible = Dictionary(
            current.entriesToRemove.map { ($0.url.standardizedFileURL.path, $0.size) },
            uniquingKeysWith: { first, _ in first }
        )

        for entry in plan.entriesToRemove where !entry.isProtected {
            guard stillEligible[entry.url.standardizedFileURL.path] == entry.size else {
                result.skippedChangedCount += 1
                continue
            }
            do {
                try BackupSyncer.ensureInsideRoot(entry.url, root: plan.archiveRoot)
                var st = stat()
                if lstat(entry.url.path, &st) == 0 && (st.st_flags & UInt32(UF_IMMUTABLE | UF_APPEND)) != 0 {
                    _ = chflags(entry.url.path, st.st_flags & ~UInt32(UF_IMMUTABLE | UF_APPEND))
                }
                try fm.removeItem(at: entry.url)
                result.removedCount += 1
                result.bytesFreed &+= entry.size
                audit?.append(.init(
                    action: "backup-archive-reclaim",
                    source: nil,
                    destination: entry.url.path,
                    note: "dest=\(plan.volumeName)",
                    bytes: entry.size
                ))
            } catch {
                result.errors.append("\(entry.relativePath): \(error.localizedDescription)")
            }
        }

        pruneEmptyArchiveDirectories(under: plan.archiveRoot)
        return result
    }

    // MARK: Helpers

    /// Parses `_Parity/<yyyy-MM-dd_HHmmss>` folder names into a sort timestamp.
    private static func runTimestamp(from firstComponent: String?) -> Date? {
        guard let firstComponent, firstComponent.count == 17 else { return nil }
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyy-MM-dd_HHmmss"
        return fmt.date(from: firstComponent)
    }

    /// Indexes intact CR3 `FrameKey`s and non-CR3 camera RAW/video sizes in `Capture` and `Selects` ONLY.
    /// Deliberately excludes `Trash` so trashed RAWs are not considered safely present in the session.
    private static func indexPrimaryCaptures(
        primaryRoot: URL,
        needCR3: Bool,
        needMedia: Bool,
        store: IndexStore?
    ) -> (Set<String>, [UInt64: [URL]]) {
        let fm = FileManager.default
        let root = primaryRoot.standardizedFileURL
        let rootParts = root.pathComponents
        var cr3Keys = Set<String>()
        var mediaBySize: [UInt64: [URL]] = [:]

        guard let e = fm.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey],
            options: [.skipsPackageDescendants]
        ) else {
            return (cr3Keys, mediaBySize)
        }

        for case let rawURL as URL in e {
            let rv = try? rawURL.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey])
            let url = rawURL.standardizedFileURL
            let parts = url.pathComponents
            guard parts.starts(with: rootParts), parts.count > rootParts.count else { continue }
            let relParts = Array(parts.dropFirst(rootParts.count))
            if rv?.isSymbolicLink == true {
                if rv?.isDirectory == true { e.skipDescendants() }
                continue
            }
            if rv?.isDirectory == true {
                if BackupExclusions.shouldSkipDirectory(relativeComponents: relParts) {
                    e.skipDescendants()
                }
                continue
            }
            guard rv?.isRegularFile == true else { continue }

            let relPath = relParts.joined(separator: "/")
            let relFolder = (relPath as NSString).deletingLastPathComponent
            let bucket = ProjectScanner.bucket(forRelativeFolder: relFolder)
            guard bucket == .capture || bucket == .selects else { continue }

            let size = UInt64(max(0, rv?.fileSize ?? 0))
            let mtime = rv?.contentModificationDate?.timeIntervalSince1970 ?? 0
            let ext = url.pathExtension.lowercased()

            if needCR3 && ext == "cr3" {
                let ins = store?.cachedInspection(path: url.path, size: size, mtime: mtime)
                    ?? (try? CR3Inspector.inspect(url: url))
                if let ins, ins.header != .crxpStub, ins.health == .intact, let fk = ins.key?.description {
                    cr3Keys.insert(fk)
                }
            } else if needMedia && ext != "cr3" && BackupPlanner.isNonCR3CameraCapture(relPath) {
                mediaBySize[size, default: []].append(url)
            }
        }
        return (cr3Keys, mediaBySize)
    }

    private static func pruneEmptyArchiveDirectories(under archiveRoot: URL) {
        let fm = FileManager.default
        let rootParts = archiveRoot.pathComponents
        guard let e = fm.enumerator(
            at: archiveRoot,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsPackageDescendants]
        ) else { return }

        var dirs: [(url: URL, depth: Int)] = []
        for case let rawURL as URL in e {
            let rv = try? rawURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard rv?.isDirectory == true, rv?.isSymbolicLink != true else { continue }
            let url = rawURL.standardizedFileURL
            let parts = url.pathComponents
            guard parts.starts(with: rootParts), parts.count > rootParts.count else { continue }
            let relParts = Array(parts.dropFirst(rootParts.count))
            if let first = relParts.first, preservedSubfolders.contains(first) {
                e.skipDescendants()
                continue
            }
            dirs.append((url, relParts.count))
        }

        for d in dirs.sorted(by: { $0.depth > $1.depth }) {
            _ = rmdir(d.url.path)
        }
    }
}
