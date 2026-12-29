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
    /// Copy settings chosen by the user in place of the automatic ones.
    public var tuning = IoTuningOverrides()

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

    public var requiresBulkRemovalConfirmation: Bool
    public var plannedAt: Date
    /// Set once same-size overwrites have been compared with their backup copies, so a fan-out run
    /// doesn't compare them again when it hands the remainder to `execute`.
    var identicalOverwritesResolved = false

    /// Orphaned intact, non-trash CR3 captures present on the backup with no copy in the master session.
    public var backupOnlyCaptureArchives: [ArchiveItem] {
        archives.filter(\.isBackupOnlyCapture)
    }

    /// True when syncing would archive/delete camera captures that exist only on backup storage.
    public var requiresBackupOnlyConfirmation: Bool {
        !backupOnlyCaptureArchives.isEmpty
    }

    /// Overwritten files excluding Capture One `.cosessiondb` (which updates on every edit).
    public var nonDatabaseOverwrites: [CopyItem] {
        copies.filter { $0.isOverwrite && !$0.isSQLiteSessionDB }
    }

    /// All active safety hold reasons requiring explicit operator review before running this plan.
    public var holdReasons: [HoldReason] {
        var reasons: [HoldReason] = []
        let backupOnlyCount = backupOnlyCaptureArchives.count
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
        self.backupOnlyPaths = Set(plan.backupOnlyCaptureArchives.map(\.relativePath))
        self.overwritePaths = Set(plan.nonDatabaseOverwrites.map(\.relativePath))
        self.movePairs = Set(plan.moves.map { MovePair(from: $0.fromRelativePath, to: $0.toRelativePath) })
        self.archiveRemovedFiles = plan.policy.archiveRemovedFiles
        self.archiveReplacedFiles = plan.policy.archiveReplacedFiles
    }

    public func approvesBackupOnly(_ plan: BackupSyncPlan) -> Bool {
        plan.backupOnlyCaptureArchives.allSatisfy { backupOnlyPaths.contains($0.relativePath) }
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
    public var datesNotPreserved: Bool = false
    public var metadataDegraded: Bool = false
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
        preflightIssue == nil && !bulkRemovalBlocked && !backupOnlyBlocked && !confirmationBlocked && !interrupted && !disconnected && errors.isEmpty
    }
}

// MARK: - Volume & Mount Helpers

public enum BackupVolumeCheck {
    /// Returns the mounted volume URL containing `url` without triggering any network auto-mount.
    /// For `/Volumes/<Name>/...`, requires an actual mount under `/Volumes/<Name>` (never falls back to `/`).
    public static func mountedVolume(for url: URL) -> URL? {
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
        return availableCapacity(important: rv?.volumeAvailableCapacityForImportantUsage, plain: rv?.volumeAvailableCapacity)
    }

    /// `important` adds what macOS could reclaim to the plain free space, so it should never be the smaller one.
    /// It sometimes reads 0 on a drive with plenty free, which would refuse a backup that fits.
    static func availableCapacity(important: Int64?, plain: Int?) -> UInt64? {
        [important, plain.map(Int64.init)].compactMap { $0 }.filter { $0 >= 0 }.max().map(UInt64.init)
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
        /// Set for staged moves: the original relative path, used when archiving.
        var archivePath: String? = nil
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
        destinationProfileOverride: BackupVolumeProfile? = nil,
        now: Date = Date()
    ) -> BackupSyncPlan {
        let fm = FileManager.default
        let primaryRoot = primarySession.url.standardizedFileURL.resolvingSymlinksInPath()
        let rawBackupRoot = destination.backupURL.standardizedFileURL

        func fail(_ issue: BackupPreflightIssue, srcProfile: BackupVolumeProfile = BackupVolumeProfile(), profile: BackupVolumeProfile = BackupVolumeProfile()) -> BackupSyncPlan {
            BackupSyncPlan(
                destination: destination, primaryRoot: primaryRoot, backupRoot: rawBackupRoot, policy: policy,
                sourceProfile: srcProfile, volumeProfile: profile, preflightIssue: issue, preflightWarnings: [],
                copies: [], moves: [], archives: [], skipped: [], staleTempFiles: [],
                destinationFileCount: 0, destinationCaseSensitive: profile.isCaseSensitive,
                totalBytesToCopy: 0, netAdditionalBytesNeeded: 0, availableDestinationBytes: nil,
                requiresBulkRemovalConfirmation: false, plannedAt: now
            )
        }

        // 1. Verify primary root exists.
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: primaryRoot.path, isDirectory: &isDir), isDir.boolValue else {
            return fail(.sourceMissing)
        }

        // Top-level names on the primary (lowercased). A destination folder that also exists here is
        // user data, never a third-party backup artifact.
        let primaryTopLevelNames = Set(((try? fm.contentsOfDirectory(atPath: primaryRoot.path)) ?? []).map { $0.lowercased() })

        // 2. Check mount without triggering network auto-mount.
        guard let volumeURL = BackupVolumeCheck.mountedVolume(for: rawBackupRoot) else {
            return fail(.driveNotConnected)
        }

        // 3. Guard against swapped drives sharing the same volume name (fail closed if UUID unreadable).
        if let expectedUUID = destination.volumeUUID {
            let actualUUID = try? volumeURL.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
            if actualUUID != expectedUUID {
                return fail(.volumeUUIDMismatch(expected: expectedUUID, actual: actualUUID ?? "unknown"))
            }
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

        // A sync mirrors the session, archiving whatever else is there: never point that at a whole drive.
        if BackupDiscovery.isVolumeRoot(backupRoot) {
            return fail(.destinationIsWholeDrive)
        }

        // 5. Refuse to write into a backup session currently open in Capture One.
        if let openURL = openCaptureOneSessionURL?.standardizedFileURL.resolvingSymlinksInPath(),
           openURL == backupRoot {
            return fail(.destinationOpenInCaptureOne)
        }

        // 6. Probe read/write permissions and read-only mounts cleanly before walking trees.
        let probeURL = dstExists ? backupRoot : volumeURL
        if (try? probeURL.resourceValues(forKeys: [.volumeIsReadOnlyKey]).volumeIsReadOnly) == true {
            return fail(.permissionDenied("Backup drive is mounted read-only"))
        }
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
            if access(backupRoot.path, W_OK) != 0 {
                let err = errno
                if err == EROFS {
                    return fail(.permissionDenied("Backup drive is mounted read-only"))
                }
                if err == EACCES || err == EPERM {
                    return fail(.permissionDenied("Backup folder is not writable"))
                }
            }
        }

        let sourceProfile = BackupVolumeProfile.probe(at: primaryRoot)
        let profile = destinationProfileOverride ?? BackupVolumeProfile.probe(at: dstExists ? backupRoot : volumeURL)
        let caseSensitive = profile.isCaseSensitive
        let effectiveTolerance = max(policy.mtimeTolerance, profile.timestampTolerance)
        func canonicalKey(_ relPath: String) -> String {
            let nfc = relPath.precomposedStringWithCanonicalMapping
            return caseSensitive ? nfc : nfc.lowercased()
        }

        // 7. Scan primary tree (detecting case/Unicode collisions, unreadable folders, and filesystem incompatibilities).
        var primaryEntries: [String: FileEntry] = [:] // canonicalKey -> FileEntry
        var skipped: [BackupSyncPlan.SkippedItem] = []
        var skippedPrimaryFrameKeys = Set<String>()
        var incompatiblePaths: [String] = []
        var unreadablePrimaryPrefixes: [String] = []
        var preflightWarnings: [String] = []
        if let readErr = scanPrimary(
            root: primaryRoot, store: store, policy: policy, sourceProfile: sourceProfile, profile: profile, now: now,
            canonicalKey: canonicalKey, entries: &primaryEntries, skipped: &skipped,
            skippedPrimaryFrameKeys: &skippedPrimaryFrameKeys,
            incompatiblePaths: &incompatiblePaths,
            unreadablePrefixes: &unreadablePrimaryPrefixes,
            warnings: &preflightWarnings
        ) {
            return fail(.permissionDenied(readErr), srcProfile: sourceProfile, profile: profile)
        }
        if !incompatiblePaths.isEmpty {
            return fail(.incompatiblePaths(incompatiblePaths.sorted()), srcProfile: sourceProfile, profile: profile)
        }

        // 8. Scan destination tree (if it exists).
        var dstEntries: [String: FileEntry] = [:]
        var staleTemps: [URL] = []
        if dstExists {
            if let readErr = scanDestination(
                root: backupRoot, store: store, primaryTopLevelNames: primaryTopLevelNames,
                canonicalKey: canonicalKey, entries: &dstEntries, tempFiles: &staleTemps,
                warnings: &preflightWarnings
            ) {
                return fail(.permissionDenied(readErr), srcProfile: sourceProfile, profile: profile)
            }
        }

        // 9. Match same-path entries, collect unmatched primaries & strictly orphaned destinations.
        var copies: [BackupSyncPlan.CopyItem] = []
        var moves: [BackupSyncPlan.MoveItem] = []
        var archives: [BackupSyncPlan.ArchiveItem] = []
        var unmatchedPrimaries: [FileEntry] = []
        var orphanedDestinations: [FileEntry] = []

        let partials = store?.backupPartials(destinationID: destination.id) ?? [:]
        let manifest = store?.backupManifest(destinationID: destination.id) ?? [:]
        let frameChecks = store?.backupHashes(destinationID: destination.id) ?? [:]
        let fileChecks = store?.backupFileChecks(destinationID: destination.id) ?? [:]
        /// Returns the current mismatch record when a checksum comparison found this backup copy differs
        /// from the session copy and neither file has changed since (altered without size/date changing).
        func knownMismatchRecord(_ src: FileEntry, _ dst: FileEntry) -> BackupHashRecord? {
            let record = src.isCR3 ? src.frameKey.flatMap { frameChecks[$0] } : fileChecks[src.relativePath]
            guard let record, !record.matched,
                  let ps = FileStamp.of(src.url), let bs = FileStamp.of(dst.url),
                  record.isCurrent(primary: ps, backup: bs) else { return nil }
            return record
        }
        var activePartialPaths = Set<String>()

