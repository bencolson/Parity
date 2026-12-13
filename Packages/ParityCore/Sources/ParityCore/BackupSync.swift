import Foundation
import SQLite3

// MARK: - Exclusions & Policy

/// Shared exclusion rules for backup planning and verification so excluded directories
/// (such as Capture One's preview caches, Parity's `_Parity` archive, and NAS snapshots)
/// are never synced or flagged as missing/extra.
public enum BackupExclusions {
    public static let archiveFolderName = "_Parity"

    static let alwaysExcludedDirectories: Set<String> = [
        archiveFolderName,
        ".Trashes", ".Spotlight-V100", ".fseventsd", ".DocumentRevisions-V100", ".TemporaryItems",
        // NAS snapshot & recycle/thumbnail folders (Synology, QNAP, ZFS)
        "#snapshot", "@Recently-Snapshot", ".snapshot", "~snapshot", ".zfs",
        "@eaDir", "#recycle", "@Recycle", ".@__thumb",
    ]

    static let alwaysExcludedFiles: Set<String> = [
        ".DS_Store",
    ]

    /// Top-level folders created by third-party backup tools that may already exist in a
    /// backup session before Parity takes over. Left untouched instead of swept into `_Parity`.
    static let thirdPartyTopLevelDirectories: Set<String> = [
        "_Archive", "_ChronoSync", "ChronoSync", "_Backup",
    ]

    /// True if a directory at `relativeComponents` inside a session should be skipped entirely.
    /// Note: skips `CaptureOne/Cache` while preserving `CaptureOne/Settings*` (adjustments/ratings).
    public static func shouldSkipDirectory(relativeComponents: [String]) -> Bool {
        guard let last = relativeComponents.last else { return false }
        if alwaysExcludedDirectories.contains(last) { return true }
        if last == "Cache", relativeComponents.count >= 2,
           relativeComponents[relativeComponents.count - 2] == "CaptureOne" {
            return true
        }
        return false
    }

    /// True if a file should be ignored by both sync planning and verification.
    public static func shouldSkipFile(name: String) -> Bool {
        if alwaysExcludedFiles.contains(name) { return true }
        if name.hasPrefix("._") { return true }
        if isParityTempFile(name: name) { return true }
        let lower = name.lowercased()
        if lower.hasSuffix(".cosessiondb-wal") || lower.hasSuffix(".cosessiondb-shm") || lower.hasSuffix(".cosessiondb-journal") {
            return true
        }
        return false
    }

    /// True for Parity temp/partial files that should be tracked for cleanup rather than treated as user data.
    public static func isParityTempFile(name: String) -> Bool {
        name.hasSuffix(".parity-tmp")
            || name.hasSuffix(".parity-part")
            || name.contains(".parity-tmp-")
    }

    /// True for destination-only third-party backup tool metadata (archives, MHL manifests) that
    /// shouldn't be archived into `_Parity` when continuing a backup started elsewhere.
    public static func isThirdPartyBackupArtifact(relativeComponents: [String]) -> Bool {
        guard let first = relativeComponents.first, let last = relativeComponents.last else { return false }
        if thirdPartyTopLevelDirectories.contains(first) { return true }
        if last.lowercased().hasSuffix(".mhl") { return true }
        return false
    }
}

/// Configuration controlling how Parity plans and executes a one-way session backup.
public struct BackupSyncPolicy: Sendable, Hashable {
    /// Move removed files into `<BackupSession>/_Parity/<timestamp>/<relativePath>` instead of deleting.
    public var archiveRemovedFiles: Bool
    /// Move previous versions of overwritten files into `_Parity` (excluding `.cosessiondb`).
    public var archiveReplacedFiles: Bool
    /// Skip primary files modified within this many seconds so active exports/transfers finish first.
    public var settleWindow: TimeInterval
    /// Timestamp difference (in seconds) treated as equal to handle exFAT (2 s) and SMB rounding.
    public var mtimeTolerance: TimeInterval
    /// Files at or above this size use chunked, prefix-verified resumable transfers (`.parity-part`).
    public var resumableThresholdBytes: UInt64
    /// Hold for explicit user confirmation when a sync would archive/delete at least this fraction
    /// AND at least `bulkRemovalMinCount` files on the destination.
    public var bulkRemovalThresholdRatio: Double
    public var bulkRemovalMinCount: Int

    public init(
        archiveRemovedFiles: Bool = true,
        archiveReplacedFiles: Bool = true,
        settleWindow: TimeInterval = 20,
        mtimeTolerance: TimeInterval = 2.0,
        resumableThresholdBytes: UInt64 = 4 << 20,
        bulkRemovalThresholdRatio: Double = 0.25,
        bulkRemovalMinCount: Int = 25
    ) {
        self.archiveRemovedFiles = archiveRemovedFiles
        self.archiveReplacedFiles = archiveReplacedFiles
        self.settleWindow = settleWindow
        self.mtimeTolerance = mtimeTolerance
        self.resumableThresholdBytes = resumableThresholdBytes
        self.bulkRemovalThresholdRatio = bulkRemovalThresholdRatio
        self.bulkRemovalMinCount = bulkRemovalMinCount
    }
}

// MARK: - Plan & Result Types

public enum BackupPreflightIssue: Sendable, Hashable {
    case driveNotConnected
    case destinationFolderMissing
    case volumeUUIDMismatch(expected: String, actual: String)
    case destinationOpenInCaptureOne
    case permissionDenied(String)
    case insufficientSpace(needed: UInt64, available: UInt64)
    case sourceMissing

    public var message: String {
        switch self {
        case .driveNotConnected:
            return "Backup drive is not connected."
        case .destinationFolderMissing:
            return "Backup folder is missing on the mounted drive (it may have been moved or renamed)."
        case .volumeUUIDMismatch:
            return "A different drive with the same name is mounted. Reconnect the original backup drive."
        case .destinationOpenInCaptureOne:
            return "Capture One currently has this backup session open."
        case .permissionDenied(let detail):
            return "Permission denied accessing the backup drive (\(detail))."
        case .insufficientSpace(let needed, let available):
            let fmt = ByteCountFormatter()
            fmt.countStyle = .file
            return "Not enough free space on backup drive (needs \(fmt.string(fromByteCount: Int64(needed))), \(fmt.string(fromByteCount: Int64(available))) available)."
        case .sourceMissing:
            return "Primary session folder could not be found."
        }
    }
}

public struct BackupSyncPlan: Sendable, Hashable {
    public struct CopyItem: Sendable, Hashable {
        public var relativePath: String
        public var sourceURL: URL
        public var destinationURL: URL
        public var sourceSize: UInt64
        public var sourceMtime: Double
        public var sourceInode: UInt64?
        public var isOverwrite: Bool
        public var isSQLiteSessionDB: Bool
        public var isCR3: Bool
        public var frameKey: String?
        /// Remaining bytes to transfer, accounting for any valid on-disk `.parity-part` checkpoint.
        public var bytesRemaining: UInt64
    }

    public struct MoveItem: Sendable, Hashable {
        public var fromRelativePath: String
        public var toRelativePath: String
        public var sourceURL: URL
        public var fromDestinationURL: URL
        public var toDestinationURL: URL
        public var size: UInt64
        public var sourceMtime: Double
        public var sourceInode: UInt64?
        public var frameKey: String?
        public var isCaseOnlyRename: Bool
    }

    public struct ArchiveItem: Sendable, Hashable {
        public var relativePath: String
        public var destinationURL: URL
        public var size: UInt64
    }

    public enum SkipReason: String, Sendable, Hashable {
        case proxyStub
        case damagedCR3
        case offlinePlaceholder
        case settling
        case symlink
    }

    public struct SkippedItem: Sendable, Hashable {
        public var relativePath: String
        public var reason: SkipReason
    }

    public var destination: BackupDestination
    public var primaryRoot: URL
    public var backupRoot: URL
    public var policy: BackupSyncPolicy
    public var preflightIssue: BackupPreflightIssue?
    public var copies: [CopyItem]
    public var moves: [MoveItem]
    public var archives: [ArchiveItem]
    public var skipped: [SkippedItem]
    public var staleTempFiles: [URL]
    public var destinationFileCount: Int
    public var destinationCaseSensitive: Bool
    public var totalBytesToCopy: UInt64
    public var netAdditionalBytesNeeded: UInt64
    public var availableDestinationBytes: UInt64?
    public var requiresBulkRemovalConfirmation: Bool
    public var plannedAt: Date

