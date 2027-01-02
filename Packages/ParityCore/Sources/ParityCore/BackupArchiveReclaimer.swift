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
        /// True when this archived file is a camera capture (matched by full checksum against the session);
        /// false for unprotected files like exports, PSDs, and sidecars.
        public var isCapture: Bool

        public init(url: URL, relativePath: String, size: UInt64, archivedAt: Date, isProtected: Bool, isCapture: Bool = false) {
            self.url = url
            self.relativePath = relativePath
            self.size = size
            self.archivedAt = archivedAt
            self.isProtected = isProtected
            self.isCapture = isCapture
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
    /// Relative paths inside `_Parity` of every protected capture kept because it has no verified copy elsewhere.
    public var protectedPaths: [String] = []
    /// Archived captures whose full content differed from the matching session copy (kept, since the
    /// session copy may be the damaged one).
    public var mismatchedCaptures: [String] = []
    /// When true (client-drive cleanup), removes `Logs`, `Session Database History`, and `_Parity` itself once empty.
    public var removeArchiveRootWhenEmpty: Bool = false

    public var reclaimableBytes: UInt64 {
        entriesToRemove.reduce(UInt64(0)) { $0 &+ $1.size }
    }

    /// Planned entries that are not camera captures (exports, PSDs, sidecars) so the confirmation can
    /// show them explicitly before deleting.
    public var unprotectedEntries: [Entry] {
        entriesToRemove.filter { !$0.isCapture }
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
    /// Archived captures kept during execution because their full content differed from the session copy.
    public var mismatchedCaptures: [String] = []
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
        store: IndexStore?,
        includePreservedSubfolders: Bool = false,
        regularBackups: [BackupDestination] = []
    ) -> ArchiveReclaimPlan {
        let fm = FileManager.default
        let archiveRoot = backupRoot.appendingPathComponent(BackupExclusions.archiveFolderName, isDirectory: true).standardizedFileURL

        guard fm.fileExists(atPath: archiveRoot.path) else {
            return ArchiveReclaimPlan(
                destinationID: destinationID, volumeName: volumeName, primaryRoot: primaryRoot, archiveRoot: archiveRoot,
                targetBytesToFree: targetBytesToFree, entriesToRemove: [],
                totalEligibleBytes: 0, protectedCount: 0, protectedBytes: 0,
                removeArchiveRootWhenEmpty: includePreservedSubfolders
            )
        }

        // 1. Enumerate candidate files inside `<backupRoot>/_Parity` (excluding Logs & Session Database
        //    History for regular rotation; including them when clearing `_Parity` for a client drive).
        let rootParts = archiveRoot.pathComponents
        var rawCandidates: [(url: URL, relPath: String, size: UInt64, archivedAt: Date, isCR3: Bool, isNonCR3Media: Bool)] = []
        if let e = fm.enumerator(
            at: archiveRoot,
            includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey],
            options: []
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
                    if !includePreservedSubfolders, let first = relParts.first, preservedSubfolders.contains(first) {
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
                let isInPreserved = relParts.first.map { preservedSubfolders.contains($0) } ?? false
                let isCR3 = !isInPreserved && ext == "cr3"
                // Inside `_Parity/<timestamp>/<inner...>`, `Output/` holds rendered exports (TIFF/JPG)
                // rather than camera captures; every other folder protects RAWs, videos, and camera stills.
                let innerTopFolder = relParts.count >= 2 ? relParts[1].lowercased() : ""
                let isOutputExport = innerTopFolder == "output"
                let isNonCR3Media = !isInPreserved && !isCR3 && (
                    CaptureFormats.isRawOrVideo(extension: ext)
                    || (!isOutputExport && CaptureFormats.stillCaptureExtensions.contains(ext))
                )
                rawCandidates.append((url, relPath, size, archivedAt, isCR3, isNonCR3Media))
            }
        }

        guard !rawCandidates.isEmpty else {
            return ArchiveReclaimPlan(
                destinationID: destinationID, volumeName: volumeName, primaryRoot: primaryRoot, archiveRoot: archiveRoot,
                targetBytesToFree: targetBytesToFree, entriesToRemove: [],
                totalEligibleBytes: 0, protectedCount: 0, protectedBytes: 0,
                removeArchiveRootWhenEmpty: includePreservedSubfolders
            )
        }

        // 2. Only scan primary Capture/Selects if _Parity actually contains any camera captures.
        let needsCR3Index = rawCandidates.contains(where: \.isCR3)
        let needsMediaIndex = rawCandidates.contains(where: \.isNonCR3Media)
        let (sessionCR3ByKey, sessionMediaBySize) = (needsCR3Index || needsMediaIndex)
            ? indexPrimaryCaptures(primaryRoot: primaryRoot, needCR3: needsCR3Index, needMedia: needsMediaIndex, store: store)
            : ([String: [(url: URL, relPath: String, size: UInt64)]](), [UInt64: [(url: URL, relPath: String)]]())

        // Stored full-read checksums for this destination (reused ONLY when `matched == true`, a full
        // xxh64 was recorded, and the primary file's live size/mtime/ctime haven't changed since).
        let storedCR3Checks = store?.backupHashes(destinationID: destinationID) ?? [:]
        let storedFileChecks = store?.backupFileChecks(destinationID: destinationID) ?? [:]

        var primaryQuickHashCache: [URL: UInt64?] = [:]
        var primaryFullHashCache: [URL: String?] = [:]

        func fullHashOfPrimary(url: URL, storedRecord: BackupHashRecord?) -> String? {
            if let cached = primaryFullHashCache[url] { return cached }
            if let rec = storedRecord,
               rec.matched,
               let hex = rec.xxh64,
               let recCtime = rec.primaryCtime,
               let liveStamp = FileStamp.of(url),
               FileStamp.same(liveStamp.mtime, rec.primaryMtime),
               FileStamp.same(liveStamp.ctime, recCtime) {
                primaryFullHashCache[url] = hex
                return hex
            }
            let computed = try? XXHash64.hashFile(url, noCache: true).hex16
            primaryFullHashCache[url] = computed
            return computed
        }

        enum MatchOutcome {
            case matched
            case noCopy
            case contentMismatch
        }

        func regularBackupVerifies(archivedHash: String) -> Bool {
            guard let store, !regularBackups.isEmpty else { return false }
            return regularBackups.contains { store.hasVerifiedHash(destinationID: $0.id, xxh64: archivedHash) }
        }

        func matchArchivedCR3(archivedURL: URL, size: UInt64) -> MatchOutcome {
            guard let archivedHash = (try? XXHash64.hashFile(archivedURL, noCache: true))?.hex16 else {
                return .noCopy
            }
            if let ins = try? CR3Inspector.inspect(url: archivedURL, noCache: true),
               ins.health == .intact,
               let fk = ins.key?.description,
               let candidates = sessionCR3ByKey[fk], !candidates.isEmpty {
                let stored = storedCR3Checks[fk]
                var sawSameSizeCandidate = false
                for cand in candidates where cand.size == size {
                    sawSameSizeCandidate = true
                    guard let primaryHash = fullHashOfPrimary(url: cand.url, storedRecord: stored) else {
                        continue
                    }
                    if primaryHash == archivedHash { return .matched }
                }
                if sawSameSizeCandidate { return .contentMismatch }
            }
            return regularBackupVerifies(archivedHash: archivedHash) ? .matched : .noCopy
        }

        func matchArchivedMedia(archivedURL: URL, size: UInt64) -> MatchOutcome {
            if let candidates = sessionMediaBySize[size], !candidates.isEmpty,
               let archivedQuick = BackupPlanner.quickHash(archivedURL, size: size) {
                var quickMatched: [(url: URL, relPath: String)] = []
                for cand in candidates {
                    let ph: UInt64?
                    if let cached = primaryQuickHashCache[cand.url] {
                        ph = cached
                    } else {
                        let computed = BackupPlanner.quickHash(cand.url, size: size)
                        primaryQuickHashCache[cand.url] = computed
                        ph = computed
                    }
                    if ph == archivedQuick { quickMatched.append(cand) }
                }
                if !quickMatched.isEmpty {
                    guard let archivedHash = try? XXHash64.hashFile(archivedURL, noCache: true).hex16 else {
                        return .noCopy
                    }
                    var comparedAny = false
                    for cand in quickMatched {
                        guard let primaryHash = fullHashOfPrimary(url: cand.url, storedRecord: storedFileChecks[cand.relPath]) else {
                            continue
                        }
                        comparedAny = true
                        if primaryHash == archivedHash { return .matched }
                    }
                    if comparedAny { return .contentMismatch }
                    return regularBackupVerifies(archivedHash: archivedHash) ? .matched : .noCopy
                }
            }
            if !regularBackups.isEmpty,
               let archivedHash = try? XXHash64.hashFile(archivedURL, noCache: true).hex16,
               regularBackupVerifies(archivedHash: archivedHash) {
                return .matched
            }
            return .noCopy
        }

        // 3. Classify each candidate and sort oldest-first.
        var eligible: [ArchiveReclaimPlan.Entry] = []
        var protectedCount = 0
        var protectedBytes: UInt64 = 0
        var protectedPaths: [String] = []
        var mismatchedCaptures: [String] = []

        let sorted = rawCandidates.sorted {
            if $0.archivedAt != $1.archivedAt { return $0.archivedAt < $1.archivedAt }
            return $0.relPath < $1.relPath
        }

        for c in sorted {
            let isCapture = c.isCR3 || c.isNonCR3Media
            let isProtected: Bool
            if c.isCR3 {
                switch matchArchivedCR3(archivedURL: c.url, size: c.size) {
                case .matched:
                    isProtected = false
                case .contentMismatch:
                    isProtected = true
                    mismatchedCaptures.append(c.relPath)
                case .noCopy:
                    isProtected = true
                }
            } else if c.isNonCR3Media {
                switch matchArchivedMedia(archivedURL: c.url, size: c.size) {
                case .matched:
                    isProtected = false
                case .contentMismatch:
                    isProtected = true
                    mismatchedCaptures.append(c.relPath)
                case .noCopy:
                    isProtected = true
                }
            } else {
                isProtected = false
            }

            if isProtected {
                protectedCount += 1
                protectedBytes &+= c.size
                protectedPaths.append(c.relPath)
            } else {
                eligible.append(ArchiveReclaimPlan.Entry(
                    url: c.url, relativePath: c.relPath, size: c.size,
                    archivedAt: c.archivedAt, isProtected: false, isCapture: isCapture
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
            protectedBytes: protectedBytes,
            protectedPaths: protectedPaths,
            mismatchedCaptures: mismatchedCaptures,
            removeArchiveRootWhenEmpty: includePreservedSubfolders
        )
    }

    /// Plans clearing an entire `_Parity` folder (including `Logs` and `Session Database History`)
    /// when nominating a backup drive as a client drive. Any archived camera capture with no
    /// verified copy in the master session or on a qualifying regular backup is kept and listed.
    public static func planClientArchiveCleanup(
        primaryRoot: URL,
        destination: BackupDestination,
        allDestinations: [BackupDestination],
        store: IndexStore?,
        isSameDrive: (URL, URL) -> Bool = BackupDiscovery.isOnSameDrive
    ) -> ArchiveReclaimPlan {
        let regulars = ClientDrivePolicy.qualifyingRegularBackups(
            for: destination, among: allDestinations, isSameDrive: isSameDrive
        )
        return plan(
            primaryRoot: primaryRoot,
            backupRoot: destination.backupURL,
            destinationID: destination.id,
            volumeName: destination.volumeName,
            targetBytesToFree: 0,
            store: store,
            includePreservedSubfolders: true,
            regularBackups: regulars
        )
    }

    /// Deletes the planned eligible archived files from `_Parity`, writes audit entries, and prunes
    /// any timestamped folders under `_Parity` that become empty.
    ///
    /// The plan was checked when it was made, but the session can change while the confirmation is
    /// on screen: a frame deleted or trashed in Capture One no longer counts as having a master copy.
    /// So every approved file is checked again (including full-content checksums read off disk)
    /// against the disk as it is now. Only files that were approved and still pass, at the same size,
    /// are deleted: never more than was confirmed, and nothing that has become protected since.
    public static func execute(
        plan: ArchiveReclaimPlan,
        audit: AuditLog?,
        store: IndexStore? = nil,
        regularBackups: [BackupDestination] = []
    ) -> ArchiveReclaimResult {
        let fm = FileManager.default
        var result = ArchiveReclaimResult(skippedProtectedCount: plan.protectedCount)

        let current = Self.plan(
            primaryRoot: plan.primaryRoot,
            backupRoot: plan.archiveRoot.deletingLastPathComponent(),
            destinationID: plan.destinationID,
            volumeName: plan.volumeName,
            targetBytesToFree: 0, // every eligible file, not just the oldest few
            store: store,
            includePreservedSubfolders: plan.removeArchiveRootWhenEmpty,
            regularBackups: regularBackups
        )
        result.mismatchedCaptures = current.mismatchedCaptures
        for mismatch in current.mismatchedCaptures {
            audit?.append(.init(
                action: "backup-warning",
                destination: plan.archiveRoot.appendingPathComponent(mismatch).path,
                note: "Kept archived capture: content differs from session copy (session copy may be damaged)"
            ))
        }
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

        pruneEmptyArchiveDirectories(under: plan.archiveRoot, includePreserved: plan.removeArchiveRootWhenEmpty)
        if plan.removeArchiveRootWhenEmpty {
            _ = rmdir(plan.archiveRoot.path)
        }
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

    /// Indexes intact CR3 `FrameKey`s and non-CR3 camera capture sizes in `Capture` and `Selects` ONLY.
    /// Deliberately excludes `Trash` so trashed RAWs are not considered safely present in the session.
    private static func indexPrimaryCaptures(
        primaryRoot: URL,
        needCR3: Bool,
        needMedia: Bool,
        store: IndexStore?
    ) -> ([String: [(url: URL, relPath: String, size: UInt64)]], [UInt64: [(url: URL, relPath: String)]]) {
        let fm = FileManager.default
        let root = primaryRoot.standardizedFileURL
        let rootParts = root.pathComponents
        var cr3ByKey: [String: [(url: URL, relPath: String, size: UInt64)]] = [:]
        var mediaBySize: [UInt64: [(url: URL, relPath: String)]] = [:]

        guard let e = fm.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey],
            options: []
        ) else {
            return (cr3ByKey, mediaBySize)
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
                    cr3ByKey[fk, default: []].append((url, relPath, size))
                }
            } else if needMedia && ext != "cr3" && CaptureFormats.isNonCR3Capture(extension: ext) {
                mediaBySize[size, default: []].append((url, relPath))
            }
        }
        return (cr3ByKey, mediaBySize)
    }

    private static func pruneEmptyArchiveDirectories(under archiveRoot: URL, includePreserved: Bool = false) {
        let fm = FileManager.default
        let rootParts = archiveRoot.pathComponents
        guard let e = fm.enumerator(
            at: archiveRoot,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: []
        ) else { return }

        var dirs: [(url: URL, depth: Int)] = []
        for case let rawURL as URL in e {
            let rv = try? rawURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard rv?.isDirectory == true, rv?.isSymbolicLink != true else { continue }
            let url = rawURL.standardizedFileURL
            let parts = url.pathComponents
            guard parts.starts(with: rootParts), parts.count > rootParts.count else { continue }
            let relParts = Array(parts.dropFirst(rootParts.count))
            if !includePreserved, let first = relParts.first, preservedSubfolders.contains(first) {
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
