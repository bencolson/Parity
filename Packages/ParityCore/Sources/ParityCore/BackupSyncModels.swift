import Foundation
import os
import SQLite3

// MARK: - Exclusions & Policy

/// Shared exclusion rules for backup planning and verification so excluded directories
/// (such as Capture One's preview caches, Parity's `_Parity` archive, and NAS snapshots)
/// are never synced or flagged as missing/extra.
public enum BackupExclusions {
    public static let archiveFolderName = "_Parity"
    /// Subfolder of `_Parity` holding the last few replaced versions of each session database.
    public static let sessionDatabaseHistoryFolderName = "Session Database History"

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

    /// True if `relativeComponents` refers to Capture One's top-level session `Trash` folder or a path inside it.
    public static func isSessionTrash(relativeComponents: [String]) -> Bool {
        guard let first = relativeComponents.first else { return false }
        return first.caseInsensitiveCompare("Trash") == .orderedSame
    }

    /// True if `relativePath` is the session `Trash` folder or inside it.
    public static func isSessionTrashPath(_ relativePath: String) -> Bool {
        isSessionTrash(relativeComponents: relativePath.split(separator: "/").map(String.init))
    }

    /// True if `relativeComponents` is a `CaptureOne/Cache` folder or a file inside it.
    public static func isCaptureOneCache(relativeComponents: [String]) -> Bool {
        guard relativeComponents.count >= 2 else { return false }
        for i in 1..<relativeComponents.count {
            if relativeComponents[i] == "Cache" && relativeComponents[i - 1] == "CaptureOne" {
                return true
            }
        }
        return false
    }

    /// True if `relativePath` lies under any `CaptureOne/Cache` folder.
    public static func isCaptureOneCachePath(_ relativePath: String) -> Bool {
        isCaptureOneCache(relativeComponents: relativePath.split(separator: "/").map(String.init))
    }