    public var isEmpty: Bool { copies.isEmpty && moves.isEmpty && archives.isEmpty }
    public var hasWork: Bool { !isEmpty || !staleTempFiles.isEmpty }

    public var summaryLine: String {
        var parts: [String] = []
        if !copies.isEmpty {
            let fmt = ByteCountFormatter()
            fmt.countStyle = .file
            let sizeText = fmt.string(fromByteCount: Int64(totalBytesToCopy))
            parts.append("\(copies.count.formatted()) to copy (\(sizeText))")
        }
        if !moves.isEmpty {
            parts.append("\(moves.count.formatted()) to move")
        }
        if !archives.isEmpty {
            let verb = policy.archiveRemovedFiles ? "archive" : "delete"
            parts.append("\(archives.count.formatted()) to \(verb)")
        }
        return parts.isEmpty ? "Up to date" : parts.joined(separator: " · ")
    }
}

public struct BackupSyncProgress: Sendable, Hashable {
    public var destinationID: String
    public var volumeName: String
    public var phase: String
    public var filesDone: Int
    public var filesTotal: Int
    public var bytesDone: UInt64
    public var bytesTotal: UInt64
    public var currentFile: String?
}

public struct BackupSyncResult: Sendable, Hashable {
    public var destination: BackupDestination
    public var copiedCount: Int = 0
    public var movedCount: Int = 0
    public var archivedCount: Int = 0
    public var deletedCount: Int = 0
    public var bytesCopied: UInt64 = 0
    public var interrupted: Bool = false
    public var disconnected: Bool = false
    public var datesNotPreserved: Bool = false
    public var preflightIssue: BackupPreflightIssue?
    public var bulkRemovalBlocked: Bool = false
    public var archiveFolderURL: URL?
    public var errors: [String] = []
    public var finishedAt: Date = Date()

    public init(destination: BackupDestination) {
        self.destination = destination
    }

    public var succeeded: Bool {
        preflightIssue == nil && !bulkRemovalBlocked && !interrupted && !disconnected && errors.isEmpty
    }
}

// MARK: - Volume & Mount Helpers

enum BackupVolumeCheck {
    /// Returns the mounted volume URL containing `url` without triggering any network auto-mount.
    /// For `/Volumes/<Name>/...`, requires an actual mount under `/Volumes/<Name>` (never falls back to `/`).
    static func mountedVolume(for url: URL) -> URL? {
        let stdPath = url.standardizedFileURL.path
        let mounts = (FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: [.volumeUUIDStringKey, .volumeNameKey],
            options: []
        ) ?? []).map { $0.standardizedFileURL }

        if stdPath.hasPrefix("/Volumes/") {
            let parts = stdPath.split(separator: "/", omittingEmptySubsequences: true)
            guard parts.count >= 2 else { return nil }
            let expectedMount = "/Volumes/\(parts[1])"
            return mounts.first { $0.path == expectedMount || $0.resolvingSymlinksInPath().path == expectedMount }
        }

        // Local filesystem path (e.g. ~/Pictures or /var/folders in tests): match longest mounted prefix.
        let resolved = url.standardizedFileURL.resolvingSymlinksInPath().path
        return mounts
            .filter { m in
                let mp = m.resolvingSymlinksInPath().path
                if mp == "/" { return true }
                return resolved == mp || resolved.hasPrefix(mp + "/")
            }
            .max { $0.path.count < $1.path.count }
    }

    static func volumeUUID(for url: URL) -> String? {
        guard let vol = mountedVolume(for: url) else { return nil }
        return try? vol.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
    }

    static func isCaseSensitive(volumeAt url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames) ?? false
    }

    static func availableCapacity(at url: URL) -> UInt64? {
        let rv = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        if let important = rv?.volumeAvailableCapacityForImportantUsage, important >= 0 {
            return UInt64(important)
        }
        if let cap = rv?.volumeAvailableCapacity, cap >= 0 {
            return UInt64(cap)
        }
        return nil
    }
}

// MARK: - Planner

public enum BackupPlanner {
    private struct FileEntry {
        var relativePath: String
        var canonicalKey: String
        var url: URL
        var size: UInt64
        var mtime: Double
        var inode: UInt64?
        var isCR3: Bool
        var isSQLiteSessionDB: Bool
        var frameKey: String?
    }

    /// Deterministic hidden partial-transfer filename beside `destinationURL`.
    public static func partialURL(for destinationURL: URL) -> URL {
        destinationURL.deletingLastPathComponent()
            .appendingPathComponent(".\(destinationURL.lastPathComponent).parity-part")
    }

    /// Computes a full one-way sync plan from `primarySession` to `destination`.
    /// Never modifies either drive. Safe to run off the main thread.
    public static func plan(
        primarySession: SessionRef,
        destination: BackupDestination,
        store: IndexStore?,
        policy: BackupSyncPolicy = BackupSyncPolicy(),
        openCaptureOneSessionURL: URL? = nil,
        allowCreateDestinationRoot: Bool = false,
        now: Date = Date()
    ) -> BackupSyncPlan {
        let fm = FileManager.default
        let primaryRoot = primarySession.url.standardizedFileURL.resolvingSymlinksInPath()
        let rawBackupRoot = destination.backupURL.standardizedFileURL

        func fail(_ issue: BackupPreflightIssue) -> BackupSyncPlan {
            BackupSyncPlan(
                destination: destination, primaryRoot: primaryRoot, backupRoot: rawBackupRoot, policy: policy,
                preflightIssue: issue, copies: [], moves: [], archives: [], skipped: [], staleTempFiles: [],
                destinationFileCount: 0, destinationCaseSensitive: false,
                totalBytesToCopy: 0, netAdditionalBytesNeeded: 0, availableDestinationBytes: nil,
                requiresBulkRemovalConfirmation: false, plannedAt: now
            )
        }

        // 1. Verify primary root exists.
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: primaryRoot.path, isDirectory: &isDir), isDir.boolValue else {
            return fail(.sourceMissing)
        }

        // 2. Check mount without triggering network auto-mount.
        guard let volumeURL = BackupVolumeCheck.mountedVolume(for: rawBackupRoot) else {
            return fail(.driveNotConnected)
        }

        // 3. Guard against swapped drives sharing the same volume name.
        if let expectedUUID = destination.volumeUUID,
           let actualUUID = try? volumeURL.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString,
           expectedUUID != actualUUID {
            return fail(.volumeUUIDMismatch(expected: expectedUUID, actual: actualUUID))
        }

        // 4. Verify destination root exists (unless creating a brand-new folder was explicitly allowed).
        var dstIsDir: ObjCBool = false
        let dstExists = fm.fileExists(atPath: rawBackupRoot.path, isDirectory: &dstIsDir)
        if !dstExists {
            if !allowCreateDestinationRoot {
                return fail(.destinationFolderMissing)
            }
        } else if !dstIsDir.boolValue {
            return fail(.destinationFolderMissing)
        }

        let backupRoot = dstExists ? rawBackupRoot.resolvingSymlinksInPath() : rawBackupRoot

        // 5. Refuse to write into a backup session currently open in Capture One.
        if let openURL = openCaptureOneSessionURL?.standardizedFileURL.resolvingSymlinksInPath(),
           openURL == backupRoot {
            return fail(.destinationOpenInCaptureOne)
        }

        // 6. Probe read/write permissions cleanly before walking trees.
        if dstExists {
            do {
                _ = try fm.contentsOfDirectory(atPath: backupRoot.path)
            } catch let err as NSError {
                if err.domain == NSPOSIXErrorDomain && (err.code == Int(EPERM) || err.code == Int(EACCES)) {
                    return fail(.permissionDenied(err.localizedDescription))
                }
                if err.domain == NSCocoaErrorDomain && err.code == NSFileReadNoPermissionError {
                    return fail(.permissionDenied(err.localizedDescription))
                }
            }
        }

        let caseSensitive = BackupVolumeCheck.isCaseSensitive(volumeAt: dstExists ? backupRoot : volumeURL)
        func canonicalKey(_ relPath: String) -> String {
            let nfc = relPath.precomposedStringWithCanonicalMapping
            return caseSensitive ? nfc : nfc.lowercased()
        }