        // Primary files skipped this pass (settling, damaged/stub CR3, offline placeholder, symlink) still
        // exist on the primary. Their backup copies must stay put: archiving them would strip the backup
        // of exactly the files most at risk (a CR3 damaged on the primary, an evicted cloud file).
        // Their resumable partials are kept too, so a settling file doesn't lose transfer progress.
        let skippedKeys = Set(skipped.map { canonicalKey($0.relativePath) })
        for s in skipped {
            activePartialPaths.insert(partialURL(for: backupRoot.appendingPathComponent(s.relativePath)).standardizedFileURL.path)
        }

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
                    needsUpdate = (dst.size == 0 && src.size > 0) || abs(effectiveMtime - dst.mtime) > effectiveTolerance
                } else {
                    needsUpdate = src.size != dst.size || abs(src.mtime - dst.mtime) > effectiveTolerance
                }
                var isRepair = false
                if !needsUpdate && !src.isSQLiteSessionDB, let mismatch = knownMismatchRecord(src, dst) {
                    // Self-healing guard: only overwrite the backup copy automatically when a prior
                    // known-good checksum (from sync manifest or a prior verified match) proves the
                    // primary still matches it and the backup diverged. Otherwise hold the copy and warn
                    // so a corrupted primary or unverified third-party copy is never silently overwritten.
                    if let knownHash = manifest[src.relativePath]?.xxh64 ?? mismatch.xxh64 {
                        if let primaryHash = try? XXHash64.hashFile(src.url, noCache: true).hex16,
                           let backupHash = try? XXHash64.hashFile(dst.url, noCache: true).hex16 {
                            if primaryHash == knownHash && backupHash != knownHash {
                                isRepair = true
                            } else if backupHash == knownHash && primaryHash != knownHash {
                                preflightWarnings.append("\(src.relativePath): primary copy no longer matches its last verified checksum while the backup copy still matches; backup copy was left untouched.")
                            } else {
                                preflightWarnings.append("\(src.relativePath): primary and backup copies differ and neither matches the last verified checksum; backup copy was left untouched.")
                            }
                        } else {
                            preflightWarnings.append("\(src.relativePath): could not re-read copies to determine which side diverged; backup copy was left untouched.")
                        }
                    } else {
                        preflightWarnings.append("\(src.relativePath): primary and backup copies differ with no prior verified checksum; backup copy was left untouched.")
                    }
                }
                if needsUpdate || isRepair {
                    let dstURL = backupRoot.appendingPathComponent(src.relativePath)
                    let remaining = remainingBytes(
                        for: src, destinationURL: dstURL, destinationID: destination.id,
                        partials: partials, store: store, activePartialPaths: &activePartialPaths
                    )
                    copies.append(BackupSyncPlan.CopyItem(
                        relativePath: src.relativePath,
                        sourceURL: src.url,
                        destinationURL: dstURL,
                        sourceSize: src.size,
                        sourceMtime: src.mtime,
                        sourceInode: src.inode,
                        isOverwrite: true,
                        isRepair: isRepair,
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
            if skippedKeys.contains(key) { continue }
            if unreadablePrimaryPrefixes.contains(where: { key == $0 || key.hasPrefix($0 + "/") }) { continue }
            let comps = dst.relativePath.split(separator: "/").map(String.init)
            if BackupExclusions.isThirdPartyBackupArtifact(relativeComponents: comps, primaryTopLevelNames: primaryTopLevelNames) {
                continue
            }
            orphanedDestinations.append(dst)
        }

        // 10. Rename / move matching strictly from orphaned destinations (never steals live duplicates).
        var matchedPrimaryKeys = Set<String>()
        var matchedOrphanKeys = Set<String>()

        // Pass A: CR3 matching by FrameKey (camera serial + shutter time + exact size), and
        // backup-only capture detection for any orphaned destination CR3s.
        // Inspect orphaned destination CR3s in parallel (cached in `file_cache`) whenever any
        // orphaned CR3s exist on the destination — still zero destination CR3 reads on normal
        // incremental syncs where nothing is orphaned.
        let orphanCR3Candidates = orphanedDestinations.filter(\.isCR3)
        let hasUnmatchedPrimaryCR3 = unmatchedPrimaries.contains(where: { $0.isCR3 && $0.frameKey != nil })
        var orphanCR3ByFrameKey: [String: [FileEntry]] = [:]
        var orphanCR3FrameKeyByCanonical: [String: String] = [:]
        if !orphanCR3Candidates.isEmpty {
            let resolvedOrphans = inspectDestinationCR3s(orphanCR3Candidates, store: store)
            for o in resolvedOrphans {
                if let fk = o.frameKey {
                    orphanCR3FrameKeyByCanonical[o.canonicalKey] = fk
                    if hasUnmatchedPrimaryCR3 {
                        orphanCR3ByFrameKey[fk, default: []].append(o)
                    }
                }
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
            // Require persistent source inodes and matching mtime so a renamed + mid-file-edited file
            // isn't blindly moved without checking its contents.
            if sourceProfile.supportsPersistentInodes {
                var orphanByInode: [UInt64: [FileEntry]] = [:]
                for o in remainingOrphans {
                    if let inode = manifest[o.relativePath]?.primaryInode {
                        orphanByInode[inode, default: []].append(o)
                    }
                }
                for src in remainingPrimaries {
                    guard let inode = src.inode, let candidates = orphanByInode[inode] else { continue }
                    if let orphan = candidates.first(where: {
                        !matchedOrphanKeys.contains($0.canonicalKey)
                            && $0.size == src.size
                            && abs($0.mtime - src.mtime) <= effectiveTolerance
                    }),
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
            let remaining = remainingBytes(
                for: src, destinationURL: dstURL, destinationID: destination.id,
                partials: partials, store: store, activePartialPaths: &activePartialPaths
            )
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

        let primaryFrameKeys = Set(primaryEntries.values.compactMap(\.frameKey)).union(skippedPrimaryFrameKeys)
        for orphan in orphanedDestinations where !matchedOrphanKeys.contains(orphan.canonicalKey) {
            let archivePath = orphan.archivePath ?? orphan.relativePath
            let frameKey = orphan.isCR3 ? orphanCR3FrameKeyByCanonical[orphan.canonicalKey] : nil
            let relFolder = (archivePath as NSString).deletingLastPathComponent
            let isBackupOnly = orphan.isCR3
                && frameKey != nil
                && !primaryFrameKeys.contains(frameKey!)
                && ProjectScanner.bucket(forRelativeFolder: relFolder) != .trash
            archives.append(BackupSyncPlan.ArchiveItem(
                relativePath: orphan.relativePath,
                destinationURL: orphan.url,
                size: orphan.size,
                archiveRelativePath: archivePath,
                isCR3: orphan.isCR3,
                frameKey: frameKey,
                isBackupOnlyCapture: isBackupOnly
            ))
        }

        copies.sort { $0.relativePath < $1.relativePath }
        moves.sort { $0.toRelativePath < $1.toRelativePath }
        archives.sort { $0.relativePath < $1.relativePath }
        skipped.sort { $0.relativePath < $1.relativePath }

        // Keep only stale temp files that do NOT belong to an active resumable copy.
        let staleToClean = staleTemps.filter { !activePartialPaths.contains($0.standardizedFileURL.path) }

        // 12. Block-rounded space calculation with safety headroom & pre-flight free-space check.
        let totalCopyBytes = copies.reduce(UInt64(0)) { $0 &+ $1.bytesRemaining }
        var netNeeded: UInt64 = 0
        for c in copies {
            let roundedRem = profile.roundedBlockSize(c.bytesRemaining)
            if c.isOverwrite && !policy.archiveReplacedFiles && !c.isSQLiteSessionDB {
                let existingSize = dstEntries[canonicalKey(c.relativePath)]?.size ?? 0
                let delta = c.sourceSize > existingSize ? profile.roundedBlockSize(c.sourceSize - existingSize) : 0
                // Safe temp swap briefly needs the full new file size alongside the old copy.
                netNeeded &+= max(roundedRem, delta)
            } else {
                netNeeded &+= roundedRem
            }
        }
        let available = BackupVolumeCheck.availableCapacity(at: dstExists ? backupRoot : volumeURL)
        var issue: BackupPreflightIssue? = nil
        if let avail = available, netNeeded > 0 {
            let headroom = max(policy.spaceHeadroomBytes, UInt64(Double(netNeeded) * policy.spaceHeadroomRatio))
            let requiredWithHeadroom = netNeeded &+ headroom
            if requiredWithHeadroom > avail {
                issue = .insufficientSpace(needed: requiredWithHeadroom, available: avail)
            }
        }
        if !profile.supportsExtendedAttributes {
            preflightWarnings.append("\(profile.filesystemType.uppercased()) does not support macOS extended attributes; Finder tags will be skipped.")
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
            sourceProfile: sourceProfile,
            volumeProfile: profile,
            preflightIssue: issue,
            preflightWarnings: preflightWarnings,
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
        sourceProfile: BackupVolumeProfile,
        profile: BackupVolumeProfile,
        now: Date,
        canonicalKey: (String) -> String,
        entries: inout [String: FileEntry],
        skipped: inout [BackupSyncPlan.SkippedItem],
        skippedPrimaryFrameKeys: inout Set<String>,
        incompatiblePaths: inout [String],
        unreadablePrefixes: inout [String],
        warnings: inout [String]
    ) -> String? {
        let rootParts = root.pathComponents
        let fm = FileManager.default
        do {
            _ = try fm.contentsOfDirectory(atPath: root.path)
        } catch {
            return "Could not open session folder for reading: \(error.localizedDescription)"
        }
        var fatalReadError: String?
        var localUnreadableRelPaths: [String] = []
        var localWarnings: [String] = []
        guard let e = fm.enumerator(
            at: root,
            includingPropertiesForKeys: scanKeys,
            options: [.skipsPackageDescendants],
            errorHandler: { url, error in
                let std = url.standardizedFileURL
                if std == root.standardizedFileURL || BackupVolumeCheck.mountedVolume(for: root) == nil {
                    fatalReadError = "Could not read \(url.lastPathComponent): \(error.localizedDescription)"
                    return false
                }
                let parts = std.pathComponents
                if parts.starts(with: rootParts), parts.count > rootParts.count {
                    let relPath = Array(parts.dropFirst(rootParts.count)).joined(separator: "/")
                    localUnreadableRelPaths.append(relPath)
                    localWarnings.append("Skipped unreadable folder '\(relPath)' on session drive (backup copies under it were left untouched): \(error.localizedDescription)")
                } else {
                    fatalReadError = "Could not read \(url.lastPathComponent): \(error.localizedDescription)"
                    return false
                }
                return true
            }
        ) else { return "Could not open session folder for reading." }

        var pendingCR3: [PendingCR3] = []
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

            let size = UInt64(max(0, rv?.fileSize ?? 0))
            let mtime = rv?.contentModificationDate?.timeIntervalSince1970 ?? 0
            let isCR3 = url.pathExtension.lowercased() == "cr3"
            let isDB = url.pathExtension.lowercased() == "cosessiondb"

            // Skip offline/dataless cloud placeholders without forcing a download.
            if ProjectScanner.isDataless(url) {
                if isCR3, let cached = store?.cachedInspection(path: url.path, size: size, mtime: mtime),
                   cached.header != .crxpStub, cached.health == .intact, let fk = cached.key?.description {
                    skippedPrimaryFrameKeys.insert(fk)
                }
                skipped.append(.init(relativePath: relPath, reason: .offlinePlaceholder))
                continue
            }

            // Skip files currently being written (within settleWindow), except `.cosessiondb` which uses SQLite backup.
            // Only a window around "now" counts: a file stamped far in the future (wrong camera/NAS clock)
            // is not being written, and treating it as settling would keep it out of the backup forever.
            let age = now.timeIntervalSince1970 - mtime
            if !isDB, policy.settleWindow > 0, age < policy.settleWindow, age > -policy.settleWindow {
                if isCR3 {
                    // Only mask backup-only status when the settling primary copy is already an intact CR3;
                    // a settling `crxp` stub must never hide an intact backup-only original.
                    if let cached = store?.cachedInspection(path: url.path, size: size, mtime: mtime),
                       cached.header != .crxpStub, cached.health == .intact, let fk = cached.key?.description {
                        skippedPrimaryFrameKeys.insert(fk)
                    } else if let ins = try? CR3Inspector.inspect(url: url),
                              ins.health == .intact, let fk = ins.key?.description {
                        skippedPrimaryFrameKeys.insert(fk)
                    }
                }
                skipped.append(.init(relativePath: relPath, reason: .settling))
                continue
            }

            let inode = fileInode(url)
            if let reason = profile.validateEntry(relativePath: relPath, size: size) {
                incompatiblePaths.append(reason)
                continue
            }

            if isCR3 {
                if let cached = store?.cachedInspection(path: url.path, size: size, mtime: mtime), cached.header != .crxpStub {
                    switch cached.health {
                    case .intact:
                        let ck = canonicalKey(relPath)
                        if let existing = entries[ck], existing.relativePath != relPath {
                            incompatiblePaths.append("Case or Unicode path collision on destination: '\(existing.relativePath)' vs '\(relPath)'")
                            continue
                        }
                        entries[ck] = FileEntry(
                            relativePath: relPath, canonicalKey: ck, url: url,
                            size: size, mtime: mtime, inode: inode,
                            isCR3: true, isSQLiteSessionDB: false, frameKey: cached.key?.description
                        )
                    case .proxyStub:
                        // Do NOT add stub/corrupt keys to `skippedPrimaryFrameKeys`: if the stub was renamed
                        // while the only intact copy sits at the old path on backup, it MUST stay protected as backup-only.
                        skipped.append(.init(relativePath: relPath, reason: .proxyStub))
                    case .corrupt, .truncated, .notCR3:
                        skipped.append(.init(relativePath: relPath, reason: .damagedCR3))
                    }
                } else {
                    pendingCR3.append(PendingCR3(relativePath: relPath, url: url, size: size, mtime: mtime, inode: inode))
                }
                continue
            }

            let ck = canonicalKey(relPath)
            if let existing = entries[ck], existing.relativePath != relPath {
                incompatiblePaths.append("Case or Unicode path collision on destination: '\(existing.relativePath)' vs '\(relPath)'")
                continue
            }
            entries[ck] = FileEntry(
                relativePath: relPath, canonicalKey: ck, url: url,
                size: size, mtime: mtime, inode: inode,
                isCR3: false, isSQLiteSessionDB: isDB, frameKey: nil
            )
        }

        if !pendingCR3.isEmpty {
            let sortedPending = pendingCR3.sorted { $0.relativePath < $1.relativePath }
            final class InspectBox: @unchecked Sendable {
                let lock = NSLock()
                var nextIndex = 0
                var results: [Int: Inspection?] = [:]
            }
            let box = InspectBox()
            let maxWorkers = sourceProfile.isRotational ? 1 : (sourceProfile.isLocal ? min(4, max(1, ProcessInfo.processInfo.activeProcessorCount)) : 2)
            let workers = min(maxWorkers, sortedPending.count)
            DispatchQueue.concurrentPerform(iterations: workers) { _ in
                while true {
                    box.lock.lock()
                    let idx = box.nextIndex
                    if idx >= sortedPending.count {
                        box.lock.unlock()
                        return
                    }
                    box.nextIndex += 1
                    box.lock.unlock()

                    let item = sortedPending[idx]
                    let ins = try? CR3Inspector.inspect(url: item.url)
                    box.lock.lock()
                    box.results[idx] = ins
                    box.lock.unlock()
                }
            }

            var toCache: [(path: String, size: UInt64, mtime: Double, inspection: Inspection)] = []
            toCache.reserveCapacity(sortedPending.count)
            for (idx, item) in sortedPending.enumerated() {
                guard let ins = box.results[idx] ?? nil else {
                    skipped.append(.init(relativePath: item.relativePath, reason: .damagedCR3))
                    continue
                }
                if ins.header != .crxpStub {
                    toCache.append((item.url.path, item.size, item.mtime, ins))
                }
                switch ins.health {
                case .intact:
                    let ck = canonicalKey(item.relativePath)
                    if let existing = entries[ck], existing.relativePath != item.relativePath {
                        incompatiblePaths.append("Case or Unicode path collision on destination: '\(existing.relativePath)' vs '\(item.relativePath)'")
                        continue
                    }
                    entries[ck] = FileEntry(
                        relativePath: item.relativePath, canonicalKey: ck, url: item.url,
                        size: item.size, mtime: item.mtime, inode: item.inode,
                        isCR3: true, isSQLiteSessionDB: false, frameKey: ins.key?.description
                    )
                case .proxyStub:
                    skipped.append(.init(relativePath: item.relativePath, reason: .proxyStub))
                case .corrupt, .truncated, .notCR3:
                    skipped.append(.init(relativePath: item.relativePath, reason: .damagedCR3))
                }
            }
            if !toCache.isEmpty {
                store?.storeInspections(toCache)
            }
        }
        unreadablePrefixes.append(contentsOf: localUnreadableRelPaths.map(canonicalKey))
        warnings.append(contentsOf: localWarnings)
        return fatalReadError
    }

    private struct PendingCR3: Sendable {
        let relativePath: String
        let url: URL
        let size: UInt64
        let mtime: Double
        let inode: UInt64?
    }

    /// Inspects orphaned destination CR3s in parallel (reusing & populating `file_cache`) strictly for rename matching.
    private static func inspectDestinationCR3s(_ orphans: [FileEntry], store: IndexStore?) -> [FileEntry] {
        var resolved = orphans
        var uncachedIndices: [Int] = []
        for i in resolved.indices {
            let o = resolved[i]
            if let cached = store?.cachedInspection(path: o.url.path, size: o.size, mtime: o.mtime), cached.header != .crxpStub {
                if cached.health == .intact {
                    resolved[i].frameKey = cached.key?.description
                }
            } else {
                uncachedIndices.append(i)
            }
        }
        guard !uncachedIndices.isEmpty else { return resolved }

        final class OrphanInspectBox: @unchecked Sendable {
            let lock = NSLock()
            var nextPos = 0
            var inspections: [(index: Int, inspection: Inspection)] = []
        }
        let box = OrphanInspectBox()
        let snapshot = resolved
        let indices = uncachedIndices
        let workers = min(8, max(1, ProcessInfo.processInfo.activeProcessorCount), indices.count)
        DispatchQueue.concurrentPerform(iterations: workers) { _ in
            while true {
                box.lock.lock()
                let pos = box.nextPos
                if pos >= indices.count {
                    box.lock.unlock()
                    return
                }
                box.nextPos += 1
                box.lock.unlock()

                let idx = indices[pos]
                let o = snapshot[idx]
                do {
                    let ins = try CR3Inspector.inspect(url: o.url)
                    box.lock.lock()
                    box.inspections.append((idx, ins))
                    box.lock.unlock()
                } catch {
                    // Unreadable/damaged destination orphans are ineligible for rename matching and will be archived/replaced.
                    Logger(subsystem: "com.bencolson.Parity", category: "BackupPlanner")
                        .debug("Skipping destination CR3 rename inspection for \(o.relativePath): \(error.localizedDescription)")
                }
            }
        }

        var toCache: [(path: String, size: UInt64, mtime: Double, inspection: Inspection)] = []
        for (idx, ins) in box.inspections {
            let o = resolved[idx]
            if ins.header != .crxpStub {
                toCache.append((o.url.path, o.size, o.mtime, ins))
            }
            if ins.health == .intact {
                resolved[idx].frameKey = ins.key?.description
            }
        }
        if !toCache.isEmpty {
            store?.storeInspections(toCache)
        }
        return resolved
    }

    private static func scanDestination(
        root: URL,
        store: IndexStore?,
        primaryTopLevelNames: Set<String>,
        canonicalKey: (String) -> String,
        entries: inout [String: FileEntry],
        tempFiles: inout [URL],
        warnings: inout [String]
    ) -> String? {
        let rootParts = root.pathComponents
        let fm = FileManager.default
        var fatalReadError: String?
        var localWarnings: [String] = []
        guard let e = fm.enumerator(
            at: root,
            includingPropertiesForKeys: scanKeys,
            options: [.skipsPackageDescendants],
            errorHandler: { url, error in
                let std = url.standardizedFileURL
                if std == root.standardizedFileURL || BackupVolumeCheck.mountedVolume(for: root) == nil {
                    fatalReadError = "Could not read \(url.lastPathComponent): \(error.localizedDescription)"
                    return false
                }
                let parts = std.pathComponents
                if parts.starts(with: rootParts), parts.count > rootParts.count {
                    let relPath = Array(parts.dropFirst(rootParts.count)).joined(separator: "/")
                    localWarnings.append("Skipped unreadable folder '\(relPath)' on backup drive: \(error.localizedDescription)")
                    return true
                }
                fatalReadError = "Could not read \(url.lastPathComponent): \(error.localizedDescription)"
                return false
            }
        ) else { return "Could not open backup folder for reading." }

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
                    || BackupExclusions.isThirdPartyBackupArtifact(relativeComponents: relParts, primaryTopLevelNames: primaryTopLevelNames) {
                    e.skipDescendants()
                }
                continue
            }
            guard rv?.isRegularFile == true else { continue }
            if BackupExclusions.isParityTempFile(name: name) {
                tempFiles.append(url)
                continue
            }

            // A move interrupted mid-stage: keep it as an orphan under its real (hidden) path so rename
            // matching can put it back where it belongs, or archive it under its original name.
            var archivePath: String?
            var logicalName = name
            if BackupExclusions.isParityStagedMove(name: name) {
                guard let original = BackupExclusions.stagedMoveOriginalName(name) else { continue }
                logicalName = original
                archivePath = (Array(relParts.dropLast()) + [original]).joined(separator: "/")
            } else if BackupExclusions.shouldSkipFile(name: name) {
                continue
            }

            let size = UInt64(max(0, rv?.fileSize ?? 0))
            let mtime = rv?.contentModificationDate?.timeIntervalSince1970 ?? 0
            let ext = (logicalName as NSString).pathExtension.lowercased()
            let isCR3 = ext == "cr3"
            let isDB = archivePath == nil && ext == "cosessiondb"

            let ck = canonicalKey(relPath)
            entries[ck] = FileEntry(
                relativePath: relPath, canonicalKey: ck, url: url,
                size: size, mtime: mtime, inode: fileInode(url),
                isCR3: isCR3, isSQLiteSessionDB: isDB, frameKey: nil,
                archivePath: archivePath
            )
        }
        warnings.append(contentsOf: localWarnings)
        return fatalReadError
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
        destinationID: String,
        partials: [String: BackupPartialRecord],
        store: IndexStore?,
        activePartialPaths: inout Set<String>
    ) -> UInt64 {
        let partURL = partialURL(for: destinationURL).standardizedFileURL
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: partURL.path),
              let onDiskSize = attrs[.size] as? UInt64,
              onDiskSize > 0 else {
            return entry.size
        }

        // Case 1: Clean pause checkpoint with matching size/mtime.
        if let rec = partials[entry.relativePath],
           rec.sourceSize == entry.size,
           abs(rec.sourceMtime - entry.mtime) <= 1.0,
           rec.bytesWritten > 0, rec.bytesWritten < entry.size,
           onDiskSize >= rec.bytesWritten {
            activePartialPaths.insert(partURL.path)
            return entry.size - rec.bytesWritten
        }

        // Case 2: Unclean crash with persisted stride digests on disk. Strides describe the bytes of the
        // source as it was when they were written, so they only count while the source is unchanged.
        if let rec = partials[entry.relativePath],
           rec.sourceSize == entry.size,
           abs(rec.sourceMtime - entry.mtime) <= 1.0,
           let strides = store?.backupStrides(destinationID: destinationID, relativePath: entry.relativePath),
           !strides.isEmpty {
            let maxValidEnd = strides
                .filter {
                    $0.strideOffset <= onDiskSize
                        && $0.strideLength <= onDiskSize - $0.strideOffset
                        && $0.strideOffset <= entry.size
                        && $0.strideLength <= entry.size - $0.strideOffset
                }
                .map { $0.strideOffset + $0.strideLength }
                .max() ?? 0
            if maxValidEnd > 0 {
                activePartialPaths.insert(partURL.path)
                return entry.size - maxValidEnd
            }
        }
        return entry.size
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
    /// Executes a planned one-way sync using the adaptive three-path data plane:
    /// - Path A: Same-volume APFS copy-on-write clone (when `policy.allowSameVolumeClone` is enabled).
    /// - Path B: Bounded cached small-file worker pool (`< 2 MiB`) with batched `F_BARRIERFSYNC`.
    /// - Path C: Page-aligned `AlignedSlabPool` streaming with `F_PREALLOCATE`, `F_RDADVISE`, two-mode
    ///   resumable checkpoints, and pipelined 1.5× uncached read-back verification on distinct SSDs.
    public static func execute(
        plan inputPlan: BackupSyncPlan,
        store: IndexStore?,
        audit: AuditLog?,
        allowBulkRemoval: Bool = false,
        allowBackupOnlyArchive: Bool = false,
        allowSubstantialChanges: Bool = false,
        approval: BackupSyncApproval? = nil,
        gate: ExecutionGate? = nil,
        shouldStop: (@Sendable () -> Bool)? = nil,
        throttleProgress: Bool = false,
        progress: (@Sendable (BackupSyncProgress) -> Void)? = nil
    ) -> BackupSyncResult {
        let recorder = writeSpeedRecorder(for: inputPlan, store: store)
        var result = run(
            plan: inputPlan, store: store, audit: audit, allowBulkRemoval: allowBulkRemoval,
            allowBackupOnlyArchive: allowBackupOnlyArchive, allowSubstantialChanges: allowSubstantialChanges,
            approval: approval, gate: gate, shouldStop: shouldStop, writeSpeed: recorder,
            throttleProgress: throttleProgress, progress: progress)
        result.writeSpeed = finish(recorder, store: store)
        return result
    }

    /// nil for network shares: their writes land in memory first, so timing them says nothing about the drive.
    private static func writeSpeedRecorder(for plan: BackupSyncPlan, store: IndexStore?) -> WriteSpeedRecorder? {
        guard plan.hasWork, plan.tuning.largeFileUncached else { return nil }
        // Plain free space: `availableCapacity` adds what macOS could reclaim, which the drive still sees as used.
        let volume = BackupVolumeCheck.mountedVolume(for: plan.backupRoot)
        let values = try? volume?.resourceValues(forKeys: [.volumeAvailableCapacityKey, .volumeUUIDStringKey])
        // The volume's own ID, so one drive is recognised across sessions, renames and ports.
        let driveID = values?.volumeUUIDString ?? plan.destination.volumeUUID
        return WriteSpeedRecorder(freeBytes: values?.volumeAvailableCapacity.map { UInt64(max(0, $0)) },
                                  driveID: driveID, usual: driveID.flatMap { store?.usualWriteSpeed(driveID: $0) })
    }

    /// Ends the recording, remembering the drive's speed once enough was written to trust it.
    private static func finish(_ recorder: WriteSpeedRecorder?, store: IndexStore?) -> WriteSpeed? {
        guard let recorder, let speed = recorder.finish() else { return nil }
        if let id = recorder.driveID, speed.samples.count >= WriteSpeed.slowSamples {
            store?.recordWriteSpeed(driveID: id, speed.normal)
        }
        return speed
    }

    /// Logs a file that couldn't be backed up and describes it as "relative/path: reason" (see `BackupIssue`).
    private static func failure(_ item: BackupSyncPlan.CopyItem, _ error: Error, plan: BackupSyncPlan, audit: AuditLog?) -> String {
        var reason = error.localizedDescription
        if case .sourceIO(_, ENOENT)? = error as? ParityError, FileManager.default.fileExists(atPath: plan.primaryRoot.path) {
            reason = "Moved, renamed or deleted in the session while the backup was running. The next backup will pick up the change."
        }
        audit?.append(.init(action: "backup-error", source: item.sourceURL.path, destination: item.destinationURL.path, note: reason))
        return "\(item.relativePath): \(reason)"
    }

    private static func run(
        plan inputPlan: BackupSyncPlan,
        store: IndexStore?,
        audit: AuditLog?,
        allowBulkRemoval: Bool,
        allowBackupOnlyArchive: Bool,
        allowSubstantialChanges: Bool,
        approval: BackupSyncApproval?,
        gate: ExecutionGate?,
        shouldStop: (@Sendable () -> Bool)?,
        writeSpeed: WriteSpeedRecorder?,
        throttleProgress: Bool,
        progress: (@Sendable (BackupSyncProgress) -> Void)?
    ) -> BackupSyncResult {
        let audit = logAudit(audit, for: inputPlan)
        var result = BackupSyncResult(destination: inputPlan.destination)

        func stopped() -> Bool {
            if let gate {
                if !gate.waitIfPaused() { return true }
            }
            return shouldStop?() == true
        }

        if let issue = inputPlan.preflightIssue {
            result.preflightIssue = issue
            result.finishedAt = Date()
            return result
        }
        if let approval {
            if !approval.approves(inputPlan) {
                result.confirmationBlocked = true
                result.backupOnlyBlocked = inputPlan.requiresBackupOnlyConfirmation && !approval.approvesBackupOnly(inputPlan)
                result.bulkRemovalBlocked = inputPlan.requiresBulkRemovalConfirmation && !approval.approvesArchives(inputPlan)
                result.finishedAt = Date()
                return result
            }
        } else {
            if inputPlan.requiresBackupOnlyConfirmation && !allowBackupOnlyArchive {
                result.backupOnlyBlocked = true
                result.confirmationBlocked = true
                result.finishedAt = Date()
                return result
            }
            if inputPlan.requiresBulkRemovalConfirmation && !allowBulkRemoval {
                result.bulkRemovalBlocked = true
                result.confirmationBlocked = true
                result.finishedAt = Date()
                return result
            }
            if inputPlan.requiresSubstantialChangeConfirmation && !allowSubstantialChanges {
                result.confirmationBlocked = true
                result.finishedAt = Date()
                return result
            }
        }

        // Backup copies rewritten with identical bytes but new dates (a Finder copy, a sync tool that
        // doesn't keep dates) only need their dates corrected, not a full copy plus an archived duplicate.
        // Runs only once the plan is cleared to run (after the holds above).
        var prepared = inputPlan
        if !inputPlan.identicalOverwritesResolved {
            let resolved = resolveIdenticalOverwrites(
                inputPlan, store: store, audit: audit,
                shouldStop: { (gate.map { !$0.waitIfPaused() } ?? false) || shouldStop?() == true }, progress: progress)
            prepared = resolved.plan
            result.datesCorrectedCount = resolved.corrected
        }
        let plan = prepared

        let fm = FileManager.default
        let backupRoot = plan.backupRoot
        let tuning = plan.tuning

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
        for stale in plan.staleTempFiles where (try? fm.removeItem(at: stale)) != nil {
            audit?.append(.init(action: "backup-temp-cleanup", destination: stale.path, note: "left by an earlier interrupted run"))
        }

        let totalFiles = plan.moves.count + plan.copies.count + plan.archives.count
        let totalBytes = plan.totalBytesToCopy
        let estimator: ThroughputEstimator? = progress.map { cb in
            ThroughputEstimator(
                destinationID: plan.destination.id,
                volumeName: plan.destination.volumeName,
                filesTotal: totalFiles,
                bytesTotal: totalBytes,
                slowDrive: { writeSpeed?.slowDrive },
                onSnapshot: cb
            )
        }
        if throttleProgress { estimator?.start() }
        defer { estimator?.stop(emitFinal: true) }

        let emit: @Sendable (String, String?) -> Void = { phase, file in
            estimator?.setPhase(phase, file: file)
            if !throttleProgress { estimator?.tick() }
        }

        let addProgressBytes: @Sendable (UInt64, String, String?) -> Void = { delta, phase, file in
            estimator?.setPhase(phase, file: file)
            estimator?.addBytes(delta)
            if !throttleProgress { estimator?.tick() }
        }

        let addProgressFiles: @Sendable (Int) -> Void = { count in
            estimator?.addFiles(count)
            if !throttleProgress { estimator?.tick() }
        }

        let checkDisconnected: @Sendable (Error) -> Bool = { error in
            if BackupIOErrors.isVolumeDisconnect(error) { return true }
            return BackupVolumeCheck.mountedVolume(for: backupRoot) == nil || !FileManager.default.fileExists(atPath: backupRoot.path)
        }

        // Thread-safe tracking of touched parent dirs and archive root (shared by small-file pool & pipelined verifier).
        final class SyncSharedState: @unchecked Sendable {
            let lock = NSLock()
            var touchedParentDirs = Set<URL>()
            var touchedRelativeDirs = Set<String>()
            var archiveFolderUsed: URL?
        }
        let shared = SyncSharedState()

        let noteTouchedParent: @Sendable (String, URL) -> Void = { relativePath, destinationURL in
            shared.lock.lock()
            shared.touchedParentDirs.insert(destinationURL.deletingLastPathComponent().standardizedFileURL)
            var rel = (relativePath as NSString).deletingLastPathComponent
            while !rel.isEmpty && rel != "." && rel != "/" {
                shared.touchedRelativeDirs.insert(rel)
                let parent = (rel as NSString).deletingLastPathComponent
                if parent == rel { break }
                rel = parent
            }
            shared.lock.unlock()
        }

        // Lazy timestamped archive folder: created only if an archive move actually occurs.
        let runStamp = archiveTimestamp(Date())
        let runArchiveRoot = backupRoot
            .appendingPathComponent(BackupExclusions.archiveFolderName, isDirectory: true)
            .appendingPathComponent(runStamp, isDirectory: true)
        let archiveLock = NSLock()

        let archiveFile: @Sendable (URL, String) throws -> URL = { fileURL, relativePath in
            archiveLock.lock()
            defer { archiveLock.unlock() }
            let target = uniqueArchiveURL(base: runArchiveRoot.appendingPathComponent(relativePath))
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: fileURL, to: target)
            shared.lock.lock(); shared.archiveFolderUsed = runArchiveRoot; shared.lock.unlock()
            audit?.append(.init(action: "backup-archive", source: fileURL.path, destination: target.path))
            return target
        }

        // MARK: Phase 1 — Cycle-safe moves & renames

        if !plan.moves.isEmpty {
            emit("Moving renamed files", nil)
            // Stage any move whose source is targeted by another move (breaks both cycles and upward/downward
            // rename chains regardless of execution order) or is a case-only rename.
            let destCaseSensitive = plan.destinationCaseSensitive
            func key(_ p: String) -> String {
                let nfc = p.precomposedStringWithCanonicalMapping
                return destCaseSensitive ? nfc : nfc.lowercased()
            }
            let toKeys = Set(plan.moves.map { key($0.toRelativePath) })
            let existingManifest = store?.backupManifest(destinationID: plan.destination.id) ?? [:]

            // On case-insensitive destinations, renaming a parent folder in case only (`Output/day1` -> `Output/Day1`)
            // cannot be done by `createDirectory(Output/Day1)` + file moves, because the existing `Output/day1`
            // directory keeps its old spelling and the next sync would emit the same case-only move forever.
            // Rename any case-changed parent directories top-down through a temporary staging name first.
            var failedDirRenameKeys = Set<String>()
            if !destCaseSensitive {
                struct DirCaseRename {
                    let depth: Int
                    let canonicalFull: String
                    let parentComponents: [String]
                    let fromComponent: String
                    let toComponent: String
                }
                var dirRenamesByKey: [String: DirCaseRename] = [:]
                for m in plan.moves {
                    let fromDirs = Array(m.fromRelativePath.split(separator: "/").map(String.init).dropLast())
                    let toDirs = Array(m.toRelativePath.split(separator: "/").map(String.init).dropLast())
                    let common = min(fromDirs.count, toDirs.count)
                    for d in 0..<common {
                        let fc = fromDirs[d].precomposedStringWithCanonicalMapping
                        let tc = toDirs[d].precomposedStringWithCanonicalMapping
                        guard fc.lowercased() == tc.lowercased() else { break }
                        if fc != tc {
                            let canonicalFull = toDirs[0...d].map { $0.precomposedStringWithCanonicalMapping.lowercased() }.joined(separator: "/")
                            if dirRenamesByKey[canonicalFull] == nil {
                                dirRenamesByKey[canonicalFull] = DirCaseRename(
                                    depth: d,
                                    canonicalFull: canonicalFull,
                                    parentComponents: Array(toDirs[0..<d]),
                                    fromComponent: fromDirs[d],
                                    toComponent: toDirs[d]
                                )
                            }
                        }
                    }
                }
                for dr in dirRenamesByKey.values.sorted(by: { ($0.depth, $0.canonicalFull) < ($1.depth, $1.canonicalFull) }) {
                    if stopped() {
                        result.interrupted = true; result.finishedAt = Date(); return result
                    }
                    var parentURL = backupRoot
                    for c in dr.parentComponents { parentURL = parentURL.appendingPathComponent(c, isDirectory: true) }
                    let oldDirURL = parentURL.appendingPathComponent(dr.fromComponent, isDirectory: true)
                    let newDirURL = parentURL.appendingPathComponent(dr.toComponent, isDirectory: true)
                    let stageDirURL = parentURL.appendingPathComponent(".\(dr.fromComponent).\(UUID().uuidString.prefix(8))\(BackupExclusions.stagedMoveSuffix)", isDirectory: true)
                    guard fm.fileExists(atPath: oldDirURL.path) else { continue }
                    do {
                        try ensureInsideRoot(newDirURL, root: backupRoot)
                        try fm.moveItem(at: oldDirURL, to: stageDirURL)
                        do {
                            try fm.moveItem(at: stageDirURL, to: newDirURL)
                            let parentRel = dr.parentComponents.joined(separator: "/")
                            if !parentRel.isEmpty { noteTouchedParent("\(parentRel)/\(dr.toComponent)", newDirURL) }
                        } catch {
                            try? fm.moveItem(at: stageDirURL, to: oldDirURL)
                            throw error
                        }
                    } catch {
                        failedDirRenameKeys.insert(dr.canonicalFull)
                        if checkDisconnected(error) { result.disconnected = true; result.finishedAt = Date(); return result }
                        let rel = (dr.parentComponents + [dr.toComponent]).joined(separator: "/")
                        result.errors.append("\(rel): Couldn't rename backup folder. \(error.localizedDescription)")
                    }
                }
            }

            func isHandledByDirRenameOnly(_ m: BackupSyncPlan.MoveItem) -> Bool {
                guard !destCaseSensitive, m.isCaseOnlyRename else { return false }
                let fromName = m.fromDestinationURL.lastPathComponent.precomposedStringWithCanonicalMapping
                let toName = m.toDestinationURL.lastPathComponent.precomposedStringWithCanonicalMapping
                guard fromName == toName else { return false }
                let dirComps = Array(m.toRelativePath.split(separator: "/").map(String.init).dropLast())
                for d in 0..<dirComps.count {
                    let canonicalPrefix = dirComps[0...d].map { $0.precomposedStringWithCanonicalMapping.lowercased() }.joined(separator: "/")
                    if failedDirRenameKeys.contains(canonicalPrefix) { return false }
                }
                return fm.fileExists(atPath: m.toDestinationURL.path)
            }

            var stagedPaths: [Int: URL] = [:]

            // Put every staged file back at its original path (used when the run stops mid-stage).
            // Anything that can't be restored keeps its `.parity-stage` name, which the next plan
            // rename-matches or archives: staged files are never deleted as stale temp files.
            func rollbackStaged(from start: Int) {
                for j in start..<plan.moves.count {
                    if let staged = stagedPaths[j], fm.fileExists(atPath: staged.path) {
                        try? fm.moveItem(at: staged, to: plan.moves[j].fromDestinationURL)
                    }
                }
            }

            for (i, m) in plan.moves.enumerated() {
                if stopped() {
                    rollbackStaged(from: 0)
                    result.interrupted = true; result.finishedAt = Date(); return result
                }
                if isHandledByDirRenameOnly(m) { continue }
                let needsStage = m.isCaseOnlyRename || toKeys.contains(key(m.fromRelativePath))
                if needsStage && fm.fileExists(atPath: m.fromDestinationURL.path) {
                    let stageURL = m.fromDestinationURL.deletingLastPathComponent()
                        .appendingPathComponent(".\(m.fromDestinationURL.lastPathComponent).\(UUID().uuidString.prefix(8))\(BackupExclusions.stagedMoveSuffix)")
                    do {
                        try fm.moveItem(at: m.fromDestinationURL, to: stageURL)
                        stagedPaths[i] = stageURL
                    } catch {
                        if checkDisconnected(error) { result.disconnected = true; result.finishedAt = Date(); return result }
                        result.errors.append("\(m.fromRelativePath): Couldn't rename the backup copy. \(error.localizedDescription)")
                    }
                }
            }

            var manifestAdds: [BackupManifestRecord] = []
            var manifestRemoves: [String] = []
            for (i, m) in plan.moves.enumerated() {
                if stopped() {
                    // Roll back any uncompleted staged files to their original paths.
                    rollbackStaged(from: i)
                    result.interrupted = true
                    break
                }
                if isHandledByDirRenameOnly(m) {
                    noteTouchedParent(m.toRelativePath, m.toDestinationURL)
                    result.movedCount += 1
                    addProgressFiles(1)
                    manifestRemoves.append(m.fromRelativePath)
                    manifestAdds.append(BackupManifestRecord(
                        relativePath: m.toRelativePath, size: m.size, mtime: m.sourceMtime,
                        xxh64: existingManifest[m.fromRelativePath]?.xxh64,
                        primaryInode: m.sourceInode, frameKey: m.frameKey
                    ))
                    audit?.append(.init(action: "backup-move", source: m.fromDestinationURL.path,
                                        destination: m.toDestinationURL.path, frameKey: m.frameKey,
                                        note: "dest=\(plan.destination.volumeName)"))
                    emit("Moving renamed files", m.toRelativePath)
                    continue
                }
                let currentSource = stagedPaths[i] ?? m.fromDestinationURL
                guard fm.fileExists(atPath: currentSource.path) else { continue }
                do {
                    try ensureInsideRoot(m.toDestinationURL, root: backupRoot)
                    try fm.createDirectory(at: m.toDestinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try fm.moveItem(at: currentSource, to: m.toDestinationURL)
                    noteTouchedParent(m.toRelativePath, m.toDestinationURL)
                    noteTouchedParent(m.fromRelativePath, m.fromDestinationURL)
                    result.movedCount += 1
                    addProgressFiles(1)
                    manifestRemoves.append(m.fromRelativePath)
                    manifestAdds.append(BackupManifestRecord(
                        relativePath: m.toRelativePath, size: m.size, mtime: m.sourceMtime,
                        xxh64: existingManifest[m.fromRelativePath]?.xxh64,
                        primaryInode: m.sourceInode, frameKey: m.frameKey
                    ))
                    audit?.append(.init(action: "backup-move", source: m.fromDestinationURL.path,
                                        destination: m.toDestinationURL.path, frameKey: m.frameKey,
                                        note: "dest=\(plan.destination.volumeName)"))
                    emit("Moving renamed files", m.toRelativePath)
                } catch {
                    if let staged = stagedPaths[i], fm.fileExists(atPath: staged.path) {
                        try? fm.moveItem(at: staged, to: m.fromDestinationURL)
                    }
                    if checkDisconnected(error) { result.disconnected = true; break }
                    result.errors.append("\(m.fromRelativePath): Couldn't move the backup copy to \(m.toRelativePath). \(error.localizedDescription)")
                }
            }
            store?.removeBackupManifestEntries(destinationID: plan.destination.id, relativePaths: manifestRemoves)
            store?.recordBackupManifest(destinationID: plan.destination.id, manifestAdds)
            if result.interrupted || result.disconnected {
                result.finishedAt = Date()
                return result
            }
        }

        // MARK: Phase 2 — Three-Path Verified Copies
        // Path A: Same-volume APFS CoW clone (opt-in)
        // Path B: Small-file concurrent cached worker pool (< 2 MiB) with batched F_BARRIERFSYNC
        // Path C: Large-file AlignedSlabPool streaming + pipelined 1.5× uncached verification

        var manifestBatch: [BackupManifestRecord] = []
        var hashBatch: [String: BackupHashRecord] = [:]
        var fileCheckBatch: [String: BackupHashRecord] = [:]
        func flushStoreBatches() {
            shared.lock.lock()
            let m = manifestBatch; manifestBatch.removeAll()
            let h = hashBatch; hashBatch.removeAll()
            let f = fileCheckBatch; fileCheckBatch.removeAll()
            shared.lock.unlock()
            store?.recordBackupManifest(destinationID: plan.destination.id, m)
            store?.recordBackupHashes(destinationID: plan.destination.id, h)
            store?.recordBackupFileChecks(destinationID: plan.destination.id, f)
        }

        func recordCompletedCopy(_ c: PipelinedVerifier.CompletedCommit, wasCloned: Bool = false, countProgress: Bool = true) {
            shared.lock.lock()
            if !c.datesPreserved { result.datesNotPreserved = true }
            if c.metadataDegraded { result.metadataDegraded = true }
            if c.resumeModeWasZeroReread { result.resumedZeroRereadCount += 1 }
            if c.resumeModeWasStride { result.strideRecoveredCount += 1 }
            if wasCloned { result.clonedCount += 1 }
            if c.item.isRepair { result.repairedCount += 1 }
            result.copiedCount += 1
            result.bytesCopied &+= c.copiedBytes
            manifestBatch.append(BackupManifestRecord(
                relativePath: c.item.relativePath, size: c.item.sourceSize, mtime: c.item.sourceMtime,
                xxh64: c.hash.hex16, primaryInode: c.item.sourceInode, frameKey: c.item.frameKey
            ))
            if !tuning.skipsVerification, let record = verifiedCopyRecord(for: c.item, expectedSourceStamp: c.sourceStamp, xxh64: c.hash.hex16) {
                if c.item.isCR3, let fk = c.item.frameKey {
                    hashBatch[fk] = record
                } else {
                    fileCheckBatch[c.item.relativePath] = record
                }
            }
            let shouldFlush = manifestBatch.count >= 20
            shared.lock.unlock()

            noteTouchedParent(c.item.relativePath, c.item.destinationURL)
            if countProgress { addProgressFiles(1) }
            audit?.append(.init(
                action: c.item.isRepair ? "backup-repair" : (wasCloned ? "backup-clone" : "backup-copy"),
                source: c.item.sourceURL.path,
                destination: c.item.destinationURL.path,
                frameKey: c.item.frameKey,
                xxh64: c.hash.hex16,
                note: c.item.isRepair ? "previous copy failed its checksum" : nil,
                bytes: c.copiedBytes
            ))
            if shouldFlush { flushStoreBatches() }
        }

        let sqliteCopies = plan.copies.filter(\.isSQLiteSessionDB)
        let smallCopies = plan.copies.filter { !$0.isSQLiteSessionDB && $0.sourceSize < tuning.smallFileThresholdBytes }
        let largeCopies = plan.copies.filter { !$0.isSQLiteSessionDB && $0.sourceSize >= tuning.smallFileThresholdBytes }
        let canSameVolumeClone = plan.policy.allowSameVolumeClone
            && plan.sourceProfile.deviceID != 0
            && plan.sourceProfile.deviceID == plan.volumeProfile.deviceID
            && plan.volumeProfile.supportsClone

        // 2a. SQLite `.cosessiondb` copies via live-safe online backup API.
        for item in sqliteCopies {
            if stopped() { result.interrupted = true; break }
            emit("Copying session database", item.relativePath)
            do {
                try ensureInsideRoot(item.destinationURL, root: backupRoot)
                try fm.createDirectory(at: item.destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                let effectiveMtime = max(item.sourceMtime, effectiveWalMtime(for: item.sourceURL))
                let historyKeep = plan.policy.archiveReplacedFiles ? plan.policy.sessionDatabaseHistoryCount : 0
                let historyDir = backupRoot
                    .appendingPathComponent(BackupExclusions.archiveFolderName, isDirectory: true)
                    .appendingPathComponent(BackupExclusions.sessionDatabaseHistoryFolderName, isDirectory: true)
                    .appendingPathComponent((item.relativePath as NSString).deletingLastPathComponent, isDirectory: true)
                let ok = try copySQLiteSessionDB(
                    from: item.sourceURL,
                    to: item.destinationURL,
                    profile: plan.volumeProfile,
                    overrideMtime: effectiveMtime,
                    historyDirectory: historyKeep > 0 ? historyDir : nil,
                    historyKeep: historyKeep,
                    gate: gate,
                    shouldStop: shouldStop
                )
                if !ok.completed {
                    result.interrupted = true
                    break
                }
                if !ok.datesPreserved { result.datesNotPreserved = true }
                if ok.metadataDegraded { result.metadataDegraded = true }
                noteTouchedParent(item.relativePath, item.destinationURL)
                result.copiedCount += 1
                result.bytesCopied &+= item.sourceSize
                addProgressBytes(item.bytesRemaining, "Copying session database", item.relativePath)
                addProgressFiles(1)
                manifestBatch.append(BackupManifestRecord(
                    relativePath: item.relativePath, size: item.sourceSize, mtime: effectiveMtime,
                    xxh64: nil, primaryInode: item.sourceInode, frameKey: nil
                ))
                audit?.append(.init(action: "backup-sqlite", source: item.sourceURL.path,
                                    destination: item.destinationURL.path,
                                    note: "dest=\(plan.destination.volumeName)"))
            } catch {
                if checkDisconnected(error) { result.disconnected = true; break }
                result.errors.append(failure(item, error, plan: plan, audit: audit))
            }
        }
        flushStoreBatches()

        // 2b. Path B — Small-file worker pool (< 2 MiB) with cached I/O & batched F_BARRIERFSYNC.
        if !result.interrupted && !result.disconnected && !smallCopies.isEmpty {
            emit("Copying small files", nil)
            // Pre-create all needed parent directories once to avoid mkdir contention across workers.
            for dir in Set(smallCopies.map { $0.destinationURL.deletingLastPathComponent() }) {
                try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            }

            let workerCount = min(tuning.smallFileWorkers, smallCopies.count)
            let batchSize = tuning.smallFileFlushBatch
            // Each staged file is flushed and evicted from the buffer cache by `verifyAndCommit` before its
            // read-back, so verification reads the drive rather than RAM. (A barrier on one file does not
            // push any other file's dirty pages, so there is no safe batch-wide shortcut.)
            let chunks: [[BackupSyncPlan.CopyItem]] = stride(from: 0, to: smallCopies.count, by: batchSize).map {
                Array(smallCopies[$0..<min($0 + batchSize, smallCopies.count)])
            }

            for batch in chunks {
                if stopped() { result.interrupted = true; break }

                final class StagedSmallBox: @unchecked Sendable {
                    let lock = NSLock()
                    var nextIndex = 0
                    var staged: [(item: BackupSyncPlan.CopyItem, tmpURL: URL, hash: UInt64, sourceMtime: Double?, sourceStamp: FileStamp?, wasCloned: Bool)] = []
                    var disconnected = false
                    var interrupted = false
                    var errors: [String] = []
                    var changed: [String] = []
                }
                let box = StagedSmallBox()
                let batchSnapshot = batch
                let effectiveWorkers = min(workerCount, batchSnapshot.count)

                // Use concurrentPerform so the calling thread participates directly, preventing
                // libdispatch cooperative-pool starvation when called from Swift Concurrency tasks.
                DispatchQueue.concurrentPerform(iterations: effectiveWorkers) { _ in
                    while true {
                        if let gate, !gate.waitIfPaused() {
                            box.lock.lock(); box.interrupted = true; box.lock.unlock()
                            return
                        }
                        if shouldStop?() == true {
                            box.lock.lock(); box.interrupted = true; box.lock.unlock()
                            return
                        }
                        box.lock.lock()
                        if box.disconnected || box.interrupted || box.nextIndex >= batchSnapshot.count {
                            box.lock.unlock()
                            return
                        }
                        let item = batchSnapshot[box.nextIndex]
                        box.nextIndex += 1
                        box.lock.unlock()

                        do {
                            try ensureInsideRoot(item.destinationURL, root: backupRoot)
                            switch try copySmallFileToStaging(
                                item: item,
                                allowClone: canSameVolumeClone,
                                policy: plan.policy,
                                gate: gate,
                                shouldStop: shouldStop
                            ) {
                            case .staged(let staged):
                                addProgressBytes(item.sourceSize, "Copying small files", item.relativePath)
                                box.lock.lock()
                                box.staged.append((item, staged.tmpURL, staged.hash, staged.sourceMtime, staged.sourceStamp, staged.wasCloned))
                                box.lock.unlock()
                            case .changed:
                                audit?.append(.init(action: "backup-skip-changed", source: item.sourceURL.path,
                                                    destination: item.destinationURL.path,
                                                    note: "File changed on primary since planning or during copy; skipped for this pass"))
                                box.lock.lock(); box.changed.append(item.relativePath); box.lock.unlock()
                            case .interrupted:
                                box.lock.lock(); box.interrupted = true; box.lock.unlock()
                            }
                        } catch {
                            let disc = checkDisconnected(error)
                            box.lock.lock()
                            if disc { box.disconnected = true }
                            else { box.errors.append(failure(item, error, plan: plan, audit: audit)) }
                            box.lock.unlock()
                        }
                    }
                }

                if !box.changed.isEmpty { result.changedDuringCopy.append(contentsOf: box.changed) }

                // Verify, apply metadata, and atomically commit staged files in parallel across the batch workers.
                if box.disconnected || box.interrupted {
                    for entry in box.staged { unlink(entry.tmpURL.path) }
                } else if !box.staged.isEmpty {
                    let stagedSnapshot = box.staged
                    final class CommitBox: @unchecked Sendable {
                        let lock = NSLock()
                        var nextIndex = 0
                        var completed: [(PipelinedVerifier.CompletedCommit, Bool)] = []
                        var disconnected = false
                        var errors: [String] = []
                    }
                    let cbox = CommitBox()
                    let commitWorkers = min(workerCount, stagedSnapshot.count)
                    DispatchQueue.concurrentPerform(iterations: commitWorkers) { _ in
                        while true {
                            cbox.lock.lock()
                            let idx = cbox.nextIndex
                            if cbox.disconnected || idx >= stagedSnapshot.count {
                                cbox.lock.unlock()
                                return
                            }
                            cbox.nextIndex += 1
                            cbox.lock.unlock()

                            let entry = stagedSnapshot[idx]
                            let job = PipelinedVerifier.PendingCommit(
                                item: entry.item,
                                tmpURL: entry.tmpURL,
                                expectedHash: entry.hash,
                                copiedBytes: entry.item.sourceSize,
                                resumeModeWasZeroReread: false,
                                resumeModeWasStride: false,
                                sourceMtime: entry.sourceMtime,
                                sourceStamp: entry.sourceStamp,
                                archiveExisting: { existingURL in
                                    if plan.policy.archiveReplacedFiles {
                                        return try archiveFile(existingURL, entry.item.relativePath)
                                    }
                                    return nil
                                }
                            )
                            switch PipelinedVerifier.verifyAndCommit(
                                job, profile: plan.volumeProfile, tuning: tuning,
                                destinationID: plan.destination.id, store: store
                            ) {
                            case .success(let committed):
                                addProgressFiles(1)
                                cbox.lock.lock()
                                cbox.completed.append((committed, entry.wasCloned))
                                cbox.lock.unlock()
                            case .failure(let error):
                                let disc = checkDisconnected(error)
                                cbox.lock.lock()
                                if disc { cbox.disconnected = true }
                                else { cbox.errors.append(failure(entry.item, error, plan: plan, audit: audit)) }
                                cbox.lock.unlock()
                            }
                        }
                    }
                    for (committed, wasCloned) in cbox.completed {
                        recordCompletedCopy(committed, wasCloned: wasCloned, countProgress: false)
                    }
                    if cbox.disconnected { result.disconnected = true }
                    if !cbox.errors.isEmpty { result.errors.append(contentsOf: cbox.errors) }
                }

                if box.disconnected { result.disconnected = true; break }
                if box.interrupted { result.interrupted = true; break }
                if !box.errors.isEmpty { result.errors.append(contentsOf: box.errors) }
            }
            flushStoreBatches()
        }

        // 2c. Path C — Large-file AlignedSlabPool streaming + pipelined 1.5× verification.
        if !result.interrupted && !result.disconnected && !largeCopies.isEmpty {
            let maxItemSize = largeCopies.map(\.sourceSize).max() ?? 0
            // Keep 4 MiB slabs for medium files (< 32 MiB) for crisp pause granularity; full 8–16 MiB slabs for big media.
            let activeSlabBytes = maxItemSize >= (32 << 20) ? tuning.slabBytes : min(tuning.slabBytes, 4 << 20)
            let slabPool = AlignedSlabPool(slabBytes: activeSlabBytes, slabCount: tuning.ringSlabCount)
            defer { slabPool.close() }

            let verifier = PipelinedVerifier(
                maxInFlight: tuning.pipelineVerification ? 2 : 1,
                profile: plan.volumeProfile,
                tuning: tuning,
                destinationID: plan.destination.id,
                store: store,
                onComplete: { _ in
                    addProgressFiles(1)
                }
            )
            var submittedToVerifier = false

            for item in largeCopies {
                if stopped() { result.interrupted = true; break }
                emit("Copying files", item.relativePath)

                let maxAttempts = 1 + plan.policy.maxTransientRetries
                var mutationRetried = false
                var attempt = 0
                while attempt < maxAttempts {
                    attempt += 1
                    do {
                        try ensureInsideRoot(item.destinationURL, root: backupRoot)
                        try fm.createDirectory(at: item.destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)

                        // Optional Path A: same-volume APFS CoW clone for large files when opted in.
                        var cloneStat = stat()
                        if canSameVolumeClone, lstat(item.sourceURL.path, &cloneStat) == 0,
                           statMatchesPlan(cloneStat, size: item.sourceSize) {
                            let tmpURL = item.destinationURL.deletingLastPathComponent()
                                .appendingPathComponent(".\(item.destinationURL.lastPathComponent).\(UUID().uuidString.prefix(8)).parity-tmp")
                            if PosixIOHints.tryClone(from: item.sourceURL.path, to: tmpURL.path) {
                                let hash: UInt64
                                do {
                                    hash = try XXHash64.hashFile(item.sourceURL, noCache: false, readAhead: true, chunkSize: activeSlabBytes)
                                } catch {
                                    unlink(tmpURL.path)
                                    throw asSourceError(error)
                                }
                                // Clone and hash read the source separately; only commit the clone if the source
                                // didn't change in between. Otherwise discard it and use the streaming path below,
                                // which has its own mutation handling.
                                var afterStat = stat()
                                if lstat(item.sourceURL.path, &afterStat) == 0, sameFileState(cloneStat, afterStat) {
                                    addProgressBytes(item.bytesRemaining, "Cloning files", item.relativePath)
                                    let job = PipelinedVerifier.PendingCommit(
                                        item: item, tmpURL: tmpURL, expectedHash: hash, copiedBytes: item.sourceSize,
                                        resumeModeWasZeroReread: false, resumeModeWasStride: false,
                                        sourceMtime: mtimeSeconds(cloneStat),
                                        sourceStamp: stampOf(cloneStat),
                                        archiveExisting: { existingURL in
                                            if plan.policy.archiveReplacedFiles { return try archiveFile(existingURL, item.relativePath) }
                                            return nil
                                        }
                                    )
                                    switch PipelinedVerifier.verifyAndCommit(
                                        job, profile: plan.volumeProfile, tuning: tuning,
                                        destinationID: plan.destination.id, store: store
                                    ) {
                                    case .success(let committed): recordCompletedCopy(committed, wasCloned: true)
                                    case .failure(let err): throw err
                                    }
                                    break
                                }
                                unlink(tmpURL.path)
                            }
                        }

                        let stageOutcome = try streamLargeFileToStaging(
                            item: item,
                            destinationID: plan.destination.id,
                            policy: plan.policy,
                            tuning: tuning,
                            slabPool: slabPool,
                            store: store,
                            gate: gate,
                            shouldStop: shouldStop,
                            writeSpeed: writeSpeed,
                            onChunkBytes: { delta in
                                addProgressBytes(delta, "Copying files", item.relativePath)
                            }
                        )
                        switch stageOutcome {
                        case .interrupted(let chunkBytes):
                            result.bytesCopied &+= chunkBytes
                            result.interrupted = true
                        case .sourceChangedMidCopy:
                            if !mutationRetried {
                                mutationRetried = true
                                audit?.append(.init(action: "backup-retry-changed", source: item.sourceURL.path,
                                                    destination: item.destinationURL.path,
                                                    note: "File modified on primary during copy; retrying once"))
                                continue
                            }
                            audit?.append(.init(action: "backup-skip-changed", source: item.sourceURL.path,
                                                destination: item.destinationURL.path,
                                                note: "File still changing on primary; skipped for this pass"))
                            result.changedDuringCopy.append(item.relativePath)
                        case .staged(let tmpURL, let expectedHash, let copiedBytes, let resumeMode, let sourceMtime, let sourceStamp):
                            let job = PipelinedVerifier.PendingCommit(
                                item: item,
                                tmpURL: tmpURL,
                                expectedHash: expectedHash,
                                copiedBytes: copiedBytes,
                                resumeModeWasZeroReread: resumeMode == .cleanZeroReread,
                                resumeModeWasStride: resumeMode == .strideRecovered,
                                sourceMtime: sourceMtime,
                                sourceStamp: sourceStamp,
                                archiveExisting: { existingURL in
                                    if plan.policy.archiveReplacedFiles {
                                        return try archiveFile(existingURL, item.relativePath)
                                    }
                                    return nil
                                }
                            )
                            submittedToVerifier = true
                            verifier.submit(job, synchronous: !tuning.pipelineVerification)
                        }
                        break
                    } catch {
                        if checkDisconnected(error) {
                            result.disconnected = true
                            break
                        }
                        if BackupIOErrors.isTransient(error) && attempt < maxAttempts {
                            let baseDelay = 0.5 * pow(2.0, Double(attempt - 1))
                            let jitter = Double.random(in: 0...0.25)
                            let keepGoing = gate?.sleepInterruptible(baseDelay + jitter) ?? {
                                Thread.sleep(forTimeInterval: baseDelay + jitter)
                                return shouldStop?() != true
                            }()
                            if !keepGoing {
                                result.interrupted = true
                                break
                            }
                            continue
                        }
                        result.errors.append(failure(item, error, plan: plan, audit: audit))
                        break
                    }
                }
                if result.interrupted || result.disconnected { break }
            }

            // Drain all pipelined verification & commit jobs before moving to Phase 3.
            if submittedToVerifier && tuning.pipelineVerification {
                emit(ThroughputEstimator.verifyingPhase, nil)
            }
            let verified = verifier.waitAll()
            for committed in verified.completed {
                recordCompletedCopy(committed, countProgress: false)
            }
            for (item, error) in verified.errors {
                if checkDisconnected(error) {
                    result.disconnected = true
                } else {
                    result.errors.append(failure(item, error, plan: plan, audit: audit))
                }
            }
            flushStoreBatches()
        }

        if result.interrupted || result.disconnected {
            result.finishedAt = Date()
            return result
        }

        // MARK: Phase 3 — Archive or remove orphaned files

        var removedManifestPaths: [String] = []
        for item in plan.archives {
            if stopped() { result.interrupted = true; break }
            guard fm.fileExists(atPath: item.destinationURL.path) else {
                removedManifestPaths.append(item.relativePath)
                continue
            }
            emit(plan.policy.archiveRemovedFiles ? "Archiving removed files" : "Removing files", item.relativePath)
            do {
                if plan.policy.archiveRemovedFiles {
                    _ = try archiveFile(item.destinationURL, item.archiveRelativePath)
                    result.archivedCount += 1
                } else {
                    try fm.removeItem(at: item.destinationURL)
                    result.deletedCount += 1
                    audit?.append(.init(action: "backup-delete", source: nil, destination: item.destinationURL.path,
                                        note: "dest=\(plan.destination.volumeName)"))
                }
                noteTouchedParent(item.relativePath, item.destinationURL)
                removedManifestPaths.append(item.relativePath)
                addProgressFiles(1)
            } catch {
                if checkDisconnected(error) { result.disconnected = true; break }
                result.errors.append("\(item.relativePath): Couldn't archive the backup copy. \(error.localizedDescription)")
            }
        }
        store?.removeBackupManifestEntries(destinationID: plan.destination.id, relativePaths: removedManifestPaths)

        // MARK: Phase 4 — Flush parent directories, prune empty dirs & finalize directory metadata post-order

        if !result.interrupted && !result.disconnected {
            pruneEmptyDirectories(under: backupRoot, primaryRoot: plan.primaryRoot)
            shared.lock.lock()
            let dirsToSync = shared.touchedParentDirs
            let relDirs = shared.touchedRelativeDirs
            result.archiveFolderURL = shared.archiveFolderUsed
            shared.lock.unlock()
            for dirURL in dirsToSync where fm.fileExists(atPath: dirURL.path) {
                AttributePreserver.fsyncDirectory(dirURL)
            }
            AttributePreserver.finalizeDirectoriesPostOrder(
                touchedRelativeDirectories: relDirs,
                primaryRoot: plan.primaryRoot,
                backupRoot: backupRoot,
                profile: plan.volumeProfile
            )
        } else {
            shared.lock.lock()
            result.archiveFolderURL = shared.archiveFolderUsed
            shared.lock.unlock()
        }

        if result.datesNotPreserved {
            audit?.append(.init(action: "backup-warning", destination: backupRoot.path,
                                note: "File dates not kept by destination filesystem"))
        } else if result.metadataDegraded {
            audit?.append(.init(action: "backup-warning", destination: backupRoot.path,
                                note: "Some macOS metadata (xattrs/flags) could not be stored by destination filesystem"))
        }

        emit("Finishing", nil)
        result.finishedAt = Date()
        return result
    }

    // MARK: Single-Source-Read Multi-Drive Fan-Out

    /// Executes 2+ backup plans simultaneously, reading large files shared across destinations from
    /// the primary drive **strictly once** into page-aligned slabs and writing concurrently to each
    /// target lane with independent per-lane fault isolation. Remaining per-destination moves, small
    /// files, unshared copies, SQLite DBs, and archives execute concurrently per destination.
    public static func executeFanout(
        plans: [BackupSyncPlan],
        store: IndexStore?,
        audit: AuditLog?,
        allowBulkRemovalFor: Set<String> = [],
        allowBackupOnlyArchiveFor: Set<String> = [],
        allowSubstantialChangesFor: Set<String> = [],
        approvalsByDestination: [String: BackupSyncApproval] = [:],
        gate: ExecutionGate? = nil,
        shouldStop: (@Sendable () -> Bool)? = nil,
        throttleProgress: Bool = false,
        progress: (@Sendable (BackupSyncProgress) -> Void)? = nil
    ) -> [BackupSyncResult] {
        guard plans.count > 1 else {
            return plans.map { p in
                execute(
                    plan: p, store: store, audit: audit,
                    allowBulkRemoval: allowBulkRemovalFor.contains(p.destination.id),
                    allowBackupOnlyArchive: allowBackupOnlyArchiveFor.contains(p.destination.id),
                    allowSubstantialChanges: allowSubstantialChangesFor.contains(p.destination.id),
                    approval: approvalsByDestination[p.destination.id],
                    gate: gate, shouldStop: shouldStop,
                    throttleProgress: throttleProgress, progress: progress
                )
            }
        }

        // Partition runnable vs blocked plans.
        var resultsByID: [String: BackupSyncResult] = [:]
        var runnable: [BackupSyncPlan] = []
        for p in plans {
            let approval = approvalsByDestination[p.destination.id]
            if let issue = p.preflightIssue {
                var r = BackupSyncResult(destination: p.destination)
                r.preflightIssue = issue
                resultsByID[p.destination.id] = r
            } else if let approval {
                if !approval.approves(p) {
                    var r = BackupSyncResult(destination: p.destination)
                    r.confirmationBlocked = true
                    r.backupOnlyBlocked = p.requiresBackupOnlyConfirmation && !approval.approvesBackupOnly(p)
                    r.bulkRemovalBlocked = p.requiresBulkRemovalConfirmation && !approval.approvesArchives(p)
                    resultsByID[p.destination.id] = r
                } else if p.hasWork {
                    runnable.append(p)
                } else {
                    resultsByID[p.destination.id] = BackupSyncResult(destination: p.destination)
                }
            } else if p.requiresBackupOnlyConfirmation && !allowBackupOnlyArchiveFor.contains(p.destination.id) {
                var r = BackupSyncResult(destination: p.destination)
                r.backupOnlyBlocked = true
                r.confirmationBlocked = true
                resultsByID[p.destination.id] = r
            } else if p.requiresBulkRemovalConfirmation && !allowBulkRemovalFor.contains(p.destination.id) {
                var r = BackupSyncResult(destination: p.destination)
                r.bulkRemovalBlocked = true
                r.confirmationBlocked = true
                resultsByID[p.destination.id] = r
            } else if p.requiresSubstantialChangeConfirmation && !allowSubstantialChangesFor.contains(p.destination.id) {
                var r = BackupSyncResult(destination: p.destination)
                r.confirmationBlocked = true
                resultsByID[p.destination.id] = r
            } else if p.hasWork {
                runnable.append(p)
            } else {
                resultsByID[p.destination.id] = BackupSyncResult(destination: p.destination)
            }
        }
        guard runnable.count > 1 else {
            for p in runnable {
                resultsByID[p.destination.id] = execute(
                    plan: p, store: store, audit: audit,
                    allowBulkRemoval: allowBulkRemovalFor.contains(p.destination.id),
                    allowBackupOnlyArchive: allowBackupOnlyArchiveFor.contains(p.destination.id),
                    allowSubstantialChanges: allowSubstantialChangesFor.contains(p.destination.id),
                    approval: approvalsByDestination[p.destination.id],
                    gate: gate, shouldStop: shouldStop,
                    throttleProgress: throttleProgress, progress: progress
                )
            }
            return plans.compactMap { resultsByID[$0.destination.id] }
        }

        // Compare same-size overwrites before choosing shared files (see `resolveIdenticalOverwrites`).
        var datesCorrectedByID: [String: Int] = [:]
        for idx in runnable.indices {
            let resolved = resolveIdenticalOverwrites(
                runnable[idx], store: store, audit: logAudit(audit, for: runnable[idx]),
                shouldStop: { (gate.map { !$0.waitIfPaused() } ?? false) || shouldStop?() == true }, progress: progress)
            runnable[idx] = resolved.plan
            datesCorrectedByID[runnable[idx].destination.id] = resolved.corrected
        }

        let datesCorrectedSnapshot = datesCorrectedByID

        // Identify shared large non-SQLite files across 2+ destinations sharing the same primary root
        // (and with no active partial checkpoint so all lanes stream cleanly from offset 0).
        struct FanoutTally {
            var copied: Int = 0
            var repaired: Int = 0
            var bytes: UInt64 = 0
            var shared: Int = 0
            var errors: [String] = []
            var disconnected: Bool = false
            var interrupted: Bool = false
            var datesNotPreserved: Bool = false
            var metadataDegraded: Bool = false
            var touchedParentDirs: Set<URL> = []
            var touchedRelativeDirs: Set<String> = []
            var archiveFolderUsed: URL? = nil
        }
        final class FanoutStateBox: @unchecked Sendable {
            let lock = NSLock()
            var handledByFanout: [String: Set<String>] = [:]
            var tallies: [String: FanoutTally] = [:]
            var deadLanes = Set<String>()
        }

        let fm = FileManager.default
        let primaryGroups = Dictionary(grouping: runnable) { $0.primaryRoot.path }
        let fanoutBox = FanoutStateBox()
        // One recorder per drive for the whole run: shared files first, then the drive's own.
        let fanoutSpeeds = Dictionary(runnable.map { ($0.destination.id, writeSpeedRecorder(for: $0, store: store)) }, uniquingKeysWith: { a, _ in a })
            .compactMapValues { $0 }

        for (_, groupPlans) in primaryGroups where groupPlans.count > 1 {
            // Map relativePath -> [(plan, copyItem)]
            var byRelPath: [String: [(plan: BackupSyncPlan, item: BackupSyncPlan.CopyItem)]] = [:]
            for p in groupPlans {
                let tuning = p.tuning
                for c in p.copies where !c.isSQLiteSessionDB
                    && c.sourceSize >= tuning.smallFileThresholdBytes
                    && c.bytesRemaining == c.sourceSize {
                    byRelPath[c.relativePath, default: []].append((p, c))
                }
            }

            let sharedEntries = byRelPath
                .filter { $0.value.count >= 2 }
                .sorted { $0.key < $1.key }

            guard !sharedEntries.isEmpty else { continue }

            let slabBytes = groupPlans.map { $0.tuning.slabBytes }.min() ?? (4 << 20)
            let maxSharedSize = sharedEntries.compactMap { $0.value.first?.item.sourceSize }.max() ?? 0
            let activeSlab = maxSharedSize >= (32 << 20) ? slabBytes : min(slabBytes, 4 << 20)
            let slabPool = AlignedSlabPool(slabBytes: activeSlab, slabCount: 4)
            defer { slabPool.close() }

            let runStamp = archiveTimestamp(Date())

            // Per-destination live telemetry during the shared fan-out stage so multi-drive UI
            // immediately shows every active volume's progress, speed, and ETA.
            var fanoutEstimators: [String: ThroughputEstimator] = [:]
            if let progress {
                for p in groupPlans {
                    let speed = fanoutSpeeds[p.destination.id]
                    let est = ThroughputEstimator(
                        destinationID: p.destination.id,
                        volumeName: p.destination.volumeName,
                        filesTotal: p.moves.count + p.copies.count + p.archives.count,
                        bytesTotal: p.totalBytesToCopy,
                        slowDrive: { speed?.slowDrive },
                        onSnapshot: progress
                    )
                    if throttleProgress { est.start() }
                    fanoutEstimators[p.destination.id] = est
                }
            }
            defer {
                for est in fanoutEstimators.values { est.stop(emitFinal: false) }
            }
            let estimatorsSnapshot = fanoutEstimators

            // Verify and commit file N on a background thread while file N+1 streams to the drives, as
            // the single-drive path does. Spinning disks keep it in step to avoid seeking between the two.
            let pipelineCommits = groupPlans.allSatisfy {
                $0.tuning.pipelineVerification
            }
            let commitThread = SerialJobThread(name: "com.bencolson.parity.fanout-verify", maxQueued: 2)
            // Declared after the estimators' defer so it runs first: commits still report into them.
            defer { commitThread.waitAll() }

            for (relPath, targets) in sharedEntries {
                if let gate, !gate.waitIfPaused() {
                    fanoutBox.lock.lock()
                    for t in targets { fanoutBox.tallies[t.plan.destination.id, default: FanoutTally()].interrupted = true }
                    fanoutBox.lock.unlock()
                    break
                }
                if shouldStop?() == true {
                    fanoutBox.lock.lock()
                    for t in targets { fanoutBox.tallies[t.plan.destination.id, default: FanoutTally()].interrupted = true }
                    fanoutBox.lock.unlock()
                    break
                }

                fanoutBox.lock.lock()
                let liveTargets = targets.filter { !fanoutBox.deadLanes.contains($0.plan.destination.id) }
                fanoutBox.lock.unlock()
                guard liveTargets.count >= 2 else { continue }
                // One read feeds every lane, so every lane's plan must agree on the file it expects. If the
                // source changed between plan builds, leave it to the per-destination passes.
                guard Set(liveTargets.map(\.item.sourceSize)).count == 1 else { continue }
                let srcURL = liveTargets[0].item.sourceURL
                let srcSize = liveTargets[0].item.sourceSize
                let srcMtime = liveTargets[0].item.sourceMtime

                // Open source ONCE for all N lanes.
                let srcFD = open(srcURL.path, O_RDONLY | O_NOFOLLOW)
                guard srcFD >= 0 else { continue }
                defer { close(srcFD) }
                if liveTargets[0].plan.sourceProfile.isLocal {
                    _ = fcntl(srcFD, F_NOCACHE, 1)
                    _ = fcntl(srcFD, F_RDAHEAD, 1)
                }
                var preStat = stat()
                guard fstat(srcFD, &preStat) == 0 else { continue }
                // Grown or shrunk since planning: leave it to the per-destination pass, which reports it as
                // changed instead of committing a copy truncated to the planned size.
                guard statMatchesPlan(preStat, size: srcSize) else { continue }
                let readMtime = mtimeSeconds(preStat)
                let readStamp = stampOf(preStat)

                for t in liveTargets {
                    if let est = estimatorsSnapshot[t.plan.destination.id] {
                        est.setPhase("Copying files", file: relPath)
                        if !throttleProgress { est.tick() }
                    }
                }

                // Open staging FD per lane.
                final class LaneState: @unchecked Sendable {
                    let plan: BackupSyncPlan
                    let item: BackupSyncPlan.CopyItem
                    let tuning: IoTuningProfile
                    let tmpURL: URL
                    var fd: Int32 = -1
                    var failedError: Error?
                    var disconnected = false

                    init(plan: BackupSyncPlan, item: BackupSyncPlan.CopyItem, tuning: IoTuningProfile, tmpURL: URL) {
                        self.plan = plan; self.item = item; self.tuning = tuning; self.tmpURL = tmpURL
                    }
                }

                var lanes: [LaneState] = []
                for t in liveTargets {
                    let tuning = t.plan.tuning
                    let tmpURL = t.item.destinationURL.deletingLastPathComponent()
                        .appendingPathComponent(".\(t.item.destinationURL.lastPathComponent).\(UUID().uuidString.prefix(8)).parity-tmp")
                    let lane = LaneState(plan: t.plan, item: t.item, tuning: tuning, tmpURL: tmpURL)
                    do {
                        try ensureInsideRoot(t.item.destinationURL, root: t.plan.backupRoot)
                        try fm.createDirectory(at: t.item.destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                        let fd = open(tmpURL.path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, 0o600)
                        guard fd >= 0 else { throw ParityError.io("Create staging file", errno) }
                        lane.fd = fd
                        if tuning.largeFileUncached { _ = fcntl(fd, F_NOCACHE, 1) }
                        if tuning.usePreallocate && srcSize > 0 { try PosixIOHints.preallocate(fd: fd, byteCount: srcSize) }
                        lanes.append(lane)
                    } catch {
                        if lane.fd >= 0 { close(lane.fd); lane.fd = -1 }
                        unlink(tmpURL.path)
                        lane.failedError = error
                        if BackupIOErrors.isVolumeDisconnect(error) || BackupVolumeCheck.mountedVolume(for: t.plan.backupRoot) == nil {
                            lane.disconnected = true
                            fanoutBox.lock.lock(); fanoutBox.deadLanes.insert(t.plan.destination.id); fanoutBox.lock.unlock()
                        }
                        lanes.append(lane)
                    }
                }

                // Single-source-read fan-out loop: a reader thread reads and hashes each slab ONCE, up to the
                // pool's depth ahead, while this thread writes each slab to every healthy lane concurrently.
                var offset: UInt64 = 0
                var interrupted = false
                var readState = LargeReadState(
                    hasher: XXHash64(), strideIndex: 0, strideStart: 0, strideProgress: 0,
                    strideHasher: XXHash64(), strideAligned: true
                )
                let burst = LargeReadBurst(
                    fd: srcFD, from: 0, size: srcSize, chunkSize: slabPool.slabBytes, state: readState,
                    strideSize: 0, relativePath: relPath,
                    readAhead: liveTargets[0].plan.sourceProfile.isLocal,
                    pool: slabPool, sourceName: relPath
                )
                burst.start()
                var stopWriting = false
                while let chunk = burst.next() {
                    defer { chunk.slab.release() }
                    // After a stop, chunks already read are released unwritten; the burst ends shortly.
                    if stopWriting { continue }
                    if let gate, !gate.waitIfPaused() { interrupted = true }
                    else if shouldStop?() == true { interrupted = true }
                    let healthy = lanes.filter { $0.fd >= 0 && $0.failedError == nil }
                    if interrupted || healthy.isEmpty {
                        stopWriting = true
                        burst.requestStop()
                        continue
                    }

                    let slab = chunk.slab
                    let count = chunk.count
                    let fileOffset = off_t(offset)
                    // concurrentPerform includes the calling thread, preventing cooperative-pool starvation.
                    DispatchQueue.concurrentPerform(iterations: healthy.count) { idx in
                        let lane = healthy[idx]
                        var written = 0
                        let writeStart = WriteSpeedRecorder.now()
                        while written < count {
                            let w = pwrite(lane.fd, slab.pointer + written, count - written, fileOffset + off_t(written))
                            if w <= 0 {
                                if w < 0 && errno == EINTR { continue }
                                let err = ParityError.io("Write \(lane.item.relativePath)", w < 0 ? errno : EIO)
                                lane.failedError = err
                                if BackupIOErrors.isVolumeDisconnect(err) || BackupVolumeCheck.mountedVolume(for: lane.plan.backupRoot) == nil {
                                    lane.disconnected = true
                                }
                                break
                            }
                            written += w
                        }
                        fanoutSpeeds[lane.plan.destination.id]?.add(bytes: written, since: writeStart)
                        if written > 0, let est = estimatorsSnapshot[lane.plan.destination.id] {
                            est.addBytes(UInt64(written))
                            if !throttleProgress { est.tick() }
                        }
                    }
                    readState = chunk.stateAfter
                    offset &+= UInt64(count)
                }
                burst.join()
                let readFailed = burst.readError != nil
                if burst.poolClosed { interrupted = true }

                // Close lane staging descriptors, check source mutation, verify & commit per lane. The commit
                // flushes each staging file itself, so there is no flush here.
                var postStat = stat()
                let sourceMutated = readFailed
                    || fstat(srcFD, &postStat) != 0
                    || postStat.st_size != preStat.st_size
                    || postStat.st_mtimespec.tv_sec != preStat.st_mtimespec.tv_sec
                    || postStat.st_mtimespec.tv_nsec != preStat.st_mtimespec.tv_nsec
                    || postStat.st_ctimespec.tv_sec != preStat.st_ctimespec.tv_sec
                    || postStat.st_ctimespec.tv_nsec != preStat.st_ctimespec.tv_nsec
                    || offset != srcSize

                // A source that changed or failed to read mid-copy is recorded on no lane here: it stays out
                // of `handledByFanout`, so each destination's own pass below retries it and reports it.
                let expectedHash = readState.hasher.digest()
                var commitLanes: [LaneState] = []

                for lane in lanes {
                    if lane.fd >= 0 { close(lane.fd); lane.fd = -1 }
                    if interrupted || sourceMutated || lane.failedError != nil {
                        unlink(lane.tmpURL.path)
                        fanoutBox.lock.lock()
                        let id = lane.plan.destination.id
                        if lane.disconnected {
                            fanoutBox.deadLanes.insert(id)
                            fanoutBox.tallies[id, default: FanoutTally()].disconnected = true
                        } else if interrupted {
                            fanoutBox.tallies[id, default: FanoutTally()].interrupted = true
                        } else if let err = lane.failedError {
                            fanoutBox.tallies[id, default: FanoutTally()].errors.append(
                                failure(lane.item, err, plan: lane.plan, audit: logAudit(audit, for: lane.plan)))
                            fanoutBox.handledByFanout[id, default: []].insert(relPath)
                        }
                        fanoutBox.lock.unlock()
                        continue
                    }
                    commitLanes.append(lane)
                }

                let lanesToCommit = commitLanes
                if !lanesToCommit.isEmpty {
                    let commitAll = {
                        DispatchQueue.concurrentPerform(iterations: lanesToCommit.count) { laneIdx in
                            let lane = lanesToCommit[laneIdx]
                            let runArchiveRoot = lane.plan.backupRoot
                                .appendingPathComponent(BackupExclusions.archiveFolderName, isDirectory: true)
                                .appendingPathComponent(runStamp, isDirectory: true)
                            let job = PipelinedVerifier.PendingCommit(
                                item: lane.item,
                                tmpURL: lane.tmpURL,
                                expectedHash: expectedHash,
                                copiedBytes: srcSize,
                                resumeModeWasZeroReread: false,
                                resumeModeWasStride: false,
                                sourceMtime: readMtime,
                                sourceStamp: readStamp,
                                archiveExisting: { existingURL in
                                    guard lane.plan.policy.archiveReplacedFiles else { return nil }
                                    let target = uniqueArchiveURL(base: runArchiveRoot.appendingPathComponent(relPath))
                                    try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                                    try FileManager.default.moveItem(at: existingURL, to: target)
                                    fanoutBox.lock.lock()
                                    fanoutBox.tallies[lane.plan.destination.id, default: FanoutTally()].archiveFolderUsed = runArchiveRoot
                                    fanoutBox.lock.unlock()
                                    logAudit(audit, for: lane.plan)?.append(.init(
                                        action: "backup-archive", source: existingURL.path, destination: target.path))
                                    return target
                                }
                            )
                            let outcome = PipelinedVerifier.verifyAndCommit(
                                job, profile: lane.plan.volumeProfile, tuning: lane.tuning,
                                destinationID: lane.plan.destination.id, store: store
                            )
                            fanoutBox.lock.lock()
                            let id = lane.plan.destination.id
                            switch outcome {
                            case .success(let committed):
                                var t = fanoutBox.tallies[id, default: FanoutTally()]
                                t.copied += 1
                                if lane.item.isRepair { t.repaired += 1 }
                                t.bytes &+= srcSize
                                t.shared += 1
                                if !committed.datesPreserved { t.datesNotPreserved = true }
                                if committed.metadataDegraded { t.metadataDegraded = true }
                                t.touchedParentDirs.insert(lane.item.destinationURL.deletingLastPathComponent().standardizedFileURL)
                                var relDir = (relPath as NSString).deletingLastPathComponent
                                while !relDir.isEmpty && relDir != "." && relDir != "/" {
                                    t.touchedRelativeDirs.insert(relDir)
                                    let parent = (relDir as NSString).deletingLastPathComponent
                                    if parent == relDir { break }
                                    relDir = parent
                                }
                                fanoutBox.tallies[id] = t
                                fanoutBox.handledByFanout[id, default: []].insert(relPath)
                                fanoutBox.lock.unlock()
                                if let est = estimatorsSnapshot[id] {
                                    est.addFiles(1)
                                    if !throttleProgress { est.tick() }
                                }

                                store?.recordBackupManifest(destinationID: id, [BackupManifestRecord(
                                    relativePath: relPath, size: srcSize, mtime: srcMtime,
                                    xxh64: expectedHash.hex16, primaryInode: lane.item.sourceInode, frameKey: lane.item.frameKey
                                )])
                                if !lane.tuning.skipsVerification, let record = verifiedCopyRecord(for: lane.item, expectedSourceStamp: readStamp, xxh64: expectedHash.hex16) {
                                    if lane.item.isCR3, let fk = lane.item.frameKey {
                                        store?.recordBackupHashes(destinationID: id, [fk: record])
                                    } else {
                                        store?.recordBackupFileChecks(destinationID: id, [lane.item.relativePath: record])
                                    }
                                }
                                logAudit(audit, for: lane.plan)?.append(.init(
                                    action: lane.item.isRepair ? "backup-repair" : "backup-fanout-copy", source: srcURL.path,
                                    destination: lane.item.destinationURL.path, frameKey: lane.item.frameKey,
                                    xxh64: expectedHash.hex16,
                                    note: lane.item.isRepair ? "previous copy failed its checksum" : "read once for all drives",
                                    bytes: srcSize
                                ))
                            case .failure(let err):
                                var t = fanoutBox.tallies[id, default: FanoutTally()]
                                if BackupIOErrors.isVolumeDisconnect(err) || BackupVolumeCheck.mountedVolume(for: lane.plan.backupRoot) == nil {
                                    t.disconnected = true
                                    fanoutBox.deadLanes.insert(id)
                                } else {
                                    t.errors.append(failure(lane.item, err, plan: lane.plan, audit: logAudit(audit, for: lane.plan)))
                                    fanoutBox.handledByFanout[id, default: []].insert(relPath)
                                }
                                fanoutBox.tallies[id] = t
                                fanoutBox.lock.unlock()
                            }
                        }
                    }
                    if pipelineCommits { commitThread.submit(commitAll) } else { commitAll() }
                }
            }
        }

        // Execute remaining per-destination work concurrently across runnable destinations.
        final class RemainderBox: @unchecked Sendable {
            let lock = NSLock()
            var map: [String: BackupSyncResult] = [:]
        }
        let remainderBox = RemainderBox()
        fanoutBox.lock.lock()
        let handledSnapshot = fanoutBox.handledByFanout
        let talliesSnapshot = fanoutBox.tallies
        fanoutBox.lock.unlock()

        let runnableSnapshot = runnable
        DispatchQueue.concurrentPerform(iterations: runnableSnapshot.count) { idx in
            var p = runnableSnapshot[idx]
            let id = p.destination.id
            let tally = talliesSnapshot[id]
            let donePaths = handledSnapshot[id] ?? []

            var res: BackupSyncResult
            if tally?.disconnected == true || tally?.interrupted == true {
                res = BackupSyncResult(destination: p.destination)
            } else {
                if !donePaths.isEmpty {
                    p.copies.removeAll { donePaths.contains($0.relativePath) }
                    p.totalBytesToCopy = p.copies.reduce(UInt64(0)) { $0 &+ $1.bytesRemaining }
                }
                res = p.hasWork
                    ? run(
                        plan: p, store: store, audit: audit,
                        allowBulkRemoval: allowBulkRemovalFor.contains(id),
                        allowBackupOnlyArchive: allowBackupOnlyArchiveFor.contains(id),
                        allowSubstantialChanges: allowSubstantialChangesFor.contains(id),
                        approval: approvalsByDestination[id],
                        gate: gate, shouldStop: shouldStop, writeSpeed: fanoutSpeeds[id],
                        throttleProgress: throttleProgress, progress: progress
                    )
                    : BackupSyncResult(destination: p.destination)
            }
            res.datesCorrectedCount += datesCorrectedSnapshot[id] ?? 0
            res.writeSpeed = finish(fanoutSpeeds[id], store: store)
            if let tally {
                res.repairedCount += tally.repaired
                res.copiedCount += tally.copied
                res.bytesCopied &+= tally.bytes
                res.fanoutSharedCount += tally.shared
                if tally.disconnected { res.disconnected = true }
                if tally.interrupted { res.interrupted = true }
                if tally.datesNotPreserved { res.datesNotPreserved = true }
                if tally.metadataDegraded { res.metadataDegraded = true }
                if res.archiveFolderURL == nil { res.archiveFolderURL = tally.archiveFolderUsed }
                res.errors.insert(contentsOf: tally.errors, at: 0)
                // Fan-out directories still need F_FULLFSYNC and post-order metadata finalization so
                // renames are durable even when fan-out handled all files and `run()` did not run.
                if !res.interrupted && !res.disconnected && !tally.touchedParentDirs.isEmpty {
                    for dirURL in tally.touchedParentDirs where FileManager.default.fileExists(atPath: dirURL.path) {
                        AttributePreserver.fsyncDirectory(dirURL)
                    }
                    AttributePreserver.finalizeDirectoriesPostOrder(
                        touchedRelativeDirectories: tally.touchedRelativeDirs,
                        primaryRoot: p.primaryRoot,
                        backupRoot: p.backupRoot,
                        profile: p.volumeProfile
                    )
                }
            }
            remainderBox.lock.lock()
            remainderBox.map[id] = res
            remainderBox.lock.unlock()
        }

        for (id, r) in remainderBox.map { resultsByID[id] = r }
        return plans.compactMap { resultsByID[$0.destination.id] }
    }

    /// `audit`, also writing the human-readable log into the destination's `_Parity/Logs` folder when the
    /// plan's policy asks for it.
    public static func logAudit(_ audit: AuditLog?, for plan: BackupSyncPlan) -> AuditLog? {
        guard let audit, plan.policy.writesLogsToBackup, audit.mirrorLogsDirectory == nil else { return audit }
        return audit.mirrored(to: backupLogsDirectory(for: plan.backupRoot))
    }

    /// `<BackupSession>/_Parity/Logs`.
    public static func backupLogsDirectory(for backupRoot: URL) -> URL {
        backupRoot.appendingPathComponent(BackupExclusions.archiveFolderName, isDirectory: true)
            .appendingPathComponent(TransferLog.folderName, isDirectory: true)
    }

    /// Removes same-size overwrites whose backup copy is byte-identical to the session copy, correcting
    /// the backup's dates instead. Repairs (known checksum mismatches), the session database and any
    /// copy that can't be compared or re-dated are left to the normal verified copy.
    static func resolveIdenticalOverwrites(
        _ input: BackupSyncPlan,
        store: IndexStore?,
        audit: AuditLog?,
        shouldStop: () -> Bool,
        progress: (@Sendable (BackupSyncProgress) -> Void)?
    ) -> (plan: BackupSyncPlan, corrected: Int) {
        var plan = input
        plan.identicalOverwritesResolved = true
        let candidates = plan.copies.indices.filter { i in
            let c = plan.copies[i]
            return c.isOverwrite && !c.isRepair && !c.isSQLiteSessionDB && FileStamp.of(c.destinationURL)?.size == c.sourceSize
        }
        guard !candidates.isEmpty else { return (plan, 0) }

        let fm = FileManager.default
        let tolerance = max(plan.policy.mtimeTolerance, plan.volumeProfile.timestampTolerance)
        let totalBytes = candidates.reduce(UInt64(0)) { $0 &+ plan.copies[$1].sourceSize }
        var bytesDone: UInt64 = 0
        var resolved = Set<Int>()
        var manifest: [BackupManifestRecord] = []
        var frameRecords: [String: BackupHashRecord] = [:]
        var fileRecords: [String: BackupHashRecord] = [:]
        for (n, i) in candidates.enumerated() {
            let c = plan.copies[i]
            progress?(BackupSyncProgress(
                destinationID: plan.destination.id, volumeName: plan.destination.volumeName,
                phase: "Checking for unchanged files", filesDone: n, filesTotal: candidates.count,
                bytesDone: bytesDone, bytesTotal: totalBytes, currentFile: c.relativePath))
            bytesDone &+= c.sourceSize
            guard let before = FileStamp.of(c.sourceURL), before.size == c.sourceSize,
                  abs(before.mtime - c.sourceMtime) < 0.001,
                  let destinationBefore = FileStamp.of(c.destinationURL) else { continue }
            guard let same = contentsEqual(c.sourceURL, c.destinationURL, shouldStop: shouldStop) else {
                if shouldStop() { break }
                continue
            }
            // Either copy written to while it was compared (another tool still at work) gets the normal
            // verified copy instead: its bytes may no longer be the ones compared.
            guard same, FileStamp.of(c.sourceURL) == before, FileStamp.of(c.destinationURL) == destinationBefore else { continue }

            var dates: [FileAttributeKey: Any] = [.modificationDate: Date(timeIntervalSince1970: c.sourceMtime)]
            if let created = (try? fm.attributesOfItem(atPath: c.sourceURL.path))?[.creationDate] { dates[.creationDate] = created }
            guard (try? fm.setAttributes(dates, ofItemAtPath: c.destinationURL.path)) != nil,
                  let after = FileStamp.of(c.destinationURL), after.size == c.sourceSize,
                  abs(after.mtime - c.sourceMtime) <= tolerance else { continue }

            resolved.insert(i)
            let partial = BackupPlanner.partialURL(for: c.destinationURL)
            if fm.fileExists(atPath: partial.path) { try? fm.removeItem(at: partial) }
            store?.removeBackupPartial(destinationID: plan.destination.id, relativePath: c.relativePath)
            manifest.append(BackupManifestRecord(
                relativePath: c.relativePath, size: c.sourceSize, mtime: c.sourceMtime,
                xxh64: nil, primaryInode: c.sourceInode, frameKey: c.frameKey))
            let record = BackupHashRecord(primary: before, backup: after, at: Date(), matched: true)
            if c.isCR3, let fk = c.frameKey { frameRecords[fk] = record } else { fileRecords[c.relativePath] = record }
            audit?.append(.init(action: "backup-date-fix", source: c.sourceURL.path, destination: c.destinationURL.path,
                                frameKey: c.frameKey, note: "contents identical, only the dates differed", bytes: nil))
        }
        guard !resolved.isEmpty else { return (plan, 0) }
        store?.recordBackupManifest(destinationID: plan.destination.id, manifest)
        store?.recordBackupHashes(destinationID: plan.destination.id, frameRecords)
        store?.recordBackupFileChecks(destinationID: plan.destination.id, fileRecords)
        plan.copies = plan.copies.enumerated().filter { !resolved.contains($0.offset) }.map(\.element)
        plan.totalBytesToCopy = plan.copies.reduce(UInt64(0)) { $0 &+ $1.bytesRemaining }
        return (plan, resolved.count)
    }

    /// Byte-for-byte comparison of two files of equal size, stopping at the first difference.
    /// Nil if either can't be read or `shouldStop` returned true.
    static func contentsEqual(_ a: URL, _ b: URL, chunkSize: Int = 4 << 20, shouldStop: () -> Bool) -> Bool? {
        let fa = open(a.path, O_RDONLY), fb = open(b.path, O_RDONLY)
        defer { if fa >= 0 { close(fa) }; if fb >= 0 { close(fb) } }
        guard fa >= 0, fb >= 0 else { return nil }
        _ = fcntl(fa, F_NOCACHE, 1); _ = fcntl(fb, F_NOCACHE, 1)
        let ba = UnsafeMutableRawPointer.allocate(byteCount: chunkSize, alignment: 16384)
        let bb = UnsafeMutableRawPointer.allocate(byteCount: chunkSize, alignment: 16384)
        defer { ba.deallocate(); bb.deallocate() }
        var offset: off_t = 0
        while true {
            if shouldStop() { return nil }
            let ra = readFully(fa, ba, chunkSize, offset), rb = readFully(fb, bb, chunkSize, offset)
            guard ra >= 0, rb >= 0 else { return nil }
            if ra != rb || memcmp(ba, bb, ra) != 0 { return false }
            if ra == 0 { return true }
            offset += off_t(ra)
        }
    }

    private static func readFully(_ fd: Int32, _ buf: UnsafeMutableRawPointer, _ count: Int, _ offset: off_t) -> Int {
        var got = 0
        while got < count {
            let r = pread(fd, buf + got, count - got, offset + off_t(got))
            if r < 0 { if errno == EINTR { continue }; return -1 }
            if r == 0 { break }
            got += r
        }
        return got
    }

    /// Checksum record for a copy that was just verified and committed, taken from both files' current
    /// stamps (the commit's rename and attribute changes move the backup's ctime). Nil for the session
    /// database (copied through SQLite, so its bytes differ) or if the source changed since it was copied.
    static func verifiedCopyRecord(
        for item: BackupSyncPlan.CopyItem,
        expectedSourceStamp: FileStamp? = nil,
        xxh64: String? = nil,
        at: Date = Date()
    ) -> BackupHashRecord? {
        guard !item.isSQLiteSessionDB,
              let ps = FileStamp.of(item.sourceURL), ps.size == item.sourceSize, abs(ps.mtime - item.sourceMtime) < 0.001,
              let bs = FileStamp.of(item.destinationURL), bs.size == item.sourceSize else { return nil }
        if let expected = expectedSourceStamp,
           !(ps.size == expected.size && FileStamp.same(ps.mtime, expected.mtime) && FileStamp.same(ps.ctime, expected.ctime)) {
            return nil
        }
        return BackupHashRecord(primary: ps, backup: bs, at: at, matched: true, xxh64: xxh64)
    }

    // MARK: Path B — Small-File Cached Staging Copy

    private struct StagedSmallFile {
        var tmpURL: URL
        var hash: UInt64
        /// mtime of the source as of the read (nil for clones, whose metadata comes from the source).
        var sourceMtime: Double?
        var sourceStamp: FileStamp?
        var wasCloned: Bool
    }

    private enum SmallStageOutcome {
        case staged(StagedSmallFile)
        /// The source no longer matches the plan, or kept changing while being read.
        case changed
        case interrupted
    }

    static func mtimeSeconds(_ st: stat) -> Double {
        Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1_000_000_000
    }

    static func ctimeSeconds(_ st: stat) -> Double {
        Double(st.st_ctimespec.tv_sec) + Double(st.st_ctimespec.tv_nsec) / 1_000_000_000
    }

    static func stampOf(_ st: stat) -> FileStamp {
        FileStamp(size: UInt64(max(0, st.st_size)), mtime: mtimeSeconds(st), ctime: ctimeSeconds(st))
    }

    /// Rejects any destination whose existing parent directory resolves via a symlink outside `root`.
    static func ensureInsideRoot(_ destinationURL: URL, root: URL) throws {
        let resolvedRoot = root.standardizedFileURL.resolvingSymlinksInPath().path
        var dir = destinationURL.deletingLastPathComponent().standardizedFileURL
        let fm = FileManager.default
        while !fm.fileExists(atPath: dir.path) {
            let parent = dir.deletingLastPathComponent()
            if parent.path == dir.path { break }
            dir = parent
        }
        let resolvedDir = dir.resolvingSymlinksInPath().path
        guard resolvedDir == resolvedRoot || resolvedDir.hasPrefix(resolvedRoot + "/") else {
            throw ParityError.preflight("Destination path escapes backup folder via a symbolic link: \(destinationURL.lastPathComponent)")
        }
    }

    /// True when `st` still has the planned size and, if `mtime` is given, the planned modification
    /// time (1 s tolerance, matching the partial-checkpoint checks). A fresh copy only needs the size
    /// to match (it stamps the read-time mtime on the backup); resuming onto old bytes needs both.
    static func statMatchesPlan(_ st: stat, size: UInt64, mtime: Double? = nil) -> Bool {
        guard UInt64(max(0, st.st_size)) == size else { return false }
        if let mtime { return abs(mtimeSeconds(st) - mtime) <= 1.0 }
        return true
    }

    /// True when two stats of the same path show no change in size, mtime or ctime.
    static func sameFileState(_ a: stat, _ b: stat) -> Bool {
        a.st_size == b.st_size
            && a.st_mtimespec.tv_sec == b.st_mtimespec.tv_sec && a.st_mtimespec.tv_nsec == b.st_mtimespec.tv_nsec
            && a.st_ctimespec.tv_sec == b.st_ctimespec.tv_sec && a.st_ctimespec.tv_nsec == b.st_ctimespec.tv_nsec
    }

    /// Re-tags a ParityError raised while reading the primary so it is never classed as a backup disconnect.
    static func asSourceError(_ error: Error) -> Error {
        if let pe = error as? ParityError, case .io(let what, let code) = pe { return ParityError.sourceIO(what, code) }
        return error
    }

    private static func copySmallFileToStaging(
        item: BackupSyncPlan.CopyItem,
        allowClone: Bool,
        policy: BackupSyncPolicy,
        gate: ExecutionGate?,
        shouldStop: (@Sendable () -> Bool)?
    ) throws -> SmallStageOutcome {
        let tmpURL = item.destinationURL.deletingLastPathComponent()
            .appendingPathComponent(".\(item.destinationURL.lastPathComponent).\(UUID().uuidString.prefix(8)).parity-tmp")

        // Optional Path A: same-volume APFS CoW clone for small files.
        if allowClone {
            var before = stat()
            guard lstat(item.sourceURL.path, &before) == 0 else {
                throw ParityError.sourceIO("Stat \(item.sourceURL.lastPathComponent)", errno)
            }
            guard statMatchesPlan(before, size: item.sourceSize) else { return .changed }
            if PosixIOHints.tryClone(from: item.sourceURL.path, to: tmpURL.path) {
                let hash: UInt64
                do { hash = try XXHash64.hashFile(item.sourceURL, noCache: false) } catch {
                    unlink(tmpURL.path)
                    throw asSourceError(error)
                }
                // The clone and the hash are two separate reads of the source: only trust the pair if the
                // source didn't change across both. Otherwise drop the clone and take the read-once path
                // below, which has its own pre/post mutation check.
                var after = stat()
                if lstat(item.sourceURL.path, &after) == 0, sameFileState(before, after) {
                    return .staged(StagedSmallFile(tmpURL: tmpURL, hash: hash, sourceMtime: mtimeSeconds(before), sourceStamp: stampOf(before), wasCloned: true))
                }
                unlink(tmpURL.path)
            }
        }

        let maxAttempts = 1 + policy.maxTransientRetries
        var attempt = 0
        while attempt < maxAttempts {
            attempt += 1
            do {
                // Small files stay cached (no F_NOCACHE) to avoid synchronous unaligned writes.
                let srcFD = open(item.sourceURL.path, O_RDONLY | O_NOFOLLOW)
                guard srcFD >= 0 else { throw ParityError.sourceIO("Open \(item.sourceURL.lastPathComponent)", errno) }
                defer { close(srcFD) }

                var preStat = stat()
                guard fstat(srcFD, &preStat) == 0 else {
                    throw ParityError.sourceIO("Stat \(item.sourceURL.lastPathComponent)", errno)
                }
                // The file must still be the one that was planned: reading `sourceSize` bytes of a file
                // that has since grown would commit a silently truncated copy.
                guard statMatchesPlan(preStat, size: item.sourceSize) else { return .changed }

                let size = Int(item.sourceSize)
                var data = Data(count: size)
                var got = 0
                if size > 0 {
                    try data.withUnsafeMutableBytes { raw in
                        guard let base = raw.baseAddress else { return }
                        while got < size {
                            let r = pread(srcFD, base + got, size - got, off_t(got))
                            if r < 0 {
                                if errno == EINTR { continue }
                                throw ParityError.sourceIO("Read \(item.sourceURL.lastPathComponent)", errno)
                            }
                            if r == 0 { break }
                            got += r
                        }
                    }
                }

                var postStat = stat()
                guard fstat(srcFD, &postStat) == 0 else {
                    throw ParityError.sourceIO("Stat \(item.sourceURL.lastPathComponent)", errno)
                }
                let mutated = postStat.st_size != preStat.st_size
                    || postStat.st_mtimespec.tv_sec != preStat.st_mtimespec.tv_sec
                    || postStat.st_mtimespec.tv_nsec != preStat.st_mtimespec.tv_nsec
                    || postStat.st_ctimespec.tv_sec != preStat.st_ctimespec.tv_sec
                    || postStat.st_ctimespec.tv_nsec != preStat.st_ctimespec.tv_nsec
                    || got != size
                if mutated {
                    if attempt < maxAttempts { continue }
                    return .changed
                }

                let hash = XXHash64.hash(data)
                let outFD = open(tmpURL.path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, 0o600)
                guard outFD >= 0 else { throw ParityError.io("Create temp file for \(item.sourceURL.lastPathComponent)", errno) }

                do {
                    if size > 0 {
                        try data.withUnsafeBytes { raw in
                            guard let base = raw.baseAddress else { return }
                            var written = 0
                            while written < size {
                                let w = pwrite(outFD, base + written, size - written, off_t(written))
                                if w <= 0 {
                                    if w < 0 && errno == EINTR { continue }
                                    throw ParityError.io("Write \(item.sourceURL.lastPathComponent)", w < 0 ? errno : EIO)
                                }
                                written += w
                            }
                        }
                    }
                } catch {
                    close(outFD)
                    unlink(tmpURL.path)
                    throw error
                }
                close(outFD)
                return .staged(StagedSmallFile(tmpURL: tmpURL, hash: hash, sourceMtime: mtimeSeconds(preStat), sourceStamp: stampOf(preStat), wasCloned: false))
            } catch {
                unlink(tmpURL.path)
                if BackupIOErrors.isTransient(error) && attempt < maxAttempts {
                    let delay = 0.5 * pow(2.0, Double(attempt - 1)) + Double.random(in: 0...0.2)
                    let keepGoing = gate?.sleepInterruptible(delay) ?? {
                        Thread.sleep(forTimeInterval: delay)
                        return shouldStop?() != true
                    }()
                    if !keepGoing { return .interrupted }
                    continue
                }
                throw error
            }
        }
        return .changed
    }

    // MARK: Path C — Large-File AlignedSlabPool Two-Mode Resumable Staging

    private enum ResumeMode {
        case fresh
        case cleanZeroReread
        case strideRecovered
    }

    private enum StageOutcome {
        case staged(tmpURL: URL, expectedHash: UInt64, copiedBytes: UInt64, resumeMode: ResumeMode, sourceMtime: Double, sourceStamp: FileStamp)
        case interrupted(bytesCopied: UInt64)
        case sourceChangedMidCopy
    }

    private static let tailBoundarySize = 65_536

    private static func hashTailBoundary(of url: URL, endingAt endOffset: UInt64) -> String? {
        guard endOffset > 0 else { return nil }
        let len = Int(min(UInt64(tailBoundarySize), endOffset))
        let start = endOffset - UInt64(len)
        guard let reader = try? FileReader(url: url, noCache: true),
              let slice = try? reader.read(at: start, count: len),
              slice.count == len else { return nil }
        return XXHash64.hash(slice).hex16
    }

    private static func streamLargeFileToStaging(
        item: BackupSyncPlan.CopyItem,
        destinationID: String,
        policy: BackupSyncPolicy,
        tuning: IoTuningProfile,
        slabPool: AlignedSlabPool,
        store: IndexStore?,
        gate: ExecutionGate?,
        shouldStop: (@Sendable () -> Bool)?,
        writeSpeed: WriteSpeedRecorder?,
        onChunkBytes: (UInt64) -> Void
    ) throws -> StageOutcome {
        let fm = FileManager.default
        let useResumable = item.sourceSize >= policy.resumableThresholdBytes
        let tmpURL: URL = useResumable
            ? BackupPlanner.partialURL(for: item.destinationURL)
            : item.destinationURL.deletingLastPathComponent()
                .appendingPathComponent(".\(item.destinationURL.lastPathComponent).\(UUID().uuidString.prefix(8)).parity-tmp")

        var hasher = XXHash64()
        var resumeOffset: UInt64 = 0
        var resumeMode: ResumeMode = .fresh
        let strideSize = policy.strideBytes

        // Open source file (`O_NOFOLLOW`) with adaptive F_NOCACHE + F_RDAHEAD.
        func openSource() throws -> Int32 {
            let fd = open(item.sourceURL.path, O_RDONLY | O_NOFOLLOW)
            guard fd >= 0 else { throw ParityError.sourceIO("Open \(item.sourceURL.lastPathComponent)", errno) }
            if tuning.largeFileUncached { _ = fcntl(fd, F_NOCACHE, 1) }
            if tuning.useReadAhead { _ = fcntl(fd, F_RDAHEAD, 1) }
            return fd
        }

        func openStaging(existing: Bool) throws -> Int32 {
            let flags: Int32 = existing ? (O_RDWR | O_NOFOLLOW) : (O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW)
            let fd = open(tmpURL.path, flags, 0o600)
            guard fd >= 0 else { throw ParityError.io("Create temp file for \(item.sourceURL.lastPathComponent)", errno) }
            // Set F_NOCACHE on local large writes so multi-GB backups don't evict Capture One from RAM cache;
            // keep SMB/NFS cached so macOS smbfs coalesces writes cleanly.
            if tuning.largeFileUncached { _ = fcntl(fd, F_NOCACHE, 1) }
            return fd
        }

        // Stat the source through the descriptor we will read, BEFORE negotiating any resume: old bytes
        // on disk may only be resumed onto when the source is still the file they were copied from.
        var srcFD = try openSource()
        defer { if srcFD >= 0 { close(srcFD) } }

        var preStat = stat()
        guard fstat(srcFD, &preStat) == 0 else {
            throw ParityError.sourceIO("Stat \(item.sourceURL.lastPathComponent)", errno)
        }
        let readMtime = mtimeSeconds(preStat)
        let readCtime = ctimeSeconds(preStat)
        let readStamp = stampOf(preStat)
        guard statMatchesPlan(preStat, size: item.sourceSize) else {
            // Size changed since planning: copying `sourceSize` bytes would truncate or fail. Retry next pass.
            if useResumable {
                try? fm.removeItem(at: tmpURL)
                store?.removeBackupPartial(destinationID: destinationID, relativePath: item.relativePath)
            }
            return .sourceChangedMidCopy
        }

        // Two-mode crash-safe resume negotiation:
        // Mode 1 (clean_flush == true): validate final 64 KiB boundary + restore serialized XXHash64 state (zero re-read).
        // Mode 2 (unclean crash / power loss): stream-verify 64 MiB strides from offset 0 and truncate to last valid stride.
        // Every mode requires the saved checkpoint's source size/mtime/ctime to match the current source: stride digests
        // only prove the partial still holds what was written, not that it came from today's version of the file.
        if useResumable, fm.fileExists(atPath: tmpURL.path) {
            let diskSize = (try? fm.attributesOfItem(atPath: tmpURL.path)[.size] as? UInt64) ?? 0
            let saved = store?.backupPartials(destinationID: destinationID)[item.relativePath]
            // Checkpoints record the mtime and ctime read from the source descriptor, so compare against this
            // descriptor's stat to catch quick same-size same-mtime rewrites before resuming.
            let savedMatchesSource = saved.map { rec in
                guard rec.sourceSize == item.sourceSize, abs(rec.sourceMtime - readMtime) <= 0.001 else { return false }
                if let savedCtime = rec.sourceCtime {
                    return FileStamp.same(savedCtime, readCtime)
                }
                return true
            } == true
            let strides = savedMatchesSource
                ? (store?.backupStrides(destinationID: destinationID, relativePath: item.relativePath) ?? [])
                : []

            var resumed = false
            // Mode 1: Clean pause zero-reread resume
            if savedMatchesSource, let saved,
               saved.cleanFlush,
               saved.sourceSize == item.sourceSize,
               abs(saved.sourceMtime - item.sourceMtime) <= 1.0,
               saved.bytesWritten > 0, saved.bytesWritten < item.sourceSize,
               diskSize >= saved.bytesWritten,
               let stateBlob = saved.hashState,
               let restoredHasher = XXHash64(serializedState: stateBlob),
               let expectedTail = saved.tailXXH64,
               let actualTail = hashTailBoundary(of: tmpURL, endingAt: saved.bytesWritten),
               actualTail == expectedTail {
                hasher = restoredHasher
                resumeOffset = saved.bytesWritten
                resumeMode = .cleanZeroReread
                resumed = true
            }

            // Mode 2: Unclean crash / power loss stride-by-stride recovery from offset 0
            if !resumed && !strides.isEmpty && diskSize > 0 {
                if let reader = try? FileReader(url: tmpURL, noCache: true, readAhead: tuning.useReadAhead) {
                    var streamHash = XXHash64()
                    var validOffset: UInt64 = 0
                    let bufChunk = slabPool.slabBytes
                    for s in strides {
                        guard s.strideOffset == validOffset,
                              s.strideLength > 0,
                              s.strideOffset <= diskSize,
                              s.strideLength <= diskSize - s.strideOffset,
                              s.strideOffset <= item.sourceSize,
                              s.strideLength <= item.sourceSize - s.strideOffset else { break }
                        var strideHash = XXHash64()
                        var trialMainHash = streamHash
                        var pos: UInt64 = 0
                        var readOK = true
                        while pos < s.strideLength {
                            let n = Int(min(UInt64(bufChunk), s.strideLength - pos))
                            guard let data = try? reader.read(at: s.strideOffset + pos, count: n), data.count == n else {
                                readOK = false
                                break
                            }
                            strideHash.update(data)
                            trialMainHash.update(data)
                            pos &+= UInt64(n)
                        }
                        guard readOK && strideHash.digest().hex16 == s.xxh64 else { break }
                        streamHash = trialMainHash
                        validOffset = s.strideOffset &+ s.strideLength
                    }
                    if validOffset > 0 {
                        hasher = streamHash
                        resumeOffset = validOffset
                        resumeMode = .strideRecovered
                        resumed = true
                    }
                }
            }

            // Mode 3: Legacy unclean checkpoint without strides (full prefix verification)
            if !resumed, savedMatchesSource, let saved,
               saved.sourceSize == item.sourceSize,
               abs(saved.sourceMtime - item.sourceMtime) <= 1.0,
               saved.bytesWritten > 0, saved.bytesWritten < item.sourceSize,
               diskSize == saved.bytesWritten,
               let reader = try? FileReader(url: tmpURL, noCache: true, readAhead: tuning.useReadAhead) {
                var checkHash = XXHash64()
                var ok = true
                do { try reader.stream(chunkSize: slabPool.slabBytes) { checkHash.update($0) } } catch { ok = false }
                if ok && checkHash.digest().hex16 == saved.prefixXXH64 {
                    hasher = checkHash
                    resumeOffset = saved.bytesWritten
                    resumeMode = .strideRecovered
                    resumed = true
                }
            }

            if !resumed {
                try? fm.removeItem(at: tmpURL)
                store?.removeBackupPartial(destinationID: destinationID, relativePath: item.relativePath)
            }
        }

        if useResumable && resumeOffset == 0 {
            // Fresh resumable transfer: drop strides from any earlier attempt and record which version of
            // the source the new strides will describe, so crash recovery can refuse a changed source.
            store?.removeBackupPartial(destinationID: destinationID, relativePath: item.relativePath)
            store?.recordBackupPartial(destinationID: destinationID, BackupPartialRecord(
                relativePath: item.relativePath,
                sourceSize: item.sourceSize,
                sourceMtime: readMtime,
                sourceCtime: readCtime,
                bytesWritten: 0,
                prefixXXH64: "",
                cleanFlush: false,
                hashState: nil,
                tailXXH64: nil
            ))
        }

        var outFD = try openStaging(existing: resumeOffset > 0)
        if resumeOffset > 0 {
            guard ftruncate(outFD, off_t(resumeOffset)) == 0 else {
                let err = errno
                close(outFD); outFD = -1
                throw ParityError.io("Truncate partial file", err)
            }
        } else if tuning.usePreallocate && item.sourceSize > 0 {
            do {
                try PosixIOHints.preallocate(fd: outFD, byteCount: item.sourceSize)
            } catch {
                close(outFD); outFD = -1
                unlink(tmpURL.path)
                throw error
            }
        }

        let chunkSize = slabPool.slabBytes

        var offset = resumeOffset
        var copiedThisPass: UInt64 = 0
        var interrupted = false
        var pauseFlushed = true

        // Hash and stride state describing exactly the bytes written so far. The reader advances its
        // own copy and hands a snapshot over with each chunk; the writer adopts it once that chunk is on
        // the drive, so a pause, stop or error always records state that matches the partial file.
        var readState = LargeReadState(
            hasher: hasher,
            strideIndex: Int(offset / strideSize),
            strideStart: UInt64(Int(offset / strideSize)) * strideSize,
            strideProgress: offset - UInt64(Int(offset / strideSize)) * strideSize,
            strideHasher: XXHash64(),
            strideAligned: (offset % strideSize) == 0
        )

        var tailWindow = Data()
        tailWindow.reserveCapacity(tailBoundarySize)

        var sourceMutatedDuringPause = false
        do {
            while offset < item.sourceSize {
                // No reader is running here, so the idle release may close both descriptors.
                if let gate {
                    let keepGoing = gate.waitIfPaused(idleReleaseDelay: 5.0) {
                        if outFD >= 0 {
                            pauseFlushed = (try? PosixIOHints.flushDescriptor(outFD, strict: false)) != nil
                            close(outFD); outFD = -1
                        }
                        if srcFD >= 0 {
                            close(srcFD); srcFD = -1
                        }
                    }
                    if !keepGoing {
                        interrupted = true
                        break
                    }
                    if srcFD < 0 {
                        srcFD = try openSource()
                        var reopenedStat = stat()
                        if fstat(srcFD, &reopenedStat) != 0 || !sameFileState(preStat, reopenedStat) {
                            sourceMutatedDuringPause = true
                            break
                        }
                    }
                    if outFD < 0 { outFD = try openStaging(existing: true) }
                }
                if shouldStop?() == true {
                    interrupted = true
                    break
                }

                // One burst: a reader thread reads and hashes ahead into the slab ring while this thread
                // writes, so the source read and the hashing overlap the destination write. A pause or stop
                // ends the burst at the next chunk boundary; chunks read ahead are dropped and re-read later.
                let burst = LargeReadBurst(
                    fd: srcFD, from: offset, size: item.sourceSize, chunkSize: chunkSize,
                    state: readState, strideSize: useResumable ? strideSize : 0,
                    relativePath: item.relativePath, readAhead: tuning.useReadAhead,
                    pool: slabPool, sourceName: item.sourceURL.lastPathComponent
                )
                burst.start()
                var writeError: Error?
                var stopWriting = false
                while let chunk = burst.next() {
                    defer { chunk.slab.release() }
                    // After an error, pause or stop, chunks already read ahead are dropped unwritten; the
                    // next burst re-reads them from `offset`, which still matches the partial file.
                    if writeError != nil || stopWriting { continue }
                    let buf = chunk.slab.pointer
                    let got = chunk.count
                    var written = 0
                    let writeStart = WriteSpeedRecorder.now()
                    while written < got {
                        let w = pwrite(outFD, buf + written, got - written, off_t(offset) + off_t(written))
                        if w <= 0 {
                            if w < 0 && errno == EINTR { continue }
                            writeError = ParityError.io("Write \(item.sourceURL.lastPathComponent)", w < 0 ? errno : EIO)
                            break
                        }
                        written += w
                    }
                    if writeError != nil { burst.requestStop(); continue }
                    writeSpeed?.add(bytes: written, since: writeStart)

                    // Stride checkpoints are recorded only once their bytes are written.
                    for stride in chunk.strides {
                        store?.recordBackupStride(destinationID: destinationID, stride)
                    }
                    if got >= tailBoundarySize {
                        tailWindow = Data(bytes: buf + (got - tailBoundarySize), count: tailBoundarySize)
                    } else {
                        tailWindow.append(Data(bytes: buf, count: got))
                        if tailWindow.count > tailBoundarySize {
                            tailWindow.removeFirst(tailWindow.count - tailBoundarySize)
                        }
                    }
                    readState = chunk.stateAfter
                    hasher = readState.hasher
                    offset &+= UInt64(got)
                    copiedThisPass &+= UInt64(got)
                    onChunkBytes(UInt64(got))

                    if gate?.state ?? .running != .running || shouldStop?() == true {
                        stopWriting = true
                        burst.requestStop()
                    }
                }
                burst.join()
                if let writeError { throw writeError }
                if let readError = burst.readError { throw readError }
                if burst.reachedEOF { break }
                if burst.poolClosed {
                    interrupted = true
                    break
                }
            }

            if outFD >= 0 {
                // A finished file isn't flushed here: `verifyAndCommit` issues the F_BARRIERFSYNC that orders
                // these writes before the read-back and the rename, on the verifier thread, so this thread can
                // start the next file while the drive drains. (Phase 4 still fsyncs touched directories with
                // F_FULLFSYNC.) A paused file is flushed now, because its checkpoint below claims a clean flush.
                if interrupted {
                    pauseFlushed = (try? PosixIOHints.flushDescriptor(outFD, strict: false)) != nil
                }
                close(outFD); outFD = -1
            }
        } catch {
            if outFD >= 0 { close(outFD); outFD = -1 }
            if useResumable && offset > 0 && offset < item.sourceSize {
                store?.recordBackupPartial(destinationID: destinationID, BackupPartialRecord(
                    relativePath: item.relativePath,
                    sourceSize: item.sourceSize,
                    sourceMtime: readMtime,
                    sourceCtime: readCtime,
                    bytesWritten: offset,
                    prefixXXH64: hasher.digest().hex16,
                    cleanFlush: false,
                    hashState: nil,
                    tailXXH64: nil
                ))
            } else {
                unlink(tmpURL.path)
                if useResumable { store?.removeBackupPartial(destinationID: destinationID, relativePath: item.relativePath) }
            }
            throw error
        }

        if sourceMutatedDuringPause {
            unlink(tmpURL.path)
            if useResumable { store?.removeBackupPartial(destinationID: destinationID, relativePath: item.relativePath) }
            return .sourceChangedMidCopy
        }

        if interrupted {
            var pauseStat = stat()
            let stillSame = srcFD < 0 || (fstat(srcFD, &pauseStat) == 0 && sameFileState(preStat, pauseStat))
            if stillSame && useResumable && offset > 0 && offset < item.sourceSize {
                let tailDigest: String?
                if tailWindow.count == Int(min(UInt64(tailBoundarySize), offset)) {
                    tailDigest = XXHash64.hash(tailWindow).hex16
                } else {
                    tailDigest = hashTailBoundary(of: tmpURL, endingAt: offset)
                }
                store?.recordBackupPartial(destinationID: destinationID, BackupPartialRecord(
                    relativePath: item.relativePath,
                    sourceSize: item.sourceSize,
                    sourceMtime: readMtime,
                    sourceCtime: readCtime,
                    bytesWritten: offset,
                    prefixXXH64: hasher.digest().hex16,
                    cleanFlush: pauseFlushed,
                    hashState: hasher.serializeState(),
                    tailXXH64: tailDigest
                ))
            } else {
                unlink(tmpURL.path)
                if useResumable { store?.removeBackupPartial(destinationID: destinationID, relativePath: item.relativePath) }
            }
            return .interrupted(bytesCopied: copiedThisPass)
        }

        // Verify source did not mutate (size, mtime, or ctime) while we were reading it.
        var postStat = stat()
        guard srcFD >= 0 && fstat(srcFD, &postStat) == 0 else {
            unlink(tmpURL.path)
            throw ParityError.sourceIO("Stat \(item.sourceURL.lastPathComponent)", errno)
        }
        let mutated = postStat.st_size != preStat.st_size
            || postStat.st_mtimespec.tv_sec != preStat.st_mtimespec.tv_sec
            || postStat.st_mtimespec.tv_nsec != preStat.st_mtimespec.tv_nsec
            || postStat.st_ctimespec.tv_sec != preStat.st_ctimespec.tv_sec
            || postStat.st_ctimespec.tv_nsec != preStat.st_ctimespec.tv_nsec
            || UInt64(postStat.st_size) != item.sourceSize
            || offset != item.sourceSize
        if mutated {
            unlink(tmpURL.path)
            store?.removeBackupPartial(destinationID: destinationID, relativePath: item.relativePath)
            return .sourceChangedMidCopy
        }

        return .staged(
            tmpURL: tmpURL,
            expectedHash: hasher.digest(),
            copiedBytes: copiedThisPass,
            resumeMode: resumeMode,
            sourceMtime: readMtime,
            sourceStamp: readStamp
        )
    }

    // MARK: Live-safe SQLite Online Backup for `.cosessiondb`

    private struct SQLiteBackupOutcome {
        var completed: Bool
        var datesPreserved: Bool
        var metadataDegraded: Bool
    }

    private static func copySQLiteSessionDB(
        from sourceURL: URL,
        to destinationURL: URL,
        profile: BackupVolumeProfile,
        overrideMtime: Double,
        historyDirectory: URL? = nil,
        historyKeep: Int = 0,
        gate: ExecutionGate?,
        shouldStop: (@Sendable () -> Bool)?
    ) throws -> SQLiteBackupOutcome {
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
            throw ParityError.sourceIO("Open Capture One session database", EIO)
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
        var busyRetries = 0
        let maxBusyRetries = 400 // ~10 s cap on persistent SQLITE_BUSY / SQLITE_LOCKED
        while true {
            if let gate, !gate.waitIfPaused() {
                sqlite3_backup_finish(backup)
                return SQLiteBackupOutcome(completed: false, datesPreserved: true, metadataDegraded: false)
            }
            if shouldStop?() == true {
                sqlite3_backup_finish(backup)
                return SQLiteBackupOutcome(completed: false, datesPreserved: true, metadataDegraded: false)
            }
            let rc = sqlite3_backup_step(backup, 256)
            if rc == SQLITE_DONE {
                finished = true
                break
            }
            if rc == SQLITE_OK {
                busyRetries = 0
                continue
            }
            if rc == SQLITE_BUSY || rc == SQLITE_LOCKED {
                busyRetries += 1
                if busyRetries > maxBusyRetries {
                    sqlite3_backup_finish(backup)
                    throw ParityError.unsupported("Session database stayed locked for too long (SQLite code \(rc))")
                }
                usleep(25_000)
                continue
            }
            sqlite3_backup_finish(backup)
            throw ParityError.unsupported("Backup session database failed (SQLite code \(rc))")
        }

        let finishRC = sqlite3_backup_finish(backup)
        guard finished && finishRC == SQLITE_OK else {
            throw ParityError.unsupported("Finalize backup session database failed (SQLite code \(finishRC))")
        }

        // Ensure WAL is not left on the temp DB before closing and applying metadata.
        sqlite3_exec(dst, "PRAGMA journal_mode=DELETE;", nil, nil, nil)

        // Never replace the backup with a database SQLite itself reports as damaged: a corrupted primary
        // session must not overwrite the last good copy. (`backup_step` copies pages without checking them.)
        var problems: [String] = []
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(dst, "PRAGMA quick_check(5);", -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let t = sqlite3_column_text(stmt, 0) { problems.append(String(cString: t)) }
            }
        } else {
            problems.append(sqlite3_errmsg(dst).map { String(cString: $0) } ?? "quick_check could not run")
        }
        sqlite3_finalize(stmt)
        sqlite3_close(dst)
        dstDB = nil
        guard problems == ["ok"] else {
            throw ParityError.verification("Session database failed SQLite integrity check; previous backup kept (\(problems.prefix(2).joined(separator: "; ")))")
        }

        let deferredMeta = AttributePreserver.applyBeforeCommit(
            from: sourceURL,
            to: tmpURL,
            profile: profile,
            overrideMtime: overrideMtime
        )

        // Flush the staged SQLite database before replacing the live backup copy.
        let flushFD = open(tmpURL.path, O_RDONLY | O_NOFOLLOW)
        if flushFD >= 0 {
            defer { close(flushFD) }
            try PosixIOHints.flushDescriptor(flushFD, strict: false)
        }

        // Keep the version being replaced (with any sidecars) in a bounded history so a bad edit or a
        // corruption quick_check can't see still leaves an earlier database to go back to.
        let fm = FileManager.default
        var archivedDB: URL?
        if fm.fileExists(atPath: destinationURL.path) {
            var existingStat = stat()
            if lstat(destinationURL.path, &existingStat) == 0 && (existingStat.st_flags & UInt32(UF_IMMUTABLE | UF_APPEND)) != 0 {
                _ = chflags(destinationURL.path, existingStat.st_flags & ~UInt32(UF_IMMUTABLE | UF_APPEND))
            }
            if let historyDirectory, historyKeep > 0 {
                try fm.createDirectory(at: historyDirectory, withIntermediateDirectories: true)
                let stem = destinationURL.deletingPathExtension().lastPathComponent
                let ext = destinationURL.pathExtension
                let target = uniqueArchiveURL(base: historyDirectory.appendingPathComponent("\(stem) \(archiveTimestamp(Date())).\(ext)"))
                try fm.moveItem(at: destinationURL, to: target)
                archivedDB = target
                for suffix in ["-wal", "-shm", "-journal"] where fm.fileExists(atPath: destinationURL.path + suffix) {
                    try? fm.moveItem(atPath: destinationURL.path + suffix, toPath: target.path + suffix)
                }
                pruneSessionDatabaseHistory(in: historyDirectory, stem: stem, ext: ext, keep: historyKeep)
            }
        }

        guard rename(tmpURL.path, destinationURL.path) == 0 else {
            let err = errno
            if let archivedDB, fm.fileExists(atPath: archivedDB.path), !fm.fileExists(atPath: destinationURL.path) {
                try? fm.moveItem(at: archivedDB, to: destinationURL)
            }
            throw ParityError.io("Commit session database", err)
        }
        let postCommitDegraded = AttributePreserver.applyAfterCommit(to: destinationURL, deferred: deferredMeta)
        // Remove any stale WAL/SHM sidecars on the backup so Capture One never mixes old WAL pages with the fresh DB.
        unlink(destinationURL.path + "-wal")
        unlink(destinationURL.path + "-shm")
        unlink(destinationURL.path + "-journal")
        return SQLiteBackupOutcome(
            completed: true,
            datesPreserved: deferredMeta.datesPreserved,
            metadataDegraded: deferredMeta.metadataDegraded || postCommitDegraded
        )
    }

    /// Keeps the newest `keep` history copies of one database (timestamps sort chronologically by name).
    private static func pruneSessionDatabaseHistory(in dir: URL, stem: String, ext: String, keep: Int) {
        let fm = FileManager.default
        let prefix = stem + " "
        let suffix = "." + ext
        guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return }
        // Only this database's own copies: "<stem> yyyy-MM-dd_HHmmss[-n].<ext>" (not "<stem> 2 …").
        // Newest first by (timestamp, collision counter) — plain string order would put "-1" before "".
        let versions: [(name: String, stamp: String, n: Int)] = names.compactMap { name in
            guard name.hasPrefix(prefix), name.hasSuffix(suffix), name.count > prefix.count + suffix.count else { return nil }
            let middle = String(name.dropFirst(prefix.count).dropLast(suffix.count))
            guard middle.range(of: #"^\d{4}-\d{2}-\d{2}_\d{6}(-\d+)?$"#, options: .regularExpression) != nil else { return nil }
            let stamp = String(middle.prefix(17))
            let n = middle.count > 17 ? Int(middle.dropFirst(18)) ?? 0 : 0
            return (name, stamp, n)
        }
        .sorted { ($0.stamp, $0.n) > ($1.stamp, $1.n) }
        for old in versions.dropFirst(keep).map(\.name) {
            let path = dir.appendingPathComponent(old).path
            for p in [path, path + "-wal", path + "-shm", path + "-journal"] { unlink(p) }
        }
    }

    private static func effectiveWalMtime(for dbURL: URL) -> Double {
        if let attrs = try? FileManager.default.attributesOfItem(atPath: dbURL.path + "-wal"),
           let d = attrs[.modificationDate] as? Date {
            return d.timeIntervalSince1970
        }
        return 0
    }

    // MARK: Archive Naming & Empty Directory Cleanup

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
        let primaryTopLevelNames = Set(((try? fm.contentsOfDirectory(atPath: primaryRoot.path)) ?? []).map { $0.lowercased() })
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
                || BackupExclusions.isThirdPartyBackupArtifact(relativeComponents: relParts, primaryTopLevelNames: primaryTopLevelNames) {
                e.skipDescendants()
                continue
            }
            dirs.append((url, relParts.joined(separator: "/"), relParts.count))
        }

        // Deepest first so nested empty trees collapse cleanly. Uses atomic `rmdir(2)` instead of
        // recursive `removeItem` so a file created concurrently in the directory can never be deleted.
        for d in dirs.sorted(by: { $0.depth > $1.depth }) {
            let primaryCounterpart = primaryRoot.appendingPathComponent(d.relPath)
            guard !fm.fileExists(atPath: primaryCounterpart.path) else { continue }
            _ = rmdir(d.url.path)
        }
    }
}