    /// True if a directory at `relativeComponents` inside a session should be skipped entirely.
    /// By default skips `CaptureOne/Cache` (`.cop`/`.cot`/`.cof` previews) while preserving
    /// `CaptureOne/Settings*` (adjustments/ratings). Pass `includeCaptureOneCaches: true` to include caches,
    /// and `excludeSessionTrash: true` (used for client drives) to leave out the session's `Trash` folder.
    public static func shouldSkipDirectory(
        relativeComponents: [String],
        includeCaptureOneCaches: Bool = false,
        excludeSessionTrash: Bool = false
    ) -> Bool {
        guard let last = relativeComponents.last else { return false }
        if alwaysExcludedDirectories.contains(last) { return true }
        if excludeSessionTrash && isSessionTrash(relativeComponents: relativeComponents) {
            return true
        }
        if !includeCaptureOneCaches, last == "Cache", relativeComponents.count >= 2,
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
        if isParityStagedMove(name: name) { return true }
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

    static let stagedMoveSuffix = ".parity-stage"

    /// True for a destination file Parity moved aside mid-rename (`.<name>.<id>.parity-stage`).
    /// Unlike `.parity-tmp` scratch files these hold the only copy of a backed-up file, so they are
    /// never deleted as stale: the planner treats them as orphans (rename-matched or archived).
    public static func isParityStagedMove(name: String) -> Bool {
        name.hasSuffix(stagedMoveSuffix)
    }

    /// Original file name of a staged move (`.A_0001.CR3.1a2b3c4d.parity-stage` → `A_0001.CR3`).
    public static func stagedMoveOriginalName(_ name: String) -> String? {
        guard isParityStagedMove(name: name), name.hasPrefix(".") else { return nil }
        var core = String(name.dropFirst().dropLast(stagedMoveSuffix.count))
        guard let dot = core.lastIndex(of: "."), core.distance(from: dot, to: core.endIndex) == 9 else { return nil }
        core = String(core[..<dot])
        return core.isEmpty ? nil : core
    }

    /// True for destination-only third-party backup tool metadata (archives, MHL manifests) that
    /// shouldn't be archived into `_Parity` when continuing a backup started elsewhere.
    /// `primaryTopLevelNames` (lowercased) lists the primary session's own top-level items: a folder
    /// that exists on the primary (e.g. a photographer's own `_Archive`) is user data, not a
    /// third-party artifact, and must be synced like any other folder.
    public static func isThirdPartyBackupArtifact(relativeComponents: [String], primaryTopLevelNames: Set<String> = []) -> Bool {
        guard let first = relativeComponents.first, let last = relativeComponents.last else { return false }
        if thirdPartyTopLevelDirectories.contains(first) && !primaryTopLevelNames.contains(first.lowercased()) { return true }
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
    /// Hold for explicit user confirmation when a sync would overwrite at least this many non-DB files (0 disables).
    public var substantialOverwriteMinCount: Int
    /// Hold for explicit user confirmation when a sync would archive/delete at least this many files
    /// even if below `bulkRemovalThresholdRatio` (0 disables).
    public var substantialArchiveMinCount: Int
    /// Hold for explicit user confirmation when a sync would move/rename at least this many files (0 disables).
    public var substantialMoveMinCount: Int
    /// Stride interval for crash-recovery digests written to SQLite while streaming large files.
    public var strideBytes: UInt64
    /// Minimum free-space headroom reserved on the destination volume.
    public var spaceHeadroomBytes: UInt64
    public var spaceHeadroomRatio: Double
    /// Maximum retries with exponential backoff for transient SMB/NFS errors.
    public var maxTransientRetries: Int
    /// Allow same-volume APFS copy-on-write cloning (`clonefile`). Disabled by default for
    /// verified physical backups; opt-in for fast same-volume staging/tests.
    public var allowSameVolumeClone: Bool
    /// Previous versions of each backed-up `.cosessiondb` kept in `_Parity/Session Database History`
    /// when `archiveReplacedFiles` is on (0 disables). Bounded because the database changes on every edit.
    public var sessionDatabaseHistoryCount: Int
    /// Also write the human-readable transfer log into `<BackupSession>/_Parity/Logs/yyyy-MM-dd/`, so the
    /// record of what was copied travels with the drive.
    public var writesLogsToBackup: Bool = true
    /// Include Capture One preview caches (`CaptureOne/Cache` — `.cop`, `.cot`, `.cof`) in backups.
    /// Off by default because preview caches regenerate automatically and bloat backup transfers.
    public var includeCaptureOneCaches: Bool = false
    /// Leave out the session's `Trash` folder (enabled automatically for client drives).
    public var excludeSessionTrash: Bool = false
    /// Copy settings chosen by the user in place of the automatic ones.
    public var tuning = IoTuningOverrides()
    /// Run as a slow, low-priority background pass (~20% disk I/O & single worker) so backups can
    /// progress during non-stop shooting without interfering with Capture One tethering.
    public var backgroundThrottled: Bool = false
    /// Optional explicit byte-rate ceiling for throttled background passes (nil picks a profile-based ~20% cap).
    public var backgroundBandwidthBytesPerSecond: UInt64? = nil

    /// Returns the effective sync policy for `destination`. Regular backups use this policy as-is;
    /// client drives override archive, log, preview cache, and Trash settings to produce a clean
    /// deliverable master image while preserving safety holds, settle window, throttling, and tuning.
    public func effectivePolicy(for destination: BackupDestination) -> BackupSyncPolicy {
        guard destination.isClientDrive else { return self }
        var p = self
        p.archiveRemovedFiles = false
        p.archiveReplacedFiles = false
        p.writesLogsToBackup = false
        p.includeCaptureOneCaches = true
        p.excludeSessionTrash = true
        return p
    }

    public init(
        archiveRemovedFiles: Bool = true,
        archiveReplacedFiles: Bool = true,
        settleWindow: TimeInterval = 20,
        mtimeTolerance: TimeInterval = 2.0,
        resumableThresholdBytes: UInt64 = 4 << 20,
        bulkRemovalThresholdRatio: Double = 0.25,
        bulkRemovalMinCount: Int = 25,
        substantialOverwriteMinCount: Int = 10,
        substantialArchiveMinCount: Int = 25,
        substantialMoveMinCount: Int = 50,
        strideBytes: UInt64 = 64 << 20,
        spaceHeadroomBytes: UInt64 = 256 << 20,
        spaceHeadroomRatio: Double = 0.01,
        maxTransientRetries: Int = 3,
        allowSameVolumeClone: Bool = false,
        sessionDatabaseHistoryCount: Int = 10
    ) {
        self.archiveRemovedFiles = archiveRemovedFiles
        self.archiveReplacedFiles = archiveReplacedFiles
        self.settleWindow = settleWindow
        self.mtimeTolerance = mtimeTolerance
        self.resumableThresholdBytes = resumableThresholdBytes
        self.bulkRemovalThresholdRatio = bulkRemovalThresholdRatio
        self.bulkRemovalMinCount = bulkRemovalMinCount
        self.substantialOverwriteMinCount = max(substantialOverwriteMinCount, 0)
        self.substantialArchiveMinCount = max(substantialArchiveMinCount, 0)
        self.substantialMoveMinCount = max(substantialMoveMinCount, 0)
        self.strideBytes = max(strideBytes, 1 << 20)
        self.spaceHeadroomBytes = spaceHeadroomBytes
        self.spaceHeadroomRatio = spaceHeadroomRatio
        self.maxTransientRetries = max(maxTransientRetries, 0)
        self.allowSameVolumeClone = allowSameVolumeClone
        self.sessionDatabaseHistoryCount = max(sessionDatabaseHistoryCount, 0)
    }
}

// MARK: - Plan & Result Types

public enum BackupPreflightIssue: Sendable, Hashable {
    case driveNotConnected
    case destinationFolderMissing
    /// The backup is set to a whole drive, so everything else on it would count as removed from the session.
    case destinationIsWholeDrive
    case volumeUUIDMismatch(expected: String, actual: String)
    case destinationOpenInCaptureOne
    case permissionDenied(String)
    case insufficientSpace(needed: UInt64, available: UInt64)
    case incompatiblePaths([String])
    case sourceMissing

    public var message: String {
        switch self {
        case .driveNotConnected:
            return "Backup drive is not connected."
        case .destinationFolderMissing:
            return "Backup folder is missing on the mounted drive (it may have been moved or renamed)."
        case .destinationIsWholeDrive:
            return "This backup is set to the whole drive, so Parity won't sync to it. Remove it in Settings › Backups and add the drive again to use a folder for this session."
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
        case .incompatiblePaths(let reasons):
            if let first = reasons.first {
                let extra = reasons.count > 1 ? " (+\(reasons.count - 1) more)" : ""
                return "Destination filesystem cannot store all session files: \(first)\(extra)."
            }
            return "Destination filesystem cannot store one or more session files."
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
        /// Overwrite forced because the backup copy failed a checksum comparison although its size and
        /// date match (it was altered in place). Never resolved as a date-only change.
        public var isRepair: Bool = false
        public var isSQLiteSessionDB: Bool
        public var isCR3: Bool
        public var frameKey: String?
        /// True when overwriting `destinationURL` would replace an intact, non-trash CR3 capture
        /// whose `FrameKey` differs from `frameKey` and has no copy anywhere in the master session.
        public var replacesBackupOnlyCapture: Bool = false
        /// Remaining bytes to transfer, accounting for any valid on-disk `.parity-part` checkpoint.
        public var bytesRemaining: UInt64

        private static let captureExtensions: Set<String> = [
            "cr3", "cr2", "crw", "nef", "nrw", "arw", "srf", "sr2", "dng",
            "raf", "orf", "rw2", "pef", "iiq", "3fr", "fff", "erf", "mef",
            "mrw", "x3f", "gpr", "eip",
            "mov", "mp4", "m4v", "mxf", "crm", "r3d", "braw", "avi", "mts", "m2ts",
        ]

        private static let sidecarExtensions: Set<String> = [
            "cos", "xmp", "eip",
        ]

        /// True for camera originals (RAWs and camera video) so captures always back up ahead of
        /// sidecars, session databases, and caches.
        public var isCaptureFile: Bool {
            if isCR3 { return true }
            let ext = (relativePath as NSString).pathExtension.lowercased()
            return Self.captureExtensions.contains(ext)
        }

        /// Copy priority tier (lower copies first):
        /// 0 = active captures, 1 = trashed captures, 2 = other session files/exports,
        /// 3 = sidecars & `.cosessiondb`, 4 = Capture One preview caches.
        public var copyPriorityTier: Int {
            let parts = relativePath.split(separator: "/").map(String.init)
            if parts.count >= 2 {
                for i in 0..<(parts.count - 1) where parts[i] == "CaptureOne" && parts[i + 1] == "Cache" {
                    return 4
                }
            }
            if isSQLiteSessionDB { return 3 }
            if isCaptureFile {
                let inTrash = parts.contains { $0.caseInsensitiveCompare("Trash") == .orderedSame }
                return inTrash ? 1 : 0
            }
            let ext = (relativePath as NSString).pathExtension.lowercased()
            if ext == "cos" || ext == "xmp" { return 3 }
            return 2
        }

        /// Orders captures before sidecars and caches, newest first within each tier.
        public static func isHigherPriority(_ lhs: CopyItem, _ rhs: CopyItem) -> Bool {
            if lhs.copyPriorityTier != rhs.copyPriorityTier {
                return lhs.copyPriorityTier < rhs.copyPriorityTier
            }
            if lhs.sourceMtime != rhs.sourceMtime {
                return lhs.sourceMtime > rhs.sourceMtime
            }
            if lhs.isOverwrite != rhs.isOverwrite {
                return !lhs.isOverwrite
            }
            return lhs.relativePath < rhs.relativePath
        }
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
        /// Path used inside `_Parity/<timestamp>/` (differs from `relativePath` for staged moves,
        /// which are archived under their original file name).
        public var archiveRelativePath: String
        public var isCR3: Bool
        public var frameKey: String?
        /// True when this is an intact, non-trash camera capture (`CR3`) whose `FrameKey` has no
        /// matching copy anywhere in the master session.
        public var isBackupOnlyCapture: Bool

        public init(
            relativePath: String,
            destinationURL: URL,
            size: UInt64,
            archiveRelativePath: String,
            isCR3: Bool = false,
            frameKey: String? = nil,
            isBackupOnlyCapture: Bool = false
        ) {
            self.relativePath = relativePath
            self.destinationURL = destinationURL
            self.size = size
            self.archiveRelativePath = archiveRelativePath
            self.isCR3 = isCR3
            self.frameKey = frameKey
            self.isBackupOnlyCapture = isBackupOnlyCapture
        }
    }

    public enum SkipReason: String, Sendable, Hashable {
        case proxyStub
        case damagedCR3
        case offlinePlaceholder
        case settling
        case symlink
        case incompatiblePath
        case insufficientSpace
    }

    public struct SkippedItem: Sendable, Hashable {
        public var relativePath: String
        public var reason: SkipReason
    }

    public var destination: BackupDestination
    public var primaryRoot: URL
    public var backupRoot: URL
    public var policy: BackupSyncPolicy
    public var sourceProfile: BackupVolumeProfile
    public var volumeProfile: BackupVolumeProfile
    public var preflightIssue: BackupPreflightIssue?
    public var preflightWarnings: [String]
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
    /// Reasons why a sync plan is held for operator review before modifying the backup destination.
    public enum HoldReason: Sendable, Hashable {
        case backupOnlyCaptures(count: Int)
        case bulkRemoval(count: Int, ratio: Double)
        case substantialOverwrites(count: Int)
        case substantialArchives(count: Int)
        case substantialRestructure(moveCount: Int)

        public func description(archiveRemovedFiles: Bool) -> String {
            let verb = archiveRemovedFiles ? "archive to _Parity" : "permanently delete"
            switch self {
            case .backupOnlyCaptures(let n):
                return "\(n.formatted()) camera \(n == 1 ? "capture exists" : "captures exist") only on backup storage (missing from master)."
            case .bulkRemoval(let n, let ratio):
                let pct = Int((ratio * 100).rounded())
                return "Would \(verb) \(n.formatted()) \(n == 1 ? "file" : "files") (\(pct)% of the backup)."
            case .substantialOverwrites(let n):
                return "Would overwrite \(n.formatted()) existing \(n == 1 ? "file" : "files") on backup."
            case .substantialArchives(let n):
                return "Would \(verb) \(n.formatted()) \(n == 1 ? "file" : "files")."
            case .substantialRestructure(let n):
                return "Would move or rename \(n.formatted()) \(n == 1 ? "file" : "files") on backup."
            }
        }
    }

    /// A destructive change (removal or replacement) on a client drive held back until a qualifying
    /// regular backup has a recorded, checksum-verified copy of the version about to be removed or replaced.
    public struct DeferredClientChange: Sendable, Hashable {
        public enum Kind: String, Sendable, Hashable {
            case removal
            case replacement
        }
        public var relativePath: String
        public var kind: Kind
        public var size: UInt64

        public init(relativePath: String, kind: Kind, size: UInt64) {
            self.relativePath = relativePath
            self.kind = kind
            self.size = size
        }
    }

    public var requiresBulkRemovalConfirmation: Bool
    public var plannedAt: Date
    /// Reasons for primary files skipped because the destination filesystem cannot store their path
    /// or size (illegal exFAT/FAT32 characters, case collisions, >4 GB FAT32 limit) while the rest
    /// of the session still copies.
    public var incompatiblePaths: [String] = []
    /// Files deferred because the destination didn't have enough free space after fitting higher-
    /// priority / newer captures.
    public var spaceSkippedCopies: [CopyItem] = []
    /// Client-drive removals or replacements held back because no qualifying regular backup has
    /// recorded a checksum-verified copy of the existing version yet. New files still copy.
    public var deferredForRegularBackup: [DeferredClientChange] = []
    /// Volume names of regular backup drives that need to catch up before `deferredForRegularBackup` can run.
    public var waitingOnRegularBackups: [String] = []
    /// True on a client drive when an empty (or Finder-metadata-only) `Trash` directory exists on the
    /// destination and needs to be removed so the drive is clean for handover.
    public var hasExcludedTrashDirectory: Bool = false
    /// True when this plan was narrowed to brand-new copies (`!isOverwrite`) only so held changes
    /// (overwrites, moves, archives, deletions) wait for review while new captures still back up.
    public var additiveOnly: Bool = false
    /// Set once same-size overwrites have been compared with their backup copies, so a fan-out run
    /// doesn't compare them again when it hands the remainder to `execute`.
    var identicalOverwritesResolved = false

    /// Brand-new files that do not exist on the backup yet.
    public var newFileCopies: [CopyItem] {
        copies.filter { !$0.isOverwrite }
    }

    /// Returns a narrowed plan containing only brand-new copies (`!isOverwrite`) when the drive
    /// itself is safe to write to (`preflightIssue == nil`) and at least one brand-new file can be
    /// copied while held overwrites, moves, archives, and deletions wait for review.
    public func additiveOnlyPlan() -> BackupSyncPlan? {
        guard preflightIssue == nil else { return nil }
        let newCopies = newFileCopies
        guard !newCopies.isEmpty else { return nil }
        var narrowed = self
        narrowed.copies = newCopies
        narrowed.moves = []
        narrowed.archives = []
        narrowed.staleTempFiles = []
        narrowed.requiresBulkRemovalConfirmation = false
        narrowed.totalBytesToCopy = newCopies.reduce(UInt64(0)) { $0 &+ $1.bytesRemaining }
        narrowed.additiveOnly = true
        return narrowed
    }

    /// Orphaned intact, non-trash camera captures present on the backup with no copy in the master session.
    public var backupOnlyCaptureArchives: [ArchiveItem] {
        archives.filter(\.isBackupOnlyCapture)
    }

    /// Same-path overwrites that would replace an intact, non-trash backup-only CR3 capture.
    public var backupOnlyCaptureOverwrites: [CopyItem] {
        copies.filter(\.replacesBackupOnlyCapture)
    }

    /// True when syncing would archive, delete, or overwrite camera captures that exist only on backup storage.
    public var requiresBackupOnlyConfirmation: Bool {
        !backupOnlyCaptureArchives.isEmpty || !backupOnlyCaptureOverwrites.isEmpty
    }

    /// Overwritten files excluding Capture One `.cosessiondb` (which updates on every edit).
    public var nonDatabaseOverwrites: [CopyItem] {
        copies.filter { $0.isOverwrite && !$0.isSQLiteSessionDB }
    }

    /// All active safety hold reasons requiring explicit operator review before running this plan.
    public var holdReasons: [HoldReason] {
        var reasons: [HoldReason] = []
        let backupOnlyCount = backupOnlyCaptureArchives.count + backupOnlyCaptureOverwrites.count
        if backupOnlyCount > 0 {
            reasons.append(.backupOnlyCaptures(count: backupOnlyCount))
        }
        if requiresBulkRemovalConfirmation {
            let ratio = destinationFileCount > 0 ? Double(archives.count) / Double(destinationFileCount) : 1.0
            reasons.append(.bulkRemoval(count: archives.count, ratio: ratio))
        } else if policy.substantialArchiveMinCount > 0 && archives.count >= policy.substantialArchiveMinCount {
            reasons.append(.substantialArchives(count: archives.count))
        }
        let overwriteCount = nonDatabaseOverwrites.count
        if policy.substantialOverwriteMinCount > 0 && overwriteCount >= policy.substantialOverwriteMinCount {
            reasons.append(.substantialOverwrites(count: overwriteCount))
        }
        if policy.substantialMoveMinCount > 0 && moves.count >= policy.substantialMoveMinCount {
            reasons.append(.substantialRestructure(moveCount: moves.count))
        }
        return reasons
    }

    /// True when substantial-change thresholds (overwrites, archive count, or major restructure) are met.
    public var requiresSubstantialChangeConfirmation: Bool {
        holdReasons.contains {
            switch $0 {
            case .substantialOverwrites, .substantialArchives, .substantialRestructure:
                return true
            case .backupOnlyCaptures, .bulkRemoval:
                return false
            }
        }
    }

    /// True when any safety guard holds this plan for operator review (Trial Sync).
    public var requiresConfirmation: Bool {
        !holdReasons.isEmpty
    }

    /// Total bytes across all files scheduled to be archived/deleted.
    public var totalBytesToArchive: UInt64 {
        archives.reduce(UInt64(0)) { $0 &+ $1.size }
    }

    public var isEmpty: Bool {
        copies.isEmpty && moves.isEmpty && archives.isEmpty && deferredForRegularBackup.isEmpty && !hasExcludedTrashDirectory
    }
    public var hasWork: Bool {
        !copies.isEmpty || !moves.isEmpty || !archives.isEmpty || !staleTempFiles.isEmpty || hasExcludedTrashDirectory
    }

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
        if !deferredForRegularBackup.isEmpty {
            let waiting = waitingOnRegularBackups.isEmpty ? "regular backup" : waitingOnRegularBackups.joined(separator: ", ")
            parts.append("\(deferredForRegularBackup.count.formatted()) waiting on \(waiting)")
        }
        return parts.isEmpty ? "Up to date" : parts.joined(separator: " · ")
    }
}

/// Exact set of reviewed operations approved by the user from a `BackupSyncPlan`.
/// Validated unconditionally against a fresh plan right before execution so newly appearing
/// archives, overwrites, moves, or backup-only captures never slip through unreviewed.
public struct BackupSyncApproval: Sendable, Hashable {
    public struct MovePair: Sendable, Hashable {
        public var from: String
        public var to: String

        public init(from: String, to: String) {
            self.from = from
            self.to = to
        }
    }

    public var archivePaths: Set<String>
    public var backupOnlyPaths: Set<String>
    public var overwritePaths: Set<String>
    public var movePairs: Set<MovePair>
    /// Policy flags captured when the user reviewed the plan so a toggle from Archive → permanent Delete
    /// between preview and execution cannot slip through under an Archive approval.
    public var archiveRemovedFiles: Bool?
    public var archiveReplacedFiles: Bool?

    public init(
        archivePaths: Set<String> = [],
        backupOnlyPaths: Set<String> = [],
        overwritePaths: Set<String> = [],
        movePairs: Set<MovePair> = [],
        archiveRemovedFiles: Bool? = nil,
        archiveReplacedFiles: Bool? = nil
    ) {
        self.archivePaths = archivePaths
        self.backupOnlyPaths = backupOnlyPaths
        self.overwritePaths = overwritePaths
        self.movePairs = movePairs
        self.archiveRemovedFiles = archiveRemovedFiles
        self.archiveReplacedFiles = archiveReplacedFiles
    }

    /// Approves every reviewed archive, backup-only capture, overwrite, and move in `plan`.
    public init(plan: BackupSyncPlan) {
        self.archivePaths = Set(plan.archives.map(\.relativePath))
        self.backupOnlyPaths = Set(
            plan.backupOnlyCaptureArchives.map(\.relativePath)
                + plan.backupOnlyCaptureOverwrites.map(\.relativePath)
        )
        self.overwritePaths = Set(plan.nonDatabaseOverwrites.map(\.relativePath))
        self.movePairs = Set(plan.moves.map { MovePair(from: $0.fromRelativePath, to: $0.toRelativePath) })
        self.archiveRemovedFiles = plan.policy.archiveRemovedFiles
        self.archiveReplacedFiles = plan.policy.archiveReplacedFiles
    }

    public func approvesBackupOnly(_ plan: BackupSyncPlan) -> Bool {
        plan.backupOnlyCaptureArchives.allSatisfy { backupOnlyPaths.contains($0.relativePath) }
            && plan.backupOnlyCaptureOverwrites.allSatisfy { backupOnlyPaths.contains($0.relativePath) }
    }

    public func approvesArchives(_ plan: BackupSyncPlan) -> Bool {
        if let approvedArchiveMode = archiveRemovedFiles, approvedArchiveMode && !plan.policy.archiveRemovedFiles && !plan.archives.isEmpty {
            return false
        }
        return plan.archives.allSatisfy { archivePaths.contains($0.relativePath) }
    }

    public func approvesOverwrites(_ plan: BackupSyncPlan) -> Bool {
        if let approvedReplaceMode = archiveReplacedFiles, approvedReplaceMode && !plan.policy.archiveReplacedFiles && !plan.nonDatabaseOverwrites.isEmpty {
            return false
        }
        return plan.nonDatabaseOverwrites.allSatisfy { overwritePaths.contains($0.relativePath) }
    }

    public func approvesMoves(_ plan: BackupSyncPlan) -> Bool {
        plan.moves.allSatisfy { movePairs.contains(MovePair(from: $0.fromRelativePath, to: $0.toRelativePath)) }
    }

    /// True if every archive, backup-only capture, non-DB overwrite, and move (`from -> to`) on `freshPlan`
    /// is covered by this reviewed approval — regardless of whether each individual category crosses a hold threshold.
    public func approves(_ freshPlan: BackupSyncPlan) -> Bool {
        approvesBackupOnly(freshPlan)
            && approvesArchives(freshPlan)
            && approvesOverwrites(freshPlan)
            && approvesMoves(freshPlan)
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
    public var bytesPerSecond: Double?
    public var estimatedSecondsRemaining: Double?
    /// Set while the drive is writing far below its normal speed.
    public var slowDrive: SlowDrive?

    public init(
        destinationID: String,
        volumeName: String,
        phase: String,
        filesDone: Int,
        filesTotal: Int,
        bytesDone: UInt64,
        bytesTotal: UInt64,
        currentFile: String? = nil,
        bytesPerSecond: Double? = nil,
        estimatedSecondsRemaining: Double? = nil,
        slowDrive: SlowDrive? = nil
    ) {
        self.destinationID = destinationID
        self.volumeName = volumeName
        self.phase = phase
        self.filesDone = filesDone
        self.filesTotal = filesTotal
        self.bytesDone = bytesDone
        self.bytesTotal = bytesTotal
        self.currentFile = currentFile
        self.bytesPerSecond = bytesPerSecond
        self.estimatedSecondsRemaining = estimatedSecondsRemaining
        self.slowDrive = slowDrive
    }
}

/// One entry of `BackupSyncResult.errors`, split up for display.
public struct BackupIssue: Sendable, Hashable {
    public var volumeName: String
    /// File name, or nil when the problem isn't about one file.
    public var file: String?
    /// The file's folder within the session; nil at its top level.
    public var folder: String?
    public var reason: String

    /// `error` is "relative/path: reason". Anything else is shown whole.
    public init(volumeName: String, error: String) {
        self.volumeName = volumeName
        guard let split = error.range(of: ": ") else { reason = error; return }
        let path = String(error[..<split.lowerBound])
        guard !path.isEmpty, path.contains("/") || !(path as NSString).pathExtension.isEmpty else { reason = error; return }
        file = (path as NSString).lastPathComponent
        let parent = (path as NSString).deletingLastPathComponent
        folder = parent.isEmpty ? nil : parent
        reason = String(error[split.upperBound...])
    }

    /// Plain text, for the clipboard.
    public static func text(_ issues: [BackupIssue]) -> String {
        issues.map { i in
            let path = [i.folder, i.file].compactMap { $0 }.joined(separator: "/")
            return "\(i.volumeName): " + (path.isEmpty ? i.reason : "\(path)\n  \(i.reason)")
        }.joined(separator: "\n")
    }
}

public struct BackupSyncResult: Sendable, Hashable {
    public var destination: BackupDestination
    public var copiedCount: Int = 0
    public var movedCount: Int = 0
    public var archivedCount: Int = 0
    public var deletedCount: Int = 0
    public var clonedCount: Int = 0
    public var fanoutSharedCount: Int = 0
    public var bytesCopied: UInt64 = 0
    public var interrupted: Bool = false
    public var disconnected: Bool = false
    /// Stopped early after several consecutive destination I/O errors on a mounted drive.
    public var driveFailing: Bool = false
    public var datesNotPreserved: Bool = false
    public var metadataDegraded: Bool = false
    /// The destination filesystem didn't confirm a file or directory flush, so the copies are
    /// verified but may not survive a power cut until the filesystem writes them out itself.
    public var durabilityUnconfirmed: Bool = false
    /// Removals skipped because the file was back in the master session by the time of removing it.
    public var keptReappearedCount: Int = 0
    /// Archiving or deletion of old backup copies was postponed (or stopped partway through) because
    /// earlier copies failed/changed or the master session became unavailable. Cleanup runs on the next clean pass.
    public var cleanupPostponed: Bool = false
    public var resumedZeroRereadCount: Int = 0
    public var strideRecoveredCount: Int = 0
    /// Backup copies re-copied because they failed a checksum comparison.
    public var repairedCount: Int = 0
    /// Overwrites skipped because the backup copy was byte-identical; only its dates were corrected.
    public var datesCorrectedCount: Int = 0
    public var preflightIssue: BackupPreflightIssue?
    public var bulkRemovalBlocked: Bool = false
    public var backupOnlyBlocked: Bool = false
    public var confirmationBlocked: Bool = false
    /// Files skipped because the destination didn't have enough space for the full plan (newer
    /// captures that fit still copied).
    public var spaceSkippedCount: Int = 0
    public var spaceSkippedBytes: UInt64 = 0
    /// Files skipped because their name or size wasn't valid on the destination filesystem (every
    /// other file still copied).
    public var incompatibleSkippedCount: Int = 0
    public var incompatibleSkippedReasons: [String] = []
    /// Removals or replacements on a client drive held back until a regular backup has a verified copy.
    public var deferredForRegularBackupCount: Int = 0
    public var waitingOnRegularBackups: [String] = []
    public var archiveFolderURL: URL?
    public var errors: [String] = []
    /// Files skipped because they changed on the primary while being copied. Not errors (the next
    /// pass picks them up), but reported so a run is never silently "up to date" while files lag.
    public var changedDuringCopy: [String] = []
    /// nil on network shares (their writes land in memory first) and when too little was copied to tell.
    public var writeSpeed: WriteSpeed?
    public var finishedAt: Date = Date()

    public init(destination: BackupDestination) {
        self.destination = destination
    }

    public var succeeded: Bool {
        preflightIssue == nil
            && !bulkRemovalBlocked && !backupOnlyBlocked && !confirmationBlocked
            && !interrupted && !disconnected && !driveFailing
            && spaceSkippedCount == 0 && incompatibleSkippedCount == 0
            && deferredForRegularBackupCount == 0
            && errors.isEmpty
    }
}