        // 7. Scan primary tree.
        var primaryEntries: [String: FileEntry] = [:] // canonicalKey -> FileEntry
        var skipped: [BackupSyncPlan.SkippedItem] = []
        scanPrimary(
            root: primaryRoot, store: store, policy: policy, now: now,
            canonicalKey: canonicalKey, entries: &primaryEntries, skipped: &skipped
        )

        // 8. Scan destination tree (if it exists).
        var dstEntries: [String: FileEntry] = [:]
        var staleTemps: [URL] = []
        if dstExists {
            scanDestination(
                root: backupRoot, store: store,
                canonicalKey: canonicalKey, entries: &dstEntries, tempFiles: &staleTemps
            )
        }

        // 9. Match same-path entries, collect unmatched primaries & strictly orphaned destinations.
        var copies: [BackupSyncPlan.CopyItem] = []
        var moves: [BackupSyncPlan.MoveItem] = []
        var archives: [BackupSyncPlan.ArchiveItem] = []
        var unmatchedPrimaries: [FileEntry] = []
        var orphanedDestinations: [FileEntry] = []

        let partials = store?.backupPartials(destinationID: destination.id) ?? [:]
        let manifest = store?.backupManifest(destinationID: destination.id) ?? [:]
        var activePartialPaths = Set<String>()

        for (key, src) in primaryEntries {
            if let dst = dstEntries[key] {
                // Case-only rename on a case-insensitive volume (same canonical key, different spelling).
                let caseRename = src.relativePath.precomposedStringWithCanonicalMapping != dst.relativePath.precomposedStringWithCanonicalMapping
                if caseRename {
                    moves.append(BackupSyncPlan.MoveItem(
                        fromRelativePath: dst.relativePath,
                        toRelativePath: src.relativePath,
                        sourceURL: src.url,
                        fromDestinationURL: dst.url,
                        toDestinationURL: backupRoot.appendingPathComponent(src.relativePath),
                        size: src.size,
                        sourceMtime: src.mtime,
                        sourceInode: src.inode,
                        frameKey: src.frameKey,
                        isCaseOnlyRename: true
                    ))
                }
                let needsUpdate: Bool
                if src.isSQLiteSessionDB {
                    // In WAL mode, Capture One edits update `-wal` before checkpointing `.cosessiondb`,
                    // and the standalone backup DB size can legitimately differ from the live WAL DB.
                    let effectiveMtime = effectiveSQLiteMtime(for: src.url, baseMtime: src.mtime)
                    needsUpdate = (dst.size == 0 && src.size > 0) || abs(effectiveMtime - dst.mtime) > policy.mtimeTolerance
                } else {
                    needsUpdate = src.size != dst.size || abs(src.mtime - dst.mtime) > policy.mtimeTolerance
                }
                if needsUpdate {
                    let dstURL = backupRoot.appendingPathComponent(src.relativePath)
                    let remaining = remainingBytes(for: src, destinationURL: dstURL, partials: partials, activePartialPaths: &activePartialPaths)
                    copies.append(BackupSyncPlan.CopyItem(
                        relativePath: src.relativePath,
                        sourceURL: src.url,
                        destinationURL: dstURL,
                        sourceSize: src.size,
                        sourceMtime: src.mtime,
                        sourceInode: src.inode,
                        isOverwrite: true,
                        isSQLiteSessionDB: src.isSQLiteSessionDB,
                        isCR3: src.isCR3,
                        frameKey: src.frameKey,
                        bytesRemaining: remaining
                    ))
                }
            } else {
                unmatchedPrimaries.append(src)
            }
        }

        for (key, dst) in dstEntries where primaryEntries[key] == nil {
            let comps = dst.relativePath.split(separator: "/").map(String.init)
            if BackupExclusions.isThirdPartyBackupArtifact(relativeComponents: comps) {
                continue
            }
            orphanedDestinations.append(dst)
        }

        // 10. Rename / move matching strictly from orphaned destinations (never steals live duplicates).
        var matchedPrimaryKeys = Set<String>()
        var matchedOrphanKeys = Set<String>()

        // Pass A: CR3 matching by FrameKey (camera serial + shutter time + exact size).
        var orphanCR3ByFrameKey: [String: [FileEntry]] = [:]
        for o in orphanedDestinations where o.isCR3 {
            if let fk = o.frameKey {
                orphanCR3ByFrameKey[fk, default: []].append(o)
            }
        }
        for src in unmatchedPrimaries where src.isCR3 {
            guard let fk = src.frameKey,
                  var candidates = orphanCR3ByFrameKey[fk], !candidates.isEmpty else { continue }
            if let idx = candidates.firstIndex(where: { !matchedOrphanKeys.contains($0.canonicalKey) && $0.size == src.size }) {
                let orphan = candidates.remove(at: idx)
                orphanCR3ByFrameKey[fk] = candidates
                matchedPrimaryKeys.insert(src.canonicalKey)
                matchedOrphanKeys.insert(orphan.canonicalKey)
                moves.append(BackupSyncPlan.MoveItem(
                    fromRelativePath: orphan.relativePath,
                    toRelativePath: src.relativePath,
                    sourceURL: src.url,
                    fromDestinationURL: orphan.url,
                    toDestinationURL: backupRoot.appendingPathComponent(src.relativePath),
                    size: src.size,
                    sourceMtime: src.mtime,
                    sourceInode: src.inode,
                    frameKey: fk,
                    isCaseOnlyRename: false
                ))
            }
        }

        // Pass B: Non-CR3 matching by primary inode (from manifest) or exact size + quickHash + full xxHash64.
        let remainingPrimaries = unmatchedPrimaries.filter { !matchedPrimaryKeys.contains($0.canonicalKey) && !$0.isCR3 && $0.size > 0 }
        let remainingOrphans = orphanedDestinations.filter { !matchedOrphanKeys.contains($0.canonicalKey) && !$0.isCR3 && $0.size > 0 }

        if !remainingPrimaries.isEmpty && !remainingOrphans.isEmpty {
            // B1: Inode match via manifest (instant when file was renamed/moved on primary).
            var orphanByInode: [UInt64: [FileEntry]] = [:]
            for o in remainingOrphans {
                if let inode = manifest[o.relativePath]?.primaryInode {
                    orphanByInode[inode, default: []].append(o)
                }
            }
            for src in remainingPrimaries {
                guard let inode = src.inode, let candidates = orphanByInode[inode] else { continue }
                if let orphan = candidates.first(where: { !matchedOrphanKeys.contains($0.canonicalKey) && $0.size == src.size }),
                   quickHashesMatch(src.url, orphan.url, size: src.size) {
                    matchedPrimaryKeys.insert(src.canonicalKey)
                    matchedOrphanKeys.insert(orphan.canonicalKey)
                    moves.append(BackupSyncPlan.MoveItem(
                        fromRelativePath: orphan.relativePath,
                        toRelativePath: src.relativePath,
                        sourceURL: src.url,
                        fromDestinationURL: orphan.url,
                        toDestinationURL: backupRoot.appendingPathComponent(src.relativePath),
                        size: src.size,
                        sourceMtime: src.mtime,
                        sourceInode: src.inode,
                        frameKey: nil,
                        isCaseOnlyRename: false
                    ))
                }
            }

            // B2: Size + quickHash + full xxHash64 fallback (works even for backups started by other tools).
            var orphansBySize: [UInt64: [FileEntry]] = [:]
            for o in remainingOrphans where !matchedOrphanKeys.contains(o.canonicalKey) {
                orphansBySize[o.size, default: []].append(o)
            }
            for src in remainingPrimaries where !matchedPrimaryKeys.contains(src.canonicalKey) {
                guard let candidates = orphansBySize[src.size], !candidates.isEmpty else { continue }
                guard let srcQuick = quickHash(src.url, size: src.size) else { continue }
                var srcFull: UInt64?
                for orphan in candidates where !matchedOrphanKeys.contains(orphan.canonicalKey) {
                    guard let oQuick = quickHash(orphan.url, size: orphan.size), oQuick == srcQuick else { continue }
                    let sHash: UInt64
                    if let cached = srcFull {
                        sHash = cached
                    } else if let h = try? XXHash64.hashFile(src.url, noCache: false) {
                        srcFull = h; sHash = h
                    } else {
                        break
                    }
                    guard let oHash = try? XXHash64.hashFile(orphan.url, noCache: false), oHash == sHash else { continue }
                    matchedPrimaryKeys.insert(src.canonicalKey)
                    matchedOrphanKeys.insert(orphan.canonicalKey)
                    moves.append(BackupSyncPlan.MoveItem(
                        fromRelativePath: orphan.relativePath,
                        toRelativePath: src.relativePath,
                        sourceURL: src.url,
                        fromDestinationURL: orphan.url,
                        toDestinationURL: backupRoot.appendingPathComponent(src.relativePath),
                        size: src.size,
                        sourceMtime: src.mtime,
                        sourceInode: src.inode,
                        frameKey: nil,
                        isCaseOnlyRename: false
                    ))
                    break
                }
            }
        }

        // 11. Remaining unmatched primaries become copies; remaining orphans become archives/deletions.
        for src in unmatchedPrimaries where !matchedPrimaryKeys.contains(src.canonicalKey) {
            let dstURL = backupRoot.appendingPathComponent(src.relativePath)
            let remaining = remainingBytes(for: src, destinationURL: dstURL, partials: partials, activePartialPaths: &activePartialPaths)
            copies.append(BackupSyncPlan.CopyItem(
                relativePath: src.relativePath,
                sourceURL: src.url,
                destinationURL: dstURL,
                sourceSize: src.size,
                sourceMtime: src.mtime,
                sourceInode: src.inode,
                isOverwrite: false,
                isSQLiteSessionDB: src.isSQLiteSessionDB,
                isCR3: src.isCR3,
                frameKey: src.frameKey,
                bytesRemaining: remaining
            ))
        }

        for orphan in orphanedDestinations where !matchedOrphanKeys.contains(orphan.canonicalKey) {
            archives.append(BackupSyncPlan.ArchiveItem(
                relativePath: orphan.relativePath,
                destinationURL: orphan.url,
                size: orphan.size
            ))
        }

        copies.sort { $0.relativePath < $1.relativePath }
        moves.sort { $0.toRelativePath < $1.toRelativePath }
        archives.sort { $0.relativePath < $1.relativePath }
        skipped.sort { $0.relativePath < $1.relativePath }

        // Keep only stale temp files that do NOT belong to an active resumable copy.
        let staleToClean = staleTemps.filter { !activePartialPaths.contains($0.standardizedFileURL.path) }

        // 12. Space calculation & pre-flight free-space check.
        let totalCopyBytes = copies.reduce(UInt64(0)) { $0 &+ $1.bytesRemaining }
        var netNeeded: UInt64 = 0
        for c in copies {
            if c.isOverwrite && !policy.archiveReplacedFiles && !c.isSQLiteSessionDB {
                let existingSize = dstEntries[canonicalKey(c.relativePath)]?.size ?? 0
                // Safe temp swap briefly needs the full new file size alongside the old copy.
                netNeeded &+= max(c.bytesRemaining, c.sourceSize > existingSize ? c.sourceSize - existingSize : 0)
            } else {
                netNeeded &+= c.bytesRemaining
            }
        }
        let available = BackupVolumeCheck.availableCapacity(at: dstExists ? backupRoot : volumeURL)
        var issue: BackupPreflightIssue? = nil
        if let avail = available, netNeeded > 0, netNeeded > avail {
            issue = .insufficientSpace(needed: netNeeded, available: avail)
        }

        // 13. Bulk-removal guard (evaluated AFTER rename matching so reorganizations never false-alarm).
        let dstCount = dstEntries.count
        let bulkRemoval = dstCount > 0
            && archives.count >= policy.bulkRemovalMinCount
            && (Double(archives.count) / Double(dstCount)) >= policy.bulkRemovalThresholdRatio

        return BackupSyncPlan(
            destination: destination,
            primaryRoot: primaryRoot,
            backupRoot: backupRoot,
            policy: policy,
            preflightIssue: issue,
            copies: copies,
            moves: moves,
            archives: archives,
            skipped: skipped,
            staleTempFiles: staleToClean,
            destinationFileCount: dstCount,
            destinationCaseSensitive: caseSensitive,
            totalBytesToCopy: totalCopyBytes,
            netAdditionalBytesNeeded: netNeeded,
            availableDestinationBytes: available,
            requiresBulkRemovalConfirmation: bulkRemoval,
            plannedAt: now
        )
    }

    // MARK: Scanning helpers

    private static let scanKeys: [URLResourceKey] = [
        .isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey,
        .fileSizeKey, .contentModificationDateKey, .fileResourceIdentifierKey,
    ]

    private static func scanPrimary(
        root: URL,
        store: IndexStore?,
        policy: BackupSyncPolicy,
        now: Date,
        canonicalKey: (String) -> String,
        entries: inout [String: FileEntry],
        skipped: inout [BackupSyncPlan.SkippedItem]
    ) {
        let rootParts = root.pathComponents
        let fm = FileManager.default
        guard let e = fm.enumerator(
            at: root,
            includingPropertiesForKeys: scanKeys,
            options: [.skipsPackageDescendants]
        ) else { return }

        for case let rawURL as URL in e {
            let rv = try? rawURL.resourceValues(forKeys: Set(scanKeys))
            let url = rawURL.standardizedFileURL
            let parts = url.pathComponents
            guard parts.starts(with: rootParts), parts.count > rootParts.count else { continue }
            let relParts = Array(parts.dropFirst(rootParts.count))
            let relPath = relParts.joined(separator: "/")
            let name = relParts.last ?? ""

            if rv?.isSymbolicLink == true {
                if rv?.isDirectory == true { e.skipDescendants() }
                skipped.append(.init(relativePath: relPath, reason: .symlink))
                continue
            }
            if rv?.isDirectory == true {
                if BackupExclusions.shouldSkipDirectory(relativeComponents: relParts) {
                    e.skipDescendants()
                }
                continue
            }
            guard rv?.isRegularFile == true else { continue }
            if BackupExclusions.shouldSkipFile(name: name) { continue }

            // Skip offline/dataless cloud placeholders without forcing a download.
            if ProjectScanner.isDataless(url) {
                skipped.append(.init(relativePath: relPath, reason: .offlinePlaceholder))
                continue
            }

            let size = UInt64(max(0, rv?.fileSize ?? 0))
            let mtime = rv?.contentModificationDate?.timeIntervalSince1970 ?? 0
            let isCR3 = url.pathExtension.lowercased() == "cr3"
            let isDB = url.pathExtension.lowercased() == "cosessiondb"

            // Skip files currently being written (within settleWindow), except `.cosessiondb` which uses SQLite backup.
            if !isDB, policy.settleWindow > 0, now.timeIntervalSince1970 - mtime < policy.settleWindow {
                skipped.append(.init(relativePath: relPath, reason: .settling))
                continue
            }

            var frameKey: String?
            if isCR3 {
                let ins: Inspection?
                if let cached = store?.cachedInspection(path: url.path, size: size, mtime: mtime), cached.header != .crxpStub {
                    ins = cached
                } else {
                    ins = try? CR3Inspector.inspect(url: url)
                }
                guard let ins else {
                    skipped.append(.init(relativePath: relPath, reason: .damagedCR3))
                    continue
                }
                switch ins.health {
                case .intact:
                    frameKey = ins.key?.description
                case .proxyStub:
                    skipped.append(.init(relativePath: relPath, reason: .proxyStub))
                    continue
                case .corrupt, .truncated, .notCR3:
                    skipped.append(.init(relativePath: relPath, reason: .damagedCR3))
                    continue
                }
            }

            let inode = fileInode(url)
            let ck = canonicalKey(relPath)
            entries[ck] = FileEntry(
                relativePath: relPath, canonicalKey: ck, url: url,
                size: size, mtime: mtime, inode: inode,
                isCR3: isCR3, isSQLiteSessionDB: isDB, frameKey: frameKey
            )
        }
    }

    private static func scanDestination(
        root: URL,
        store: IndexStore?,
        canonicalKey: (String) -> String,
        entries: inout [String: FileEntry],
        tempFiles: inout [URL]
    ) {
        let rootParts = root.pathComponents
        let fm = FileManager.default
        guard let e = fm.enumerator(
            at: root,
            includingPropertiesForKeys: scanKeys,
            options: [.skipsPackageDescendants]
        ) else { return }

        for case let rawURL as URL in e {
            let rv = try? rawURL.resourceValues(forKeys: Set(scanKeys))
            let url = rawURL.standardizedFileURL
            let parts = url.pathComponents
            guard parts.starts(with: rootParts), parts.count > rootParts.count else { continue }
            let relParts = Array(parts.dropFirst(rootParts.count))
            let relPath = relParts.joined(separator: "/")
            let name = relParts.last ?? ""

            if rv?.isSymbolicLink == true {
                if rv?.isDirectory == true { e.skipDescendants() }
                continue
            }
            if rv?.isDirectory == true {
                if BackupExclusions.shouldSkipDirectory(relativeComponents: relParts)
                    || BackupExclusions.isThirdPartyBackupArtifact(relativeComponents: relParts) {
                    e.skipDescendants()
                }
                continue
            }
            guard rv?.isRegularFile == true else { continue }
            if BackupExclusions.isParityTempFile(name: name) {
                tempFiles.append(url)
                continue
            }
            if BackupExclusions.shouldSkipFile(name: name) { continue }

            let size = UInt64(max(0, rv?.fileSize ?? 0))
            let mtime = rv?.contentModificationDate?.timeIntervalSince1970 ?? 0
            let isCR3 = url.pathExtension.lowercased() == "cr3"
            let isDB = url.pathExtension.lowercased() == "cosessiondb"

            var frameKey: String?
            if isCR3 {
                if let cached = store?.cachedInspection(path: url.path, size: size, mtime: mtime), cached.header != .crxpStub {
                    frameKey = cached.key?.description
                } else if let ins = try? CR3Inspector.inspect(url: url), ins.health == .intact {
                    frameKey = ins.key?.description
                }
            }

            let ck = canonicalKey(relPath)
            entries[ck] = FileEntry(
                relativePath: relPath, canonicalKey: ck, url: url,
                size: size, mtime: mtime, inode: fileInode(url),
                isCR3: isCR3, isSQLiteSessionDB: isDB, frameKey: frameKey
            )
        }
    }

    private static func fileInode(_ url: URL) -> UInt64? {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return nil }
        return UInt64(st.st_ino)
    }

    private static func effectiveSQLiteMtime(for dbURL: URL, baseMtime: Double) -> Double {
        let walPath = dbURL.path + "-wal"
        if let attrs = try? FileManager.default.attributesOfItem(atPath: walPath),
           let walDate = attrs[.modificationDate] as? Date {
            return max(baseMtime, walDate.timeIntervalSince1970)
        }
        return baseMtime
    }

    private static func remainingBytes(
        for entry: FileEntry,
        destinationURL: URL,
        partials: [String: BackupPartialRecord],
        activePartialPaths: inout Set<String>
    ) -> UInt64 {
        let partURL = partialURL(for: destinationURL).standardizedFileURL
        guard let rec = partials[entry.relativePath],
              rec.sourceSize == entry.size,
              abs(rec.sourceMtime - entry.mtime) <= 1.0,
              rec.bytesWritten > 0, rec.bytesWritten < entry.size,
              let attrs = try? FileManager.default.attributesOfItem(atPath: partURL.path),
              let onDiskSize = attrs[.size] as? UInt64,
              onDiskSize == rec.bytesWritten else {
            return entry.size
        }
        activePartialPaths.insert(partURL.path)
        return entry.size - rec.bytesWritten
    }

    /// Fast 64 KB head + 64 KB tail xxHash64 fingerprint for pre-filtering non-CR3 rename candidates.
    private static func quickHash(_ url: URL, size: UInt64) -> UInt64? {
        guard let reader = try? FileReader(url: url, noCache: false) else { return nil }
        let sample = 65_536
        var h = XXHash64()
        guard let head = try? reader.read(at: 0, count: sample) else { return nil }
        h.update(head)
        if size > UInt64(sample) {
            let tailOffset = size > UInt64(sample * 2) ? size - UInt64(sample) : UInt64(sample)
            if let tail = try? reader.read(at: tailOffset, count: sample) {
                h.update(tail)
            }
        }
        return h.digest()
    }

    private static func quickHashesMatch(_ a: URL, _ b: URL, size: UInt64) -> Bool {
        guard let ha = quickHash(a, size: size), let hb = quickHash(b, size: size) else { return false }
        return ha == hb
    }
}

// MARK: - Executor

public enum BackupSyncer {
    /// Executes a planned one-way sync. Checks `shouldStop` between files and between 4 MB chunks of
    /// large files so incoming camera transfers or manual pauses halt promptly while keeping partial progress.
    public static func execute(
        plan: BackupSyncPlan,
        store: IndexStore?,
        audit: AuditLog?,
        allowBulkRemoval: Bool = false,
        shouldStop: (@Sendable () -> Bool)? = nil,
        progress: (@Sendable (BackupSyncProgress) -> Void)? = nil
    ) -> BackupSyncResult {
        var result = BackupSyncResult(destination: plan.destination)

        if let issue = plan.preflightIssue {
            result.preflightIssue = issue
            result.finishedAt = Date()
            return result
        }
        if plan.requiresBulkRemovalConfirmation && !allowBulkRemoval {
            result.bulkRemovalBlocked = true
            result.finishedAt = Date()
            return result
        }

        let fm = FileManager.default
        let backupRoot = plan.backupRoot

        // Ensure backup root exists (for newly approved folder suggestions).
        if !fm.fileExists(atPath: backupRoot.path) {
            do {
                try fm.createDirectory(at: backupRoot, withIntermediateDirectories: true)
            } catch {
                result.errors.append("Create backup folder: \(error.localizedDescription)")
                result.finishedAt = Date()
                return result
            }
        }

        // Clean up stale temp/partial files left by earlier abandoned runs.
        for stale in plan.staleTempFiles {
            try? fm.removeItem(at: stale)
        }

        let totalFiles = plan.moves.count + plan.copies.count + plan.archives.count
        let totalBytes = plan.totalBytesToCopy
        var filesDone = 0
        var bytesDone: UInt64 = 0

        func emit(_ phase: String, file: String? = nil) {
            progress?(BackupSyncProgress(
                destinationID: plan.destination.id,
                volumeName: plan.destination.volumeName,
                phase: phase,
                filesDone: filesDone,
                filesTotal: totalFiles,
                bytesDone: bytesDone,
                bytesTotal: totalBytes,
                currentFile: file
            ))
        }

        func checkDisconnected(_ error: Error) -> Bool {
            if let pe = error as? ParityError, case .io(_, let code) = pe {
                if code == ENXIO || code == EIO || code == ENODEV { return true }
            }
            let ns = error as NSError
            if ns.domain == NSPOSIXErrorDomain && [Int(ENXIO), Int(EIO), Int(ENODEV)].contains(ns.code) {
                return true
            }
            return BackupVolumeCheck.mountedVolume(for: backupRoot) == nil || !fm.fileExists(atPath: backupRoot.path)
        }

        // Lazy timestamped archive folder: created only if an archive move actually occurs.
        let runStamp = archiveTimestamp(Date())
        let runArchiveRoot = backupRoot
            .appendingPathComponent(BackupExclusions.archiveFolderName, isDirectory: true)
            .appendingPathComponent(runStamp, isDirectory: true)

        func archiveFile(_ fileURL: URL, relativePath: String) throws {
            let target = uniqueArchiveURL(base: runArchiveRoot.appendingPathComponent(relativePath))
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.moveItem(at: fileURL, to: target)
            result.archiveFolderURL = runArchiveRoot
            audit?.append(.init(action: "backup-archive", source: fileURL.path, destination: target.path,
                                note: "dest=\(plan.destination.volumeName)"))
        }

        // MARK: Phase 1 — Cycle-safe moves & renames

        if !plan.moves.isEmpty {
            emit("Moving renamed files")
            // Stage any move that collides with another move's source or is a case-only rename.
            let destCaseSensitive = plan.destinationCaseSensitive
            func key(_ p: String) -> String {
                let nfc = p.precomposedStringWithCanonicalMapping
                return destCaseSensitive ? nfc : nfc.lowercased()
            }
            let fromKeys = Set(plan.moves.map { key($0.fromRelativePath) })
            var stagedPaths: [Int: URL] = [:]

            for (i, m) in plan.moves.enumerated() {
                if shouldStop?() == true { result.interrupted = true; result.finishedAt = Date(); return result }
                let needsStage = m.isCaseOnlyRename || fromKeys.contains(key(m.toRelativePath))
                if needsStage && fm.fileExists(atPath: m.fromDestinationURL.path) {
                    let stageURL = m.fromDestinationURL.deletingLastPathComponent()
                        .appendingPathComponent(".\(m.fromDestinationURL.lastPathComponent).\(UUID().uuidString.prefix(8)).parity-tmp")
                    do {
                        try fm.moveItem(at: m.fromDestinationURL, to: stageURL)
                        stagedPaths[i] = stageURL
                    } catch {
                        if checkDisconnected(error) { result.disconnected = true; result.finishedAt = Date(); return result }
                        result.errors.append("Rename \(m.fromRelativePath): \(error.localizedDescription)")
                    }
                }
            }

            var manifestAdds: [BackupManifestRecord] = []
            var manifestRemoves: [String] = []
            for (i, m) in plan.moves.enumerated() {
                if shouldStop?() == true {
                    // Roll back any uncompleted staged temp files back to their original paths.
                    for j in i..<plan.moves.count {
                        if let staged = stagedPaths[j], fm.fileExists(atPath: staged.path) {
                            try? fm.moveItem(at: staged, to: plan.moves[j].fromDestinationURL)
                        }
                    }
                    result.interrupted = true
                    break
                }
                let currentSource = stagedPaths[i] ?? m.fromDestinationURL
                guard fm.fileExists(atPath: currentSource.path) else { continue }
                do {
                    try fm.createDirectory(at: m.toDestinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try fm.moveItem(at: currentSource, to: m.toDestinationURL)
                    result.movedCount += 1
                    filesDone += 1
                    manifestRemoves.append(m.fromRelativePath)
                    manifestAdds.append(BackupManifestRecord(
                        relativePath: m.toRelativePath, size: m.size, mtime: m.sourceMtime,
                        xxh64: store?.backupManifest(destinationID: plan.destination.id)[m.fromRelativePath]?.xxh64,
                        primaryInode: m.sourceInode, frameKey: m.frameKey
                    ))
                    audit?.append(.init(action: "backup-move", source: m.fromDestinationURL.path,
                                        destination: m.toDestinationURL.path, frameKey: m.frameKey,
                                        note: "dest=\(plan.destination.volumeName)"))
                    emit("Moving renamed files", file: m.toRelativePath)
                } catch {
                    if let staged = stagedPaths[i], fm.fileExists(atPath: staged.path) {
                        try? fm.moveItem(at: staged, to: m.fromDestinationURL)
                    }
                    if checkDisconnected(error) { result.disconnected = true; break }
                    result.errors.append("Move \(m.fromRelativePath) → \(m.toRelativePath): \(error.localizedDescription)")
                }
            }
            store?.removeBackupManifestEntries(destinationID: plan.destination.id, relativePaths: manifestRemoves)
            store?.recordBackupManifest(destinationID: plan.destination.id, manifestAdds)
            if result.interrupted || result.disconnected {
                result.finishedAt = Date()
                return result
            }
        }

        // MARK: Phase 2 — Verified copies (resumable for large files, online backup for `.cosessiondb`)

        var manifestBatch: [BackupManifestRecord] = []
        var hashBatch: [String: BackupHashRecord] = [:]
        func flushStoreBatches() {
            store?.recordBackupManifest(destinationID: plan.destination.id, manifestBatch)
            store?.recordBackupHashes(destinationID: plan.destination.id, hashBatch)
            manifestBatch.removeAll()
            hashBatch.removeAll()
        }

        for item in plan.copies {
            if shouldStop?() == true { result.interrupted = true; break }
            emit("Copying files", file: item.relativePath)

            do {
                try fm.createDirectory(at: item.destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)

                if item.isSQLiteSessionDB {
                    let ok = try copySQLiteSessionDB(
                        from: item.sourceURL,
                        to: item.destinationURL,
                        shouldStop: shouldStop
                    )
                    if !ok {
                        result.interrupted = true
                        break
                    }
                    let effectiveMtime = max(item.sourceMtime, effectiveWalMtime(for: item.sourceURL))
                    if !applyMetadata(from: item.sourceURL, to: item.destinationURL, overrideMtime: effectiveMtime, tolerance: plan.policy.mtimeTolerance) {
                        result.datesNotPreserved = true
                    }
                    result.copiedCount += 1
                    result.bytesCopied &+= item.sourceSize
                    bytesDone &+= item.bytesRemaining
                    filesDone += 1
                    manifestBatch.append(BackupManifestRecord(
                        relativePath: item.relativePath, size: item.sourceSize, mtime: effectiveMtime,
                        xxh64: nil, primaryInode: item.sourceInode, frameKey: nil
                    ))
                    audit?.append(.init(action: "backup-sqlite", source: item.sourceURL.path,
                                        destination: item.destinationURL.path,
                                        note: "dest=\(plan.destination.volumeName)"))
                } else {
                    let outcome = try copyVerifiedFile(
                        item: item,
                        destinationID: plan.destination.id,
                        policy: plan.policy,
                        store: store,
                        archiveExisting: { existingURL in
                            if plan.policy.archiveReplacedFiles {
                                try archiveFile(existingURL, relativePath: item.relativePath)
                            }
                        },
                        shouldStop: shouldStop,
                        onChunkBytes: { delta in
                            bytesDone &+= delta
                            emit("Copying files", file: item.relativePath)
                        }
                    )
                    switch outcome {
                    case .interrupted(let chunkBytes):
                        result.bytesCopied &+= chunkBytes
                        result.interrupted = true
                    case .sourceChangedMidCopy:
                        // Primary file changed while we copied it; discard temp and let the next pass pick it up.
                        audit?.append(.init(action: "backup-skip-changed", source: item.sourceURL.path,
                                            destination: item.destinationURL.path,
                                            note: "File modified on primary during copy; will retry"))
                    case .completed(let hash, let copiedBytes, let backupMtime, let datesOK):
                        if !datesOK { result.datesNotPreserved = true }
                        result.copiedCount += 1
                        result.bytesCopied &+= copiedBytes
                        filesDone += 1
                        manifestBatch.append(BackupManifestRecord(
                            relativePath: item.relativePath, size: item.sourceSize, mtime: item.sourceMtime,
                            xxh64: hash.hex16, primaryInode: item.sourceInode, frameKey: item.frameKey
                        ))
                        if item.isCR3, let fk = item.frameKey {
                            hashBatch[fk] = BackupHashRecord(
                                primaryMtime: item.sourceMtime,
                                backupMtime: backupMtime,
                                at: Date(),
                                matched: true
                            )
                        }
                        audit?.append(.init(action: "backup-copy", source: item.sourceURL.path,
                                            destination: item.destinationURL.path, frameKey: item.frameKey,
                                            xxh64: hash.hex16, note: "dest=\(plan.destination.volumeName)"))
                    }
                    if result.interrupted { break }
                }

                if manifestBatch.count >= 20 { flushStoreBatches() }
            } catch {
                if checkDisconnected(error) {
                    result.disconnected = true
                    break
                }
                result.errors.append("\(item.relativePath): \(error.localizedDescription)")
                audit?.append(.init(action: "backup-error", source: item.sourceURL.path,
                                    destination: item.destinationURL.path, note: error.localizedDescription))
            }
        }
        flushStoreBatches()

        if result.interrupted || result.disconnected {
            result.finishedAt = Date()
            return result
        }

        // MARK: Phase 3 — Archive or remove orphaned files

        var removedManifestPaths: [String] = []
        for item in plan.archives {
            if shouldStop?() == true { result.interrupted = true; break }
            guard fm.fileExists(atPath: item.destinationURL.path) else {
                removedManifestPaths.append(item.relativePath)
                continue
            }
            emit(plan.policy.archiveRemovedFiles ? "Archiving removed files" : "Removing files", file: item.relativePath)
            do {
                if plan.policy.archiveRemovedFiles {
                    try archiveFile(item.destinationURL, relativePath: item.relativePath)
                    result.archivedCount += 1
                } else {
                    try fm.removeItem(at: item.destinationURL)
                    result.deletedCount += 1
                    audit?.append(.init(action: "backup-delete", source: nil, destination: item.destinationURL.path,
                                        note: "dest=\(plan.destination.volumeName)"))
                }
                removedManifestPaths.append(item.relativePath)
                filesDone += 1
            } catch {
                if checkDisconnected(error) { result.disconnected = true; break }
                result.errors.append("Archive \(item.relativePath): \(error.localizedDescription)")
            }
        }
        store?.removeBackupManifestEntries(destinationID: plan.destination.id, relativePaths: removedManifestPaths)

        // MARK: Phase 4 — Tidy completely empty directories left behind after moves/archives

        if !result.interrupted && !result.disconnected {
            pruneEmptyDirectories(under: backupRoot, primaryRoot: plan.primaryRoot)
        }

        if result.datesNotPreserved {
            audit?.append(.init(action: "backup-warning", destination: backupRoot.path,
                                note: "File dates not kept by destination filesystem"))
        }

        emit("Finishing")
        result.finishedAt = Date()
        return result
    }

    // MARK: Verified Resumable File Copy

    private enum CopyOutcome {
        case completed(hash: UInt64, bytesCopied: UInt64, backupMtime: Double, datesPreserved: Bool)
        case interrupted(bytesCopied: UInt64)
        case sourceChangedMidCopy
    }

    private static func copyVerifiedFile(
        item: BackupSyncPlan.CopyItem,
        destinationID: String,
        policy: BackupSyncPolicy,
        store: IndexStore?,
        archiveExisting: (URL) throws -> Void,
        shouldStop: (@Sendable () -> Bool)?,
        onChunkBytes: (UInt64) -> Void
    ) throws -> CopyOutcome {
        let fm = FileManager.default
        let useResumable = item.sourceSize >= policy.resumableThresholdBytes
        let tmpURL: URL = useResumable
            ? BackupPlanner.partialURL(for: item.destinationURL)
            : item.destinationURL.deletingLastPathComponent()
                .appendingPathComponent(".\(item.destinationURL.lastPathComponent).\(UUID().uuidString.prefix(8)).parity-tmp")

        var hasher = XXHash64()
        var resumeOffset: UInt64 = 0

        // Check for a valid resumable partial checkpoint.
        if useResumable,
           let saved = store?.backupPartials(destinationID: destinationID)[item.relativePath],
           saved.sourceSize == item.sourceSize,
           abs(saved.sourceMtime - item.sourceMtime) <= 1.0,
           saved.bytesWritten > 0, saved.bytesWritten < item.sourceSize,
           let attrs = try? fm.attributesOfItem(atPath: tmpURL.path),
           let diskSize = attrs[.size] as? UInt64,
           diskSize == saved.bytesWritten {
            // Stream the on-disk partial into `hasher` to verify its prefix hash AND prime `hasher`
            // so continuing from `resumeOffset` produces the exact full-file xxHash64.
            if let reader = try? FileReader(url: tmpURL, noCache: true) {
                var checkHash = XXHash64()
                var ok = true
                do {
                    try reader.stream { checkHash.update($0) }
                } catch {
                    ok = false
                }
                if ok && checkHash.digest().hex16 == saved.prefixXXH64 {
                    hasher = checkHash
                    resumeOffset = saved.bytesWritten
                } else {
                    try? fm.removeItem(at: tmpURL)
                    store?.removeBackupPartial(destinationID: destinationID, relativePath: item.relativePath)
                }
            }
        } else if useResumable && fm.fileExists(atPath: tmpURL.path) {
            try? fm.removeItem(at: tmpURL)
            store?.removeBackupPartial(destinationID: destinationID, relativePath: item.relativePath)
        }

        // Open source file.
        let srcFD = open(item.sourceURL.path, O_RDONLY)
        guard srcFD >= 0 else { throw ParityError.io("Open \(item.sourceURL.lastPathComponent)", errno) }
        _ = fcntl(srcFD, F_NOCACHE, 1)
        defer { close(srcFD) }

        // Open temp/partial file for writing (append at resumeOffset if resuming).
        let outFlags: Int32 = resumeOffset > 0 ? (O_WRONLY) : (O_WRONLY | O_CREAT | O_TRUNC)
        let outFD = open(tmpURL.path, outFlags, 0o644)
        guard outFD >= 0 else { throw ParityError.io("Create temp file for \(item.sourceURL.lastPathComponent)", errno) }

        let chunkSize = 4 << 20
        let buf = UnsafeMutableRawPointer.allocate(byteCount: chunkSize, alignment: 16)
        defer { buf.deallocate() }

        var offset = resumeOffset
        var copiedThisPass: UInt64 = 0
        var interrupted = false

        do {
            if resumeOffset > 0 {
                guard lseek(outFD, off_t(resumeOffset), SEEK_SET) == off_t(resumeOffset) else {
                    throw ParityError.io("Seek partial file", errno)
                }
            }
            while offset < item.sourceSize {
                if shouldStop?() == true {
                    interrupted = true
                    break
                }
                let toRead = Int(min(UInt64(chunkSize), item.sourceSize - offset))
                var got = 0
                while got < toRead {
                    let r = pread(srcFD, buf + got, toRead - got, off_t(offset) + off_t(got))
                    if r < 0 {
                        if errno == EINTR { continue }
                        throw ParityError.io("Read \(item.sourceURL.lastPathComponent)", errno)
                    }
                    if r == 0 { break }
                    got += r
                }
                if got == 0 { break }

                let rawPtr = UnsafeRawBufferPointer(start: buf, count: got)
                hasher.update(rawPtr)

                var written = 0
                while written < got {
                    let w = write(outFD, buf + written, got - written)
                    if w < 0 {
                        if errno == EINTR { continue }
                        throw ParityError.io("Write \(item.sourceURL.lastPathComponent)", errno)
                    }
                    written += w
                }
                offset &+= UInt64(got)
                copiedThisPass &+= UInt64(got)
                onChunkBytes(UInt64(got))
            }

            if fcntl(outFD, F_FULLFSYNC) != 0 && fsync(outFD) != 0 {
                throw ParityError.io("Flush \(item.sourceURL.lastPathComponent)", errno)
            }
            close(outFD)
        } catch {
            close(outFD)
            if useResumable && offset > 0 && offset < item.sourceSize {
                // Keep partial checkpoint so an unexpected disconnect can resume later.
                store?.recordBackupPartial(destinationID: destinationID, BackupPartialRecord(
                    relativePath: item.relativePath,
                    sourceSize: item.sourceSize,
                    sourceMtime: item.sourceMtime,
                    bytesWritten: offset,
                    prefixXXH64: hasher.digest().hex16
                ))
            } else if !useResumable {
                unlink(tmpURL.path)
            }
            throw error
        }

        if interrupted {
            if useResumable && offset > 0 && offset < item.sourceSize {
                store?.recordBackupPartial(destinationID: destinationID, BackupPartialRecord(
                    relativePath: item.relativePath,
                    sourceSize: item.sourceSize,
                    sourceMtime: item.sourceMtime,
                    bytesWritten: offset,
                    prefixXXH64: hasher.digest().hex16
                ))
            } else {
                unlink(tmpURL.path)
            }
            return .interrupted(bytesCopied: copiedThisPass)
        }

        // Verify source did not change while we were reading it.
        var postStat = stat()
        guard fstat(srcFD, &postStat) == 0 else {
            unlink(tmpURL.path)
            throw ParityError.io("Stat \(item.sourceURL.lastPathComponent)", errno)
        }
        let postSize = UInt64(postStat.st_size)
        let postMtime = Double(postStat.st_mtimespec.tv_sec) + Double(postStat.st_mtimespec.tv_nsec) / 1e9
        if postSize != item.sourceSize || abs(postMtime - item.sourceMtime) > 1.0 || offset != item.sourceSize {
            unlink(tmpURL.path)
            store?.removeBackupPartial(destinationID: destinationID, relativePath: item.relativePath)
            return .sourceChangedMidCopy
        }

        // Re-read temp file from device (F_NOCACHE) and verify xxHash64 matches streamed source hash.
        let expectedHash = hasher.digest()
        let actualHash = try XXHash64.hashFile(tmpURL, noCache: true)
        guard actualHash == expectedHash else {
            unlink(tmpURL.path)
            store?.removeBackupPartial(destinationID: destinationID, relativePath: item.relativePath)
            throw ParityError.verification("Checksum mismatch copying \(item.relativePath)")
        }

        if item.isCR3 {
            let ins = try CR3Inspector.inspect(url: tmpURL, noCache: true)
            guard ins.health == .intact else {
                unlink(tmpURL.path)
                store?.removeBackupPartial(destinationID: destinationID, relativePath: item.relativePath)
                throw ParityError.verification("Copied CR3 \(item.relativePath) failed integrity check")
            }
        }

        // Archive previous copy before replacing (if overwriting and archiving is enabled).
        if item.isOverwrite && fm.fileExists(atPath: item.destinationURL.path) {
            try archiveExisting(item.destinationURL)
        }

        guard rename(tmpURL.path, item.destinationURL.path) == 0 else {
            let err = errno
            unlink(tmpURL.path)
            throw ParityError.io("Commit \(item.relativePath)", err)
        }
        store?.removeBackupPartial(destinationID: destinationID, relativePath: item.relativePath)

        let datesOK = applyMetadata(from: item.sourceURL, to: item.destinationURL, overrideMtime: nil, tolerance: policy.mtimeTolerance)
        let finalMtime = (try? fm.attributesOfItem(atPath: item.destinationURL.path)[.modificationDate] as? Date)?.timeIntervalSince1970 ?? item.sourceMtime
        return .completed(hash: expectedHash, bytesCopied: copiedThisPass, backupMtime: finalMtime, datesPreserved: datesOK)
    }

    // MARK: Live-safe SQLite Online Backup for `.cosessiondb`

    private static func copySQLiteSessionDB(
        from sourceURL: URL,
        to destinationURL: URL,
        shouldStop: (@Sendable () -> Bool)?
    ) throws -> Bool {
        let tmpURL = destinationURL.deletingLastPathComponent()
            .appendingPathComponent(".\(destinationURL.lastPathComponent).\(UUID().uuidString.prefix(8)).parity-tmp")
        defer {
            unlink(tmpURL.path)
            unlink(tmpURL.path + "-wal")
            unlink(tmpURL.path + "-shm")
            unlink(tmpURL.path + "-journal")
        }

        var srcDB: OpaquePointer?
        let srcRC = sqlite3_open_v2(sourceURL.path, &srcDB, SQLITE_OPEN_READONLY, nil)
        guard srcRC == SQLITE_OK, let src = srcDB else {
            if let s = srcDB { sqlite3_close(s) }
            throw ParityError.io("Open Capture One session database", EIO)
        }
        defer { sqlite3_close(src) }
        sqlite3_busy_timeout(src, 5000)

        var dstDB: OpaquePointer?
        let dstRC = sqlite3_open_v2(tmpURL.path, &dstDB, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil)
        guard dstRC == SQLITE_OK, let dst = dstDB else {
            if let d = dstDB { sqlite3_close(d) }
            throw ParityError.io("Create backup session database", EIO)
        }
        defer { if let d = dstDB { sqlite3_close(d) } }

        guard let backup = sqlite3_backup_init(dst, "main", src, "main") else {
            let msg = sqlite3_errmsg(dst).map { String(cString: $0) } ?? "SQLite backup init failed"
            throw ParityError.unsupported("Backup session database: \(msg)")
        }

        var finished = false
        while true {
            if shouldStop?() == true {
                sqlite3_backup_finish(backup)
                return false
            }
            let rc = sqlite3_backup_step(backup, 256)
            if rc == SQLITE_DONE {
                finished = true
                break
            }
            if rc == SQLITE_OK || rc == SQLITE_BUSY || rc == SQLITE_LOCKED {
                if rc != SQLITE_OK { usleep(25_000) }
                continue
            }
            sqlite3_backup_finish(backup)
            throw ParityError.unsupported("Backup session database failed (SQLite code \(rc))")
        }

        let finishRC = sqlite3_backup_finish(backup)
        guard finished && finishRC == SQLITE_OK else {
            throw ParityError.unsupported("Finalize backup session database failed (SQLite code \(finishRC))")
        }

        // Ensure WAL is not left on the temp DB before closing and swapping.
        sqlite3_exec(dst, "PRAGMA journal_mode=DELETE;", nil, nil, nil)
        sqlite3_close(dst)
        dstDB = nil

        guard rename(tmpURL.path, destinationURL.path) == 0 else {
            throw ParityError.io("Commit session database", errno)
        }
        // Remove any stale WAL/SHM sidecars on the backup so Capture One never mixes old WAL pages with the fresh DB.
        unlink(destinationURL.path + "-wal")
        unlink(destinationURL.path + "-shm")
        unlink(destinationURL.path + "-journal")
        return true
    }

    private static func effectiveWalMtime(for dbURL: URL) -> Double {
        if let attrs = try? FileManager.default.attributesOfItem(atPath: dbURL.path + "-wal"),
           let d = attrs[.modificationDate] as? Date {
            return d.timeIntervalSince1970
        }
        return 0
    }

    // MARK: Metadata, Archive Naming & Empty Directory Cleanup

    /// Copies modification date, creation date, POSIX permissions, and macOS Finder tags.
    /// Returns false if the destination filesystem failed to preserve the modification date.
    @discardableResult
    private static func applyMetadata(from src: URL, to dst: URL, overrideMtime: Double?, tolerance: TimeInterval) -> Bool {
        let fm = FileManager.default
        let srcAttrs = try? fm.attributesOfItem(atPath: src.path)
        let targetMtime = overrideMtime.map { Date(timeIntervalSince1970: $0) } ?? (srcAttrs?[.modificationDate] as? Date)

        var updates: [FileAttributeKey: Any] = [:]
        if let m = targetMtime { updates[.modificationDate] = m }
        if let c = srcAttrs?[.creationDate] { updates[.creationDate] = c }
        if let p = srcAttrs?[.posixPermissions] { updates[.posixPermissions] = p }
        if !updates.isEmpty {
            try? fm.setAttributes(updates, ofItemAtPath: dst.path)
        }

        // Preserve Finder color tags & FinderInfo when present (best-effort; exFAT/SMB may ignore).
        for attrName in ["com.apple.FinderInfo", "com.apple.metadata:_kMDItemUserTags"] {
            let len = getxattr(src.path, attrName, nil, 0, 0, 0)
            if len > 0 {
                var data = [UInt8](repeating: 0, count: len)
                if getxattr(src.path, attrName, &data, len, 0, 0) == len {
                    _ = setxattr(dst.path, attrName, data, len, 0, 0)
                }
            }
        }

        guard let expected = targetMtime?.timeIntervalSince1970,
              let actual = (try? fm.attributesOfItem(atPath: dst.path)[.modificationDate] as? Date)?.timeIntervalSince1970 else {
            return true
        }
        return abs(actual - expected) <= max(tolerance, 2.0)
    }

    private static func archiveTimestamp(_ date: Date) -> String {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyy-MM-dd_HHmmss"
        return fmt.string(from: date)
    }

    private static func uniqueArchiveURL(base: URL) -> URL {
        let fm = FileManager.default
        if !fm.fileExists(atPath: base.path) { return base }
        let dir = base.deletingLastPathComponent()
        let stem = base.deletingPathExtension().lastPathComponent
        let ext = base.pathExtension
        var n = 1
        while true {
            let name = ext.isEmpty ? "\(stem)-\(n)" : "\(stem)-\(n).\(ext)"
            let candidate = dir.appendingPathComponent(name)
            if !fm.fileExists(atPath: candidate.path) { return candidate }
            n += 1
        }
    }

    /// Removes empty directories under `backupRoot` that no longer exist in `primaryRoot`,
    /// never touching `_Parity`, third-party backup folders, or `backupRoot` itself.
    private static func pruneEmptyDirectories(under backupRoot: URL, primaryRoot: URL) {
        let fm = FileManager.default
        let rootParts = backupRoot.pathComponents
        guard let e = fm.enumerator(
            at: backupRoot,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsPackageDescendants]
        ) else { return }

        var dirs: [(url: URL, relPath: String, depth: Int)] = []
        for case let rawURL as URL in e {
            let rv = try? rawURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard rv?.isDirectory == true, rv?.isSymbolicLink != true else { continue }
            let url = rawURL.standardizedFileURL
            let parts = url.pathComponents
            guard parts.starts(with: rootParts), parts.count > rootParts.count else { continue }
            let relParts = Array(parts.dropFirst(rootParts.count))
            if BackupExclusions.shouldSkipDirectory(relativeComponents: relParts)
                || BackupExclusions.isThirdPartyBackupArtifact(relativeComponents: relParts) {
                e.skipDescendants()
                continue
            }
            dirs.append((url, relParts.joined(separator: "/"), relParts.count))
        }

        // Deepest first so nested empty trees collapse cleanly.
        for d in dirs.sorted(by: { $0.depth > $1.depth }) {
            let primaryCounterpart = primaryRoot.appendingPathComponent(d.relPath)
            guard !fm.fileExists(atPath: primaryCounterpart.path) else { continue }
            if let contents = try? fm.contentsOfDirectory(atPath: d.url.path), contents.isEmpty {
                try? fm.removeItem(at: d.url)
            }
        }
    }
}
