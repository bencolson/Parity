import Foundation

/// How Parity interacts with a configured backup destination.
public enum BackupSyncMode: String, Codable, Sendable, Hashable {
    /// Read-only integrity & checksum verification (default for newly added destinations).
    case verifyOnly
    /// Strict one-way sync from the primary session to the backup destination.
    case sync
}

/// Whether a backup destination acts as an archiving safety backup or a clean client deliverable drive.
public enum BackupRole: String, Codable, Sendable, Hashable {
    /// Standard backup drive: keeps archive history in `_Parity`, obeys app-wide settings.
    case regular
    /// Clean master image ready to hand over to a client: no `_Parity` archive or logs on the drive,
    /// Capture One previews and caches included, and session `Trash` excluded.
    case client
}

/// A user-configured external backup copy of a Capture One session.
public struct BackupDestination: Codable, Sendable, Hashable, Identifiable {
    public var id: String { "\(primarySessionID)|\(backupURL.path)" }
    public var primarySessionID: String
    public var backupURL: URL
    public var volumeName: String
    /// Volume UUID captured when the backup was configured, used to guard against swapped drives
    /// that happen to share the same volume name.
    public var volumeUUID: String?
    /// Whether Parity only verifies this backup or actively continues syncing changes to it.
    public var syncMode: BackupSyncMode
    /// Regular archiving backup or clean deliverable client drive (decodes as `.regular` for existing setups).
    public var role: BackupRole

    public var isClientDrive: Bool { role == .client }

    public init(primarySessionID: String, backupURL: URL, volumeName: String,
                volumeUUID: String? = nil, syncMode: BackupSyncMode = .verifyOnly,
                role: BackupRole = .regular) {
        self.primarySessionID = primarySessionID
        self.backupURL = backupURL.standardizedFileURL
        self.volumeName = volumeName
        self.volumeUUID = volumeUUID
        self.syncMode = syncMode
        self.role = role
    }

    private enum CodingKeys: String, CodingKey {
        case primarySessionID, backupURL, volumeName, volumeUUID, syncMode, role
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        primarySessionID = try c.decode(String.self, forKey: .primarySessionID)
        backupURL = try c.decode(URL.self, forKey: .backupURL).standardizedFileURL
        volumeName = try c.decode(String.self, forKey: .volumeName)
        volumeUUID = try c.decodeIfPresent(String.self, forKey: .volumeUUID)
        syncMode = try c.decodeIfPresent(BackupSyncMode.self, forKey: .syncMode) ?? .verifyOnly
        role = try c.decodeIfPresent(BackupRole.self, forKey: .role) ?? .regular
    }
}

extension Array where Element == BackupDestination {
    /// Drops later entries that share an `id` (same primary session and backup path), e.g. after a drive
    /// was renamed and the same backup was added again under its new volume name.
    public func uniquedByID() -> [BackupDestination] {
        var seen = Set<String>()
        return filter { seen.insert($0.id).inserted }
    }
}

extension BackupStatus {
    /// Resolves the live sync mode from current configured destinations rather than the status snapshot.
    public func liveSyncMode(in destinations: [BackupDestination]) -> BackupSyncMode {
        destinations.first(where: { $0.id == destination.id })?.syncMode ?? destination.syncMode
    }

    /// Resolves the live role from current configured destinations rather than the status snapshot.
    public func liveRole(in destinations: [BackupDestination]) -> BackupRole {
        destinations.first(where: { $0.id == destination.id })?.role ?? destination.role
    }
}

extension Array where Element == BackupStatus {
    /// Reconciles each status snapshot's `destination` with the latest user-configured destination
    /// matching its `id`, dropping any destinations that were removed while a refresh was in flight.
    public func applyingLiveDestinations(_ destinations: [BackupDestination]) -> [BackupStatus] {
        let liveByID = Dictionary(destinations.map { ($0.id, $0) }, uniquingKeysWith: { _, b in b })
        return compactMap { status in
            guard let live = liveByID[status.destination.id] else { return nil }
            guard live != status.destination else { return status }
            var copy = status
            copy.destination = live
            return copy
        }
    }

    /// Inserts or replaces an immediate `isChecking` placeholder for a newly added destination
    /// so it appears in the menu before the background scan finishes.
    public func insertingCheckingPlaceholder(
        _ placeholder: BackupStatus,
        replacing replacedID: String? = nil
    ) -> [BackupStatus] {
        var out = self
        if let replacedID, let idx = out.firstIndex(where: { $0.destination.id == replacedID }) {
            out[idx] = placeholder
            return out
        }
        if let idx = out.firstIndex(where: { $0.destination.id == placeholder.destination.id }) {
            out[idx] = placeholder
        } else {
            out.append(placeholder)
        }
        return out
    }

    /// Merges a completed background refresh with the live active destinations, dropping destinations
    /// removed mid-refresh and keeping `isChecking` placeholders for destinations added mid-refresh.
    public func mergingRefresh(
        _ refreshed: [BackupStatus],
        activeDestinations: [BackupDestination]
    ) -> [BackupStatus] {
        let liveByID = Dictionary(activeDestinations.map { ($0.id, $0) }, uniquingKeysWith: { _, b in b })
        var out = refreshed.applyingLiveDestinations(activeDestinations)
        var seen = Set(out.map(\.destination.id))
        for existing in self where existing.isChecking && !seen.contains(existing.destination.id) {
            if let live = liveByID[existing.destination.id] {
                var copy = existing
                copy.destination = live
                out.append(copy)
                seen.insert(live.id)
            }
        }
        return out
    }
}

/// Presets, scheduling, and formatting for the idle pause before automatic backups and checksums start.
public enum BackupIdleDelay {
    public static let defaultSeconds: TimeInterval = 120
    public static let presets: [TimeInterval] = [15, 30, 60, 120, 300]

    public static func clamped(_ seconds: TimeInterval) -> TimeInterval {
        guard seconds.isFinite, seconds > 0 else { return defaultSeconds }
        return max(1, seconds)
    }

    /// Returns the exact date when idle backup work becomes due, or `nil` if it is already due at `now`.
    public static func nextFireDate(lastActivity: Date, delay: TimeInterval, now: Date) -> Date? {
        let effective = clamped(delay)
        let deadline = lastActivity.addingTimeInterval(effective)
        return now >= deadline ? nil : deadline
    }

    /// Human-readable label for Settings picker rows and footer copy ("15 seconds", "1 minute", "2 minutes").
    public static func formatted(_ seconds: TimeInterval) -> String {
        let total = max(1, Int(seconds.rounded()))
        if total < 60 {
            return total == 1 ? "1 second" : "\(total) seconds"
        }
        if total % 60 == 0 {
            let mins = total / 60
            return mins == 1 ? "1 minute" : "\(mins) minutes"
        }
        let mins = total / 60
        let rem = total % 60
        let mStr = mins == 1 ? "1 minute" : "\(mins) minutes"
        let sStr = rem == 1 ? "1 second" : "\(rem) seconds"
        return "\(mStr) \(sStr)"
    }
}

/// How a backup sync pass was triggered and how it reacts to ongoing shooting activity.
public enum BackupRunMode: Sendable, Hashable {
    /// Started explicitly by the user ("Back Up Now" / Trial Sync). Never cancelled by new frames.
    case manual
    /// Automatic normal-speed pass started after shooting paused for `idleDelay`. Pauses if shooting resumes.
    case autoIdle
    /// Automatic throttled background pass started after `maxWaitWithoutBackup` (10 minutes) of
    /// non-stop shooting. Never cancelled by new frames; lifts its throttle if shooting pauses.
    case autoBackgroundThrottled
}

/// Pure, clock-injectable scheduler that balances normal idle-pause backups with a 10-minute
/// upper bound that starts a throttled background pass during non-stop shooting.
public struct BackgroundBackupSchedule: Sendable, Hashable {
    /// Maximum time shooting can continue without a completed backup pass before a slow background
    /// copy starts automatically (10 minutes).
    public static let defaultMaxWaitSeconds: TimeInterval = 10 * 60

    public var idleDelay: TimeInterval
    public var maxWaitWithoutBackup: TimeInterval
    /// When the current continuous streak of unbacked-up shooting started (nil when caught up).
    public private(set) var activityStreakStart: Date?
    /// Most recent frame activity timestamp.
    public private(set) var lastFrameActivity: Date
    /// When the most recent backup pass completed.
    public private(set) var lastCompletedBackupAt: Date?

    public enum Decision: Sendable, Equatable {
        /// Neither idle delay nor the 10-minute cap has elapsed yet; wake up at `until`.
        case wait(until: Date)
        /// Shooting has paused for `idleDelay`: run (or upgrade to) a normal-speed backup.
        case startIdleNormal
        /// Shooting has continued for at least `maxWaitWithoutBackup` without a completed pass:
        /// start a throttled background copy that new frames won't cancel.
        case startBackgroundThrottled
    }

    public init(
        idleDelay: TimeInterval = BackupIdleDelay.defaultSeconds,
        maxWaitWithoutBackup: TimeInterval = defaultMaxWaitSeconds,
        now: Date = Date()
    ) {
        self.idleDelay = idleDelay
        self.maxWaitWithoutBackup = max(1, maxWaitWithoutBackup)
        self.lastFrameActivity = now
    }

    /// Records a new or changed frame in the session.
    public mutating func noteActivity(at now: Date) {
        if now > lastFrameActivity {
            lastFrameActivity = now
        }
        if activityStreakStart == nil {
            activityStreakStart = now
        }
    }

    /// Records a completed backup pass. If new frames arrived after `passStartedAt`, keeps the
    /// streak anchored at `lastFrameActivity` so those new frames join the next pass cleanly.
    public mutating func noteBackupCompleted(passStartedAt: Date, finishedAt: Date) {
        lastCompletedBackupAt = finishedAt
        if lastFrameActivity > passStartedAt {
            activityStreakStart = lastFrameActivity
        } else {
            activityStreakStart = nil
        }
    }

    /// Records that the user explicitly paused an automatic backup pass, snoozing the 10-minute
    /// background trigger from `now` so the very next frame doesn't immediately restart it.
    public mutating func noteUserPaused(at now: Date) {
        if now > lastFrameActivity {
            lastFrameActivity = now
        }
        activityStreakStart = now
    }

    /// Evaluates what automatic backup action (if any) is due at `now`.
    public func decision(at now: Date) -> Decision {
        let clampedIdle = BackupIdleDelay.clamped(idleDelay)
        let idleDeadline = lastFrameActivity.addingTimeInterval(clampedIdle)
        if now >= idleDeadline {
            return .startIdleNormal
        }
        if let streakStart = activityStreakStart {
            let bgDeadline = streakStart.addingTimeInterval(max(1, maxWaitWithoutBackup))
            if now >= bgDeadline {
                return .startBackgroundThrottled
            }
            return .wait(until: min(idleDeadline, bgDeadline))
        }
        return .wait(until: idleDeadline)
    }

    /// Whether arriving frames should cancel an in-flight sync pass.
    /// Normal idle passes yield to shooting; throttled background passes and manual runs do not.
    public func shouldCancelOnNewFrame(activeMode: BackupRunMode) -> Bool {
        activeMode == .autoIdle
    }

    /// Whether an in-flight throttled background pass should lift its throttle and run at normal speed
    /// because shooting has now paused for `idleDelay`.
    public func shouldUpgradeToNormalSpeed(activeMode: BackupRunMode, at now: Date) -> Bool {
        guard activeMode == .autoBackgroundThrottled else { return false }
        let idleDeadline = lastFrameActivity.addingTimeInterval(BackupIdleDelay.clamped(idleDelay))
        return now >= idleDeadline
    }
}

/// A matching Capture One session (`.cosessiondb`) discovered automatically on a connected external drive,
/// or a suggested destination path inferred from an existing backup pattern on that drive.
public struct BackupSuggestion: Sendable, Hashable, Identifiable {
    public var id: String { "\(primarySession.id)|\(backupSession.id)" }
    public var primarySession: SessionRef
    public var backupSession: SessionRef
    public var volumeName: String
    public var volumeURL: URL
    public var volumeUUID: String?
    /// True when the backup folder doesn't exist yet and was inferred from another session's
    /// backup under the same parent directory on this drive.
    public var isNewFolderSuggestion: Bool

    /// Set when the drive was formatted moments ago: its capacity in bytes, for the suggestion's wording.
    public var freshDriveCapacity: Int64?
    /// Set when the freshly formatted drive has the name of a backup it replaces (the drive was erased):
    /// that destination's ID, so accepting re-points it instead of adding a second one.
    public var replacesDestinationID: String?
    public var isFreshDrive: Bool { freshDriveCapacity != nil }

    public init(primarySession: SessionRef, backupSession: SessionRef, volumeName: String,
                volumeURL: URL, volumeUUID: String? = nil, isNewFolderSuggestion: Bool = false,
                freshDriveCapacity: Int64? = nil, replacesDestinationID: String? = nil) {
        self.primarySession = primarySession
        self.backupSession = backupSession
        self.volumeName = volumeName
        self.volumeURL = volumeURL
        self.volumeUUID = volumeUUID
        self.isNewFolderSuggestion = isNewFolderSuggestion
        self.freshDriveCapacity = freshDriveCapacity
        self.replacesDestinationID = replacesDestinationID
    }
}

/// A local external drive that was formatted moments ago and holds nothing yet.
public struct FreshDrive: Sendable, Hashable {
    public var volumeURL: URL
    public var volumeName: String
    public var volumeUUID: String?
    public var capacity: Int64
}

/// A camera capture (CR3) present on a backup destination with no matching copy in the master session.
public struct BackupOnlyCapture: Sendable, Hashable, Identifiable {
    public var id: String { "\(relativePath)|\(frameKey)" }
    public var relativePath: String
    public var url: URL
    public var frameKey: String
    public var size: UInt64
    public var modified: Date
    public var cameraName: String

    public init(
        relativePath: String,
        url: URL,
        frameKey: String,
        size: UInt64,
        modified: Date,
        cameraName: String
    ) {
        self.relativePath = relativePath
        self.url = url
        self.frameKey = frameKey
        self.size = size
        self.modified = modified
        self.cameraName = cameraName
    }
}

/// Guards against accidentally opening a backup session in Capture One instead of the master session.
public enum BackupSessionGuard {
    public enum Reason: Sendable, Hashable {
        /// The opened session matches a configured backup destination.
        case configuredBackup
        /// The opened session resides on an external volume and matches a known local master session.
        case externalCopyOfMaster
    }

    public struct WrongSessionMatch: Sendable, Hashable {
        public var openedSession: SessionRef
        public var expectedMaster: SessionRef?
        public var matchedDestination: BackupDestination?
        public var volumeName: String
        public var reason: Reason

        public init(
            openedSession: SessionRef,
            expectedMaster: SessionRef? = nil,
            matchedDestination: BackupDestination? = nil,
            volumeName: String,
            reason: Reason
        ) {
            self.openedSession = openedSession
            self.expectedMaster = expectedMaster
            self.matchedDestination = matchedDestination
            self.volumeName = volumeName
            self.reason = reason
        }
    }

    /// Locates the `.cosessiondb` file inside a session folder, preferring `<SessionName>.cosessiondb`.
    public static func sessionDatabaseURL(in sessionURL: URL) -> URL? {
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: sessionURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return nil }
        let dbs = items.filter { $0.pathExtension.lowercased() == "cosessiondb" }
        guard !dbs.isEmpty else { return nil }
        let expected = sessionURL.lastPathComponent.lowercased()
        return dbs.first { $0.deletingPathExtension().lastPathComponent.lowercased() == expected }
            ?? dbs.sorted { $0.lastPathComponent < $1.lastPathComponent }.first
    }

    /// Returns true if `url` resides on a non-internal or network volume.
    public static func isExternalVolume(_ url: URL) -> Bool {
        let resolved = url.standardizedFileURL.resolvingSymlinksInPath()
        if let rv = try? resolved.resourceValues(forKeys: [.volumeIsInternalKey, .volumeIsLocalKey]) {
            if rv.volumeIsLocal == false { return true }
            if let internalVol = rv.volumeIsInternal { return !internalVol }
        }
        return resolved.path.hasPrefix("/Volumes/")
    }

    /// Display name of the volume containing `url`.
    public static func volumeName(for url: URL) -> String {
        let resolved = url.standardizedFileURL.resolvingSymlinksInPath()
        if let name = try? resolved.resourceValues(forKeys: [.volumeNameKey]).volumeName, !name.isEmpty {
            return name
        }
        let path = resolved.path
        if path.hasPrefix("/Volumes/") {
            let parts = path.split(separator: "/", omittingEmptySubsequences: true)
            if parts.count >= 2 { return String(parts[1]) }
        }
        return resolved.deletingLastPathComponent().lastPathComponent
    }

    /// Classifies whether `openedSession` (reported by Capture One) is actually a backup copy rather than
    /// a master session.
    public static func classify(
        openedSession: SessionRef,
        configuredBackups: [BackupDestination],
        knownMasterSessions: [SessionRef],
        externalVolumeCheck: ((URL) -> Bool)? = nil
    ) -> WrongSessionMatch? {
        let openedPath = canonicalPath(openedSession.url)
        let isExternal = externalVolumeCheck ?? isExternalVolume
        let fm = FileManager.default

        // 1. Direct match against any configured backup destination.
        if let matchedDest = configuredBackups.first(where: { canonicalPath($0.backupURL) == openedPath }) {
            let expected: SessionRef? = {
                if let known = knownMasterSessions.first(where: { canonicalPath($0.url) == canonicalPath(URL(fileURLWithPath: matchedDest.primarySessionID)) }) {
                    return known
                }
                let candidate = URL(fileURLWithPath: matchedDest.primarySessionID, isDirectory: true)
                return fm.fileExists(atPath: candidate.path) ? SessionRef(url: candidate) : nil
            }()
            let vol = matchedDest.volumeName.isEmpty ? volumeName(for: openedSession.url) : matchedDest.volumeName
            return WrongSessionMatch(
                openedSession: openedSession,
                expectedMaster: expected,
                matchedDestination: matchedDest,
                volumeName: vol,
                reason: .configuredBackup
            )
        }

        // 2. Unconfigured external-volume copy matching a known local master session.
        guard isExternal(openedSession.url) else { return nil }

        // If this exact path is already a known master session, never flag it.
        if knownMasterSessions.contains(where: { canonicalPath($0.url) == openedPath }) {
            return nil
        }

        let configuredBackupPaths = Set(configuredBackups.map { canonicalPath($0.backupURL) })
        let openedKeys = sessionMatchKeys(for: openedSession)

        // Gather candidate local masters from known sessions and configured destination primaries.
        var candidatesByPath: [String: SessionRef] = [:]
        for session in knownMasterSessions {
            let p = canonicalPath(session.url)
            guard p != openedPath, !configuredBackupPaths.contains(p), !isExternal(session.url) else { continue }
            guard fm.fileExists(atPath: session.url.path) else { continue }
            candidatesByPath[p] = session
        }
        for dest in configuredBackups {
            let primaryURL = URL(fileURLWithPath: dest.primarySessionID, isDirectory: true)
            let p = canonicalPath(primaryURL)
            guard p != openedPath, !configuredBackupPaths.contains(p), !isExternal(primaryURL) else { continue }
            guard fm.fileExists(atPath: primaryURL.path) else { continue }
            if candidatesByPath[p] == nil {
                candidatesByPath[p] = SessionRef(url: primaryURL)
            }
        }

        let nameMatches = candidatesByPath.values.filter { !sessionMatchKeys(for: $0).isDisjoint(with: openedKeys) }
        guard !nameMatches.isEmpty else { return nil }

        // Corroborate external copies when both sessions already hold captures: if both have CR3s
        // under Capture/Selects with zero overlapping filenames, treat the external session as a
        // separate namesake shoot rather than a backup copy of the local master. When multiple local
        // masters share a name, prefer the one with the strongest capture overlap (then newest DB).
        let openedCR3Names = shallowCR3Filenames(in: openedSession.url)
        var scored: [(master: SessionRef, overlap: Int, dbMtime: TimeInterval)] = []
        for candidate in nameMatches {
            let masterCR3Names = shallowCR3Filenames(in: candidate.url)
            let overlap = openedCR3Names.intersection(masterCR3Names).count
            if !openedCR3Names.isEmpty && !masterCR3Names.isEmpty && overlap == 0 {
                continue
            }
            let dbMtime: TimeInterval = {
                guard let db = sessionDatabaseURL(in: candidate.url),
                      let d = (try? db.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) else { return 0 }
                return d.timeIntervalSince1970
            }()
            scored.append((candidate, overlap, dbMtime))
        }

        if let best = scored.max(by: { a, b in
            if a.overlap != b.overlap { return a.overlap < b.overlap }
            if a.dbMtime != b.dbMtime { return a.dbMtime < b.dbMtime }
            return a.master.url.path > b.master.url.path
        }) {
            return WrongSessionMatch(
                openedSession: openedSession,
                expectedMaster: best.master,
                matchedDestination: nil,
                volumeName: volumeName(for: openedSession.url),
                reason: .externalCopyOfMaster
            )
        }

        return nil
    }

    /// Collects lowercased CR3 filenames in a session's Capture/Selects trees (bounded for speed).
    private static func shallowCR3Filenames(in sessionURL: URL, limit: Int = 500) -> Set<String> {
        let fm = FileManager.default
        var names = Set<String>()
        for folder in ["Capture", "Selects"] {
            let root = sessionURL.appendingPathComponent(folder, isDirectory: true)
            guard let e = fm.enumerator(
                at: root,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles, .skipsPackageDescendants]
            ) else { continue }
            for case let url as URL in e {
                if ProjectScanner.isExcludedFolder(url.lastPathComponent) {
                    e.skipDescendants()
                    continue
                }
                if url.pathExtension.lowercased() == "cr3" {
                    names.insert(url.lastPathComponent.lowercased())
                    if names.count >= limit { return names }
                }
            }
        }
        return names
    }

    private static func canonicalPath(_ url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path
    }

    private static func sessionMatchKeys(for session: SessionRef) -> Set<String> {
        var keys: Set<String> = [session.name.lowercased()]
        if let db = sessionDatabaseURL(in: session.url) {
            let stem = db.deletingPathExtension().lastPathComponent.lowercased()
            if !stem.isEmpty { keys.insert(stem) }
        }
        return keys
    }
}

/// Proactive free-space assessment for a session or backup volume.
public struct VolumeSpaceStatus: Sendable, Hashable {
    public enum Severity: Int, Sendable, Hashable, Comparable {
        case ok = 0
        case low = 1
        case critical = 2

        public static func < (lhs: Severity, rhs: Severity) -> Bool {
            lhs.rawValue < rhs.rawValue
        }
    }

    /// Warning cap: 50 GB (or 10% of volume capacity on smaller drives).
    public static let maxWarningThresholdBytes: UInt64 = 50_000_000_000
    /// Critical cap: 10 GB (or 4% of volume capacity on smaller drives).
    public static let maxCriticalThresholdBytes: UInt64 = 10_000_000_000

    public var availableBytes: UInt64
    public var totalBytes: UInt64
    public var severity: Severity

    public init(availableBytes: UInt64, totalBytes: UInt64, severity: Severity) {
        self.availableBytes = availableBytes
        self.totalBytes = totalBytes
        self.severity = severity
    }

    public static func warningThreshold(forTotalBytes totalBytes: UInt64) -> UInt64 {
        guard totalBytes > 0 else { return maxWarningThresholdBytes }
        return min(maxWarningThresholdBytes, totalBytes / 10)
    }

    public static func criticalThreshold(forTotalBytes totalBytes: UInt64) -> UInt64 {
        guard totalBytes > 0 else { return maxCriticalThresholdBytes }
        return min(maxCriticalThresholdBytes, totalBytes / 25)
    }

    public static func assess(availableBytes: UInt64, totalBytes: UInt64) -> VolumeSpaceStatus {
        let crit = criticalThreshold(forTotalBytes: totalBytes)
        let warn = warningThreshold(forTotalBytes: totalBytes)
        let severity: Severity
        if availableBytes <= crit {
            severity = .critical
        } else if availableBytes <= warn {
            severity = .low
        } else {
            severity = .ok
        }
        return VolumeSpaceStatus(availableBytes: availableBytes, totalBytes: totalBytes, severity: severity)
    }

    public static func probe(at url: URL) -> VolumeSpaceStatus? {
        let keys: Set<URLResourceKey> = [
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeAvailableCapacityKey,
            .volumeTotalCapacityKey,
        ]
        guard let rv = try? url.resourceValues(forKeys: keys) else { return nil }
        let available = BackupVolumeCheck.availableCapacity(
            important: rv.volumeAvailableCapacityForImportantUsage,
            plain: rv.volumeAvailableCapacity
        )
        guard let avail = available, let total = rv.volumeTotalCapacity, total > 0 else { return nil }
        return assess(availableBytes: avail, totalBytes: UInt64(total))
    }

    public var formattedAvailable: String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: availableBytes), countStyle: .file)
    }

    public var warningText: String? {
        switch severity {
        case .ok: return nil
        case .low: return "Low space — \(formattedAvailable) free"
        case .critical: return "Critically low space — \(formattedAvailable) free"
        }
    }
}

/// Why a configured backup destination is currently unavailable (`isConnected == false`).
public enum BackupUnavailableReason: Sendable, Hashable {
    /// The external drive or volume is not connected / mounted.
    case driveNotConnected
    /// The expected drive is mounted, but the backup folder does not exist at the configured path.
    case folderMissing
    /// A different drive with the same volume name is mounted (volume UUID differs).
    case volumeUUIDMismatch(expected: String, actual: String)

    public var shortLabel: String {
        switch self {
        case .driveNotConnected: return "Not connected"
        case .folderMissing: return "Backup folder missing"
        case .volumeUUIDMismatch: return "Different drive mounted"
        }
    }
}

/// Result of an integrity check between a primary session and a backup destination: CR3 frames
/// (matched by frame key, so renamed copies count) plus a checksum comparison of every other file.
public struct BackupStatus: Sendable, Hashable, Identifiable {
    public var id: String { destination.id }
    public var destination: BackupDestination
    public var isConnected: Bool
    /// When `isConnected == false`, distinguishes an unplugged drive from a deleted/moved folder or swapped drive.
    public var unavailableReason: BackupUnavailableReason?
    /// The backup is set to a whole drive rather than a folder for the session, so it's never synced to.
    public var isWholeDrive = false
    /// The backup is on the same drive as the session, so it won't survive that drive failing.
    public var isOnSessionDrive = false
    /// True while this row is an immediate placeholder waiting for its first background scan.
    public var isChecking = false
    /// True when a `_Parity` archive folder exists inside this backup (probed off-MainActor).
    public var hasArchive = false
    /// True when a top-level `Trash` folder exists inside this backup (used for client-drive cleanliness).
    public var hasSessionTrash = false
    /// True when unfinished Parity temporary/partial/staged files exist inside this backup.
    public var hasTempFiles = false
    /// Free-space probe of the backup volume taken when `isConnected` is true.
    public var spaceStatus: VolumeSpaceStatus?
    public var isLowSpace: Bool { (spaceStatus?.severity ?? .ok) >= .low }
    public var isCriticalSpace: Bool { spaceStatus?.severity == .critical }
    public var primaryCR3Count: Int
    public var matchedCount: Int
    public var missingCount: Int
    public var damagedCount: Int
    public var hashCheckedCount: Int
    public var hashMismatchCount: Int
    public var checkedAt: Date
    /// State of each primary frame (by frame key) on this backup.
    public var frames: [String: BackupFrameState] = [:]
    /// Camera captures (intact non-trash CR3s) present on the backup with no matching copy in the master session.
    public var backupOnlyCaptures: [BackupOnlyCapture] = []
    /// When the most recent checksum match was recorded.
    public var lastHashVerifiedAt: Date?
    /// The checksum run was stopped before every pending frame was compared (results so far are kept).
    public var hashInterrupted = false
    /// Files that couldn't be read for hashing in this run. Not stored: they stay pending and are retried.
    public var hashReadErrorCount = 0
    /// Verification stopped early after repeated I/O errors on this mounted backup drive.
    public var driveFailing = false
    /// Matched frames whose checksums haven't been compared yet.
    public var hashPendingCount: Int { max(matchedCount - hashCheckedCount, 0) }
    public var backupOnlyCount: Int { backupOnlyCaptures.count }
    public var hasBackupOnlyCaptures: Bool { !backupOnlyCaptures.isEmpty }

    /// Other session files (video, sidecars, exports) whose backup copy was checksum-compared.
    public var fileCheckedCount = 0
    /// Relative paths of other session files whose backup copy differs from the session.
    public var fileMismatchPaths: [String] = []
    /// Relative paths of other session files missing from the backup.
    public var fileMissingPaths: [String] = []
    /// Relative paths of other session files whose backup copy differs in size or modification date.
    public var fileOutOfDatePaths: [String] = []
    /// Other session files with an in-sync backup copy that hasn't been checksum-compared yet.
    public var filePendingCount = 0
    public var fileMismatchCount: Int { fileMismatchPaths.count }
    public var fileMissingCount: Int { fileMissingPaths.count }
    public var fileOutOfDateCount: Int { fileOutOfDatePaths.count }

    /// Frames and other files still waiting for a checksum comparison.
    public var checksumPendingCount: Int { hashPendingCount + filePendingCount }
    /// Frames and other files whose backup copy differs from the session.
    public var checksumMismatchCount: Int { hashMismatchCount + fileMismatchCount }
    /// Frames and other files compared so far.
    public var checksumCheckedCount: Int { hashCheckedCount + fileCheckedCount }

    public var isComplete: Bool {
        isConnected && !isChecking && !isWholeDrive && !driveFailing
            && missingCount == 0 && damagedCount == 0
            && fileMissingCount == 0 && fileOutOfDateCount == 0
            && checksumMismatchCount == 0 && hashReadErrorCount == 0
    }

    public var isHashVerified: Bool {
        isComplete && primaryCR3Count > 0 && hashCheckedCount == primaryCR3Count
    }

    public static func checking(
        destination: BackupDestination,
        primaryCR3Count: Int,
        isOnSessionDrive: Bool = false,
        spaceStatus: VolumeSpaceStatus? = nil,
        checkedAt: Date = Date()
    ) -> BackupStatus {
        var status = BackupStatus(
            destination: destination,
            isConnected: true,
            primaryCR3Count: primaryCR3Count,
            matchedCount: 0,
            missingCount: 0,
            damagedCount: 0,
            hashCheckedCount: 0,
            hashMismatchCount: 0,
            checkedAt: checkedAt
        )
        status.isChecking = true
        status.isOnSessionDrive = isOnSessionDrive
        status.spaceStatus = spaceStatus
        return status
    }
}

/// How one session frame stands on a backup. Ordered from best to worst, so a frame on several
/// backups shows its weakest copy.
public enum BackupFrameState: Int, Sendable, Hashable, Comparable {
    /// Backup copy is intact and its xxHash64 matched the session copy.
    case checksumVerified
    /// Backup copy is present and structurally intact; checksum not compared yet.
    case copied
    /// Copied to at least one connected backup but not to all of them. Only `combinedFrames` produces this.
    case notOnEveryDrive
    /// No copy on this backup yet. Normal on a new drive, or for frames shot since the last sync.
    case notCopied
    /// There is a backup copy, but it's damaged, unreadable, or its checksum didn't match.
    case problem

    public static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
}

/// One-line outcome of a checksum run. It covers only copies that exist: frames not copied yet are
/// reported by the drive's own count, and never as a problem here.
public struct BackupChecksumSummary: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        case matched, paused, mismatched, unreadable, damaged
    }

    public var kind: Kind
    public var text: String
    public var isProblem: Bool { kind != .matched && kind != .paused }

    /// nil when no drive is connected or there was nothing to compare.
    public init?(_ statuses: [BackupStatus]) {
        let connected = statuses.filter(\.isConnected)
        func total(_ count: (BackupStatus) -> Int) -> Int { connected.reduce(0) { $0 + count($1) } }
        func files(_ n: Int) -> String { "\(n.formatted()) \(n == 1 ? "file" : "files")" }

        let mismatched = total(\.checksumMismatchCount), unreadable = total(\.hashReadErrorCount)
        let damaged = total(\.damagedCount), pending = total(\.checksumPendingCount), checked = total(\.checksumCheckedCount)
        if mismatched > 0 {
            kind = .mismatched
            text = "\(mismatched.formatted()) \(mismatched == 1 ? "checksum does" : "checksums do") not match"
        } else if unreadable > 0 {
            kind = .unreadable
            text = "\(files(unreadable)) couldn't be read; will retry"
        } else if damaged > 0 {
            kind = .damaged
            text = "\(damaged.formatted()) backup \(damaged == 1 ? "copy is" : "copies are") damaged"
        } else if connected.contains(where: \.hashInterrupted) {
            kind = .paused
            text = "Paused while shooting · \(files(pending)) left to check"
        } else if checked > 0 {
            kind = .matched
            text = pending == 0
                ? "All \(checked.formatted()) checksums match"
                : "\(checked.formatted()) \(checked == 1 ? "checksum matches" : "checksums match") · \(files(pending)) left to check"
        } else {
            return nil
        }
    }

    /// The summary to show after a refresh that compared nothing itself. A sync replaces bad copies and
    /// verifies what it writes, so an earlier problem must not outlive its cause—and a previously matched
    /// summary must not hide newly discovered damage, mismatches, or unverified files.
    public func updated(for statuses: [BackupStatus]) -> BackupChecksumSummary? {
        switch kind {
        case .mismatched, .damaged:
            return BackupChecksumSummary(statuses)
        case .paused:
            return statuses.contains { $0.isConnected && $0.checksumPendingCount > 0 } ? self : BackupChecksumSummary(statuses)
        case .matched:
            return BackupChecksumSummary(statuses)
        case .unreadable:  // read errors aren't stored, so only another run can clear them
            return self
        }
    }
}

public enum BackupDiscovery {
    static let skippedDirectories: Set<String> = [
        "CaptureOne", "Output", "Cache", "DCIM", "Backups.backupdb", "_Parity",
        ".Trashes", ".Spotlight-V100", ".fseventsd", ".DocumentRevisions-V100",
        "#snapshot", "@Recently-Snapshot", ".snapshot", "~snapshot", ".zfs",
        "@eaDir", "#recycle", "@Recycle", ".@__thumb",
        "System", "Library", "Applications", "node_modules", ".git",
    ]

    /// Connected non-root volumes excluding camera cards (volumes with a DCIM folder) and Time Machine mounts.
    public static func externalVolumes() -> [URL] {
        let keys: [URLResourceKey] = [.volumeNameKey, .volumeIsBrowsableKey]
        let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) ?? []
        return urls.filter { url in
            guard url.path != "/" else { return false }
            let name = url.lastPathComponent
            if name.hasPrefix(".") || name.lowercased().contains("time machine") { return false }
            // Skip camera cards (DCIM volumes are sources, not backup drives).
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.appendingPathComponent("DCIM").path, isDirectory: &isDir), isDir.boolValue {
                return false
            }
            // Skip Time Machine backup volumes.
            if FileManager.default.fileExists(atPath: url.appendingPathComponent("Backups.backupdb").path) {
                return false
            }
            return true
        }
    }

    /// The drive mounted at `volumeURL` if it was just formatted (for example erased in Disk Utility):
    /// a writable, local, external volume of at least `minimumCapacity` bytes, created within `maxAge`
    /// and holding nothing but the hidden folders macOS adds. Volumes without a creation date (some
    /// exFAT drives) only need to be empty. Camera cards and the startup disk never count
    /// (`allowStartupDisk` is for tests).
    public static func freshlyFormattedDrive(
        at volumeURL: URL, minimumCapacity: Int64, now: Date = Date(), maxAge: TimeInterval = 15 * 60,
        allowStartupDisk: Bool = false
    ) -> FreshDrive? {
        let keys: Set<URLResourceKey> = [
            .volumeIsLocalKey, .volumeIsInternalKey, .volumeIsRootFileSystemKey, .volumeIsReadOnlyKey,
            .volumeTotalCapacityKey, .volumeCreationDateKey, .volumeNameKey, .volumeUUIDStringKey,
        ]
        guard let rv = try? volumeURL.resourceValues(forKeys: keys),
              rv.volumeIsLocal == true, rv.volumeIsReadOnly != true,
              allowStartupDisk || (rv.volumeIsInternal != true && rv.volumeIsRootFileSystem != true),
              let capacity = rv.volumeTotalCapacity, Int64(capacity) >= minimumCapacity else { return nil }
        if let created = rv.volumeCreationDate, now.timeIntervalSince(created) > maxAge { return nil }
        guard isFreshlyFormatted(contentsOf: volumeURL) else { return nil }
        return FreshDrive(
            volumeURL: volumeURL, volumeName: rv.volumeName ?? volumeURL.lastPathComponent,
            volumeUUID: rv.volumeUUIDString, capacity: Int64(capacity)
        )
    }

    /// True when a volume holds only what formatting and macOS itself put there.
    static func isFreshlyFormatted(contentsOf volumeURL: URL) -> Bool {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: volumeURL.path) else { return false }
        // Hidden entries are macOS's own (.Spotlight-V100, .fseventsd, .Trashes …); Windows adds this one.
        return names.allSatisfy { $0.hasPrefix(".") || $0 == "System Volume Information" }
    }

    /// Scans connected external drives (or provided volume roots) for `.cosessiondb` sessions whose
    /// session name matches an active primary session.
    public static func discover(for sessions: [SessionRef], under volumes: [URL]? = nil, maxDepth: Int = 4) -> [BackupSuggestion] {
        guard !sessions.isEmpty else { return [] }
        let wantedByName: [String: [SessionRef]] = Dictionary(grouping: sessions) { $0.name.lowercased() }
        let roots = volumes ?? externalVolumes()
        let fm = FileManager.default
        var found: [String: BackupSuggestion] = [:]

        func visit(_ dir: URL, volumeURL: URL, volumeName: String, volumeUUID: String?, depth: Int) {
            guard let items = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles, .skipsPackageDescendants]
            ) else { return }

            // A database loose at the top of a drive doesn't make the whole drive a session.
            if let db = items.first(where: { $0.pathExtension.lowercased() == "cosessiondb" }), !isVolumeRoot(dir) {
                let candidate = SessionRef(url: dir)
                let dbStem = db.deletingPathExtension().lastPathComponent.lowercased()
                let matches = (wantedByName[candidate.name.lowercased()] ?? []) + (dbStem != candidate.name.lowercased() ? (wantedByName[dbStem] ?? []) : [])
                for primary in matches where primary.url.standardizedFileURL != candidate.url.standardizedFileURL {
                    let suggestion = BackupSuggestion(
                        primarySession: primary,
                        backupSession: candidate,
                        volumeName: volumeName,
                        volumeURL: volumeURL,
                        volumeUUID: volumeUUID,
                        isNewFolderSuggestion: false
                    )
                    found[suggestion.id] = suggestion
                }
                return
            }

            guard depth < maxDepth else { return }
            for item in items where (try? item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                let name = item.lastPathComponent
                if skippedDirectories.contains(name) || name.hasSuffix(".app") || name.hasSuffix(".photoslibrary") || name.hasSuffix(".fcpbundle") {
                    continue
                }
                visit(item, volumeURL: volumeURL, volumeName: volumeName, volumeUUID: volumeUUID, depth: depth + 1)
            }
        }

        for vol in roots {
            let rv = try? vol.resourceValues(forKeys: [.volumeNameKey, .volumeUUIDStringKey])
            let volName = rv?.volumeName ?? vol.lastPathComponent
            let volUUID = rv?.volumeUUIDString
            visit(vol.standardizedFileURL, volumeURL: vol.standardizedFileURL, volumeName: volName, volumeUUID: volUUID, depth: 0)
        }
        return found.values.sorted { ($0.volumeName, $0.backupSession.url.path) < ($1.volumeName, $1.backupSession.url.path) }
    }

    /// True when `url` is the top level of a mounted volume rather than a folder on it.
    public static func isVolumeRoot(_ url: URL) -> Bool {
        let std = url.standardizedFileURL
        if (try? std.resolvingSymlinksInPath().resourceValues(forKeys: [.isVolumeKey]).isVolume) == true {
            return true
        }
        let parts = std.pathComponents
        return parts == ["/"] || (parts.count == 3 && parts[0] == "/" && parts[1] == "Volumes")
    }

    /// True when `backup` is stored on the same drive as `session`: the same volume, or another APFS
    /// volume in the same container. Such a copy guards against files being changed or deleted by
    /// mistake, but not against that drive failing or being lost. Either path may not exist yet; the
    /// nearest folder above it that does is used, without walking past an unmounted `/Volumes/<name>`
    /// mount point onto the boot volume.
    public static func isOnSameDrive(_ backup: URL, as session: URL) -> Bool {
        if let b = nearestExisting(backup), let s = nearestExisting(session) {
            var bs = stat(), ss = stat()
            guard stat(b.path, &bs) == 0, stat(s.path, &ss) == 0 else { return false }
            if bs.st_dev == ss.st_dev { return true }
            let bp = BackupVolumeProfile.probe(at: b), sp = BackupVolumeProfile.probe(at: s)
            guard bp.isLocal, sp.isLocal, let bd = bp.wholeDiskID, let sd = sp.wholeDiskID else { return false }
            return bd == sd
        }
        // One or both paths live under an unmounted `/Volumes/<name>` mount point: never conflate an
        // unplugged external volume with the boot disk's `/Volumes` directory.
        let bVol = unmountedVolumeMountName(backup)
        let sVol = unmountedVolumeMountName(session)
        if let bVol, let sVol {
            return bVol.caseInsensitiveCompare(sVol) == .orderedSame
        }
        return false
    }

    /// Returns the volume mount name `<name>` if `url` lies under `/Volumes/<name>` and that mount
    /// point does not currently exist on disk.
    private static func unmountedVolumeMountName(_ url: URL) -> String? {
        let parts = url.standardizedFileURL.pathComponents
        guard parts.count >= 3, parts[0] == "/", parts[1] == "Volumes" else { return nil }
        let mountPath = "/Volumes/\(parts[2])"
        return FileManager.default.fileExists(atPath: mountPath) ? nil : parts[2]
    }

    private static func nearestExisting(_ url: URL) -> URL? {
        var u = url.standardizedFileURL
        let parts = u.pathComponents
        // Never walk above `/Volumes/<name>` onto `/Volumes` (which sits on the boot disk).
        let stopAtMount = parts.count >= 3 && parts[0] == "/" && parts[1] == "Volumes"
            ? "/Volumes/\(parts[2])"
            : nil
        while !FileManager.default.fileExists(atPath: u.path) {
            if let stopAtMount, u.path == stopAtMount { return nil }
            let parent = u.deletingLastPathComponent()
            if parent.path == u.path { return nil }
            u = parent
        }
        return u.resolvingSymlinksInPath()
    }

    /// The folder that should hold the backup of `session` when the user picks `chosen`. Capture One keeps a
    /// session's database in a folder of the same name, so a drive (or any folder that isn't a session) is where
    /// the backup goes, not the backup itself: an existing copy inside it is used, otherwise `<chosen>/<session>`,
    /// which may not exist yet. Walks `chosen` looking for a copy, so call it off the main thread.
    public static func backupFolder(for session: SessionRef, in chosen: URL) -> URL {
        let chosen = chosen.standardizedFileURL
        if !isVolumeRoot(chosen) {
            if let picked = SessionLocator.session(containing: chosen)?.url, !isVolumeRoot(picked),
               sessionFolderMatches(picked, session: session) {
                return picked
            }
            if chosen.lastPathComponent.lowercased() == session.name.lowercased() { return chosen }
        }
        let direct = chosen.appendingPathComponent(session.name, isDirectory: true).standardizedFileURL
        if FileManager.default.fileExists(atPath: direct.path) { return direct }
        let copies = discover(for: [session], under: [chosen]).map(\.backupSession.url)
        return copies.min { ($0.pathComponents.count, $0.path) < ($1.pathComponents.count, $1.path) } ?? direct
    }

    /// True when a Capture One session folder belongs to `session` (folder name or `.cosessiondb`
    /// stem matches case-insensitively), preventing another shoot's session folder from being chosen.
    private static func sessionFolderMatches(_ dir: URL, session: SessionRef) -> Bool {
        let target = session.name.lowercased()
        if dir.lastPathComponent.lowercased() == target { return true }
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ) else { return false }
        return items.contains {
            $0.pathExtension.lowercased() == "cosessiondb"
                && $0.deletingPathExtension().lastPathComponent.lowercased() == target
        }
    }

    /// True when a change on a connected drive could mean a backup of one of `sessions` just appeared (or went
    /// away), so it's worth running `discover` again: its session folder or `.cosessiondb` was created, moved
    /// or removed. Changes inside the sessions themselves and backups already set up don't count.
    public static func mayRevealBackup(_ change: FileChange, of sessions: [SessionRef], existing: [BackupDestination]) -> Bool {
        guard change.kind == .structural else { return false }
        let url = URL(fileURLWithPath: change.path).standardizedFileURL
        let parts = url.pathComponents
        guard let last = parts.last, !parts.contains(where: skippedDirectories.contains) else { return false }
        let names = Set(sessions.map { $0.name.lowercased() })
        let isMatch: Bool
        if url.pathExtension.lowercased() == "cosessiondb" {
            isMatch = names.contains(url.deletingPathExtension().lastPathComponent.lowercased())
                || names.contains(url.deletingLastPathComponent().lastPathComponent.lowercased())
        } else {
            isMatch = names.contains(last.lowercased())
        }
        guard isMatch else { return false }
        let known = sessions.map(\.url) + existing.map(\.backupURL)
        return !known.contains { url.path == $0.standardizedFileURL.path || url.path.hasPrefix($0.standardizedFileURL.path + "/") }
    }

    /// Infers one-click backup suggestions for active sessions that don't yet have a backup on a
    /// connected drive where another session from the same primary parent folder is already backed up.
    public static func suggestFromPattern(
        for sessions: [SessionRef],
        existing: [BackupDestination],
        volumes: [URL]? = nil
    ) -> [BackupSuggestion] {
        guard !sessions.isEmpty, !existing.isEmpty else { return [] }
        let fm = FileManager.default
        let mounted = (volumes ?? externalVolumes()).map { $0.standardizedFileURL.resolvingSymlinksInPath() }
        // Map primary parent folder → [(backupParentURL, volumeName, volumeUUID)]
        var rulesByPrimaryParent: [String: [(parent: URL, volumeURL: URL, volumeName: String, volumeUUID: String?)]] = [:]
        var seenRuleKeys = Set<String>()
        for dest in existing {
            let primaryParent = URL(fileURLWithPath: dest.primarySessionID).deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath().path
            let backupParent = dest.backupURL.deletingLastPathComponent().standardizedFileURL
            // Only suggest when the backup's parent directory is on a currently mounted volume (never auto-mount).
            guard let vol = mounted.first(where: { backupParent.path == $0.path || backupParent.path.hasPrefix($0.path + "/") }) else {
                continue
            }
            // Verify volume UUID matches if recorded.
            let rv = try? vol.resourceValues(forKeys: [.volumeNameKey, .volumeUUIDStringKey])
            if let expectedUUID = dest.volumeUUID, let actualUUID = rv?.volumeUUIDString, expectedUUID != actualUUID {
                continue
            }
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: backupParent.path, isDirectory: &isDir), isDir.boolValue else { continue }
            let ruleKey = "\(primaryParent)|\(backupParent.path)"
            guard seenRuleKeys.insert(ruleKey).inserted else { continue }
            rulesByPrimaryParent[primaryParent, default: []].append((
                backupParent, vol, rv?.volumeName ?? dest.volumeName, rv?.volumeUUIDString ?? dest.volumeUUID
            ))
        }

        let configuredKeys = Set(existing.map(\.id))
        var out: [BackupSuggestion] = []
        for session in sessions {
            let primaryParent = session.url.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath().path
            guard let rules = rulesByPrimaryParent[primaryParent] else { continue }
            for rule in rules {
                let candidateURL = rule.parent.appendingPathComponent(session.name, isDirectory: true).standardizedFileURL
                guard candidateURL != session.url.standardizedFileURL else { continue }
                let id = "\(session.id)|\(candidateURL.path)"
                guard !configuredKeys.contains(id) else { continue }
                let exists = fm.fileExists(atPath: candidateURL.path)
                out.append(BackupSuggestion(
                    primarySession: session,
                    backupSession: SessionRef(url: candidateURL),
                    volumeName: rule.volumeName,
                    volumeURL: rule.volumeURL,
                    volumeUUID: rule.volumeUUID,
                    isNewFolderSuggestion: !exists
                ))
            }
        }
        return out.sorted { ($0.volumeName, $0.backupSession.url.path) < ($1.volumeName, $1.backupSession.url.path) }
    }
}

public enum BackupVerifier {
    /// Performs a CR3-only integrity check of `destination` against `primary`.
    /// - `verifyHash`: when true, streams xxHash64 of matched CR3 pairs (primary vs backup) that don't
    ///   already have a stored match for their current modification times. Results are kept in `store`,
    ///   so later checks report them without rehashing.
    /// - Every other file the sync copies (video, sidecars, exports) is compared path for path once its
    ///   backup copy is in sync, skipping files modified within `settleWindow`. `.cosessiondb` is excluded:
    ///   it's backed up through SQLite, so its bytes legitimately differ.
    /// - Stored results stay valid while neither file's modification or status-change time moves, so a
    ///   copy rewritten with its old date restored is compared again.
    /// - `shouldStop`: polled while hashing; when it returns true hashing stops, keeping what was compared.
    public static func check(
        primary: ProjectSnapshot,
        destination: BackupDestination,
        store: IndexStore?,
        verifyHash: Bool = false,
        settleWindow: TimeInterval = 20,
        mtimeTolerance: TimeInterval = 2,
        includeCaptureOneCaches: Bool = false,
        shouldStop: (@Sendable () -> Bool)? = nil,
        progress: (@Sendable (Int, Int) -> Void)? = nil
    ) -> BackupStatus {
        let now = Date()
        // Collect unique intact CR3s belonging to this primary session (Capture/Selects, excluding Trash)
        // plus all intact keys including Trash so intentionally trashed frames aren't flagged as backup-only.
        var primaryByKey: [FrameKey: SessionFile] = [:]
        var primaryAllKeys = Set<FrameKey>()
        for f in primary.files where f.session.id == destination.primarySessionID && f.health == .intact {
            guard let k = f.key else { continue }
            primaryAllKeys.insert(k)
            if f.bucket != .trash && primaryByKey[k] == nil {
                primaryByKey[k] = f
            }
        }

        let mountedVol = BackupVolumeCheck.mountedVolume(for: destination.backupURL)
        let unavailableReason: BackupUnavailableReason? = {
            guard let vol = mountedVol else { return .driveNotConnected }
            if let expectedUUID = destination.volumeUUID {
                let actualUUID = (try? vol.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString) ?? ""
                if expectedUUID != actualUUID {
                    return .volumeUUIDMismatch(expected: expectedUUID, actual: actualUUID)
                }
            }
            if !FileManager.default.fileExists(atPath: destination.backupURL.path) {
                return .folderMissing
            }
            return nil
        }()
        if let unavailableReason {
            var status = BackupStatus(
                destination: destination,
                isConnected: false,
                primaryCR3Count: primaryByKey.count,
                matchedCount: 0,
                missingCount: primaryByKey.count,
                damagedCount: 0,
                hashCheckedCount: 0,
                hashMismatchCount: 0,
                checkedAt: now,
                frames: Dictionary(uniqueKeysWithValues: primaryByKey.keys.map { ($0.description, .notCopied) })
            )
            status.unavailableReason = unavailableReason
            return status
        }

        let backupSession = SessionRef(url: destination.backupURL)
        let backupSnapshot = ProjectScanner.scan(sessions: [backupSession], store: store)

        // Flag intact, non-trash camera captures present on backup that have no copy anywhere in primary.
        // On a whole drive those are simply other shoots.
        let isWholeDrive = BackupDiscovery.isVolumeRoot(destination.backupURL)
        var backupOnlyCaptures: [BackupOnlyCapture] = []
        var seenBackupOnlyPaths = Set<String>()
        for f in backupSnapshot.files where !isWholeDrive && f.health == .intact && f.bucket != .trash {
            guard let key = f.key, !primaryAllKeys.contains(key) else { continue }
            let relPath = f.relativeFolder.isEmpty
                ? f.url.lastPathComponent
                : "\(f.relativeFolder)/\(f.url.lastPathComponent)"
            guard seenBackupOnlyPaths.insert(relPath).inserted else { continue }
            backupOnlyCaptures.append(BackupOnlyCapture(
                relativePath: relPath,
                url: f.url,
                frameKey: key.description,
                size: f.size,
                modified: f.modified,
                cameraName: f.url.lastPathComponent
            ))
        }
        backupOnlyCaptures.sort { $0.relativePath < $1.relativePath }

        var matchedPairs: [(key: String, primary: SessionFile, backup: SessionFile)] = []
        var frames: [String: BackupFrameState] = [:]
        var missing = 0
        var damaged = 0

        // A frame key includes the file size, so a cut-off copy never has its original's key: recognise it by
        // its place in the session, or by camera and time. One written moments ago may still be arriving from
        // another backup tool, so it isn't called damaged yet.
        func relativePath(_ f: SessionFile) -> String { f.relativeFolder + "/" + f.url.lastPathComponent }
        let damagedCopies = backupSnapshot.files.filter {
            guard let health = $0.health, health != .intact, $0.bucket != .trash else { return false }
            let age = now.timeIntervalSince($0.modified)
            return age >= settleWindow || age < -settleWindow
        }
        let damagedPaths = Set(damagedCopies.map(relativePath))
        let damagedMoments = Set(damagedCopies.compactMap { $0.key?.moment })

        for (key, primaryFile) in primaryByKey {
            let candidates = backupSnapshot.byKey[key] ?? []
            if let intact = candidates.first(where: { $0.health == .intact && $0.bucket != .trash }) {
                matchedPairs.append((key.description, primaryFile, intact))
                frames[key.description] = .copied
            } else if candidates.contains(where: { $0.health == .proxyStub || $0.health == .corrupt || $0.health == .truncated })
                        || damagedPaths.contains(relativePath(primaryFile)) || damagedMoments.contains(key.moment) {
                damaged += 1
                frames[key.description] = .problem
            } else {
                missing += 1
                frames[key.description] = .notCopied
            }
        }

        // Frames: a stored comparison counts while neither file has changed since (mtime and ctime).
        let stored = store?.backupHashes(destinationID: destination.id) ?? [:]
        var hashChecked = 0
        var hashMismatches = 0
        var lastVerified: Date?
        var pendingFrames: [PendingPair] = []
        for p in matchedPairs {
            guard let ps = FileStamp.of(p.primary.url), let bs = FileStamp.of(p.backup.url) else {
                pendingFrames.append(PendingPair(key: p.key, primary: p.primary.url, backup: p.backup.url))
                continue
            }
            guard let r = stored[p.key], r.isCurrent(primary: ps, backup: bs) else {
                pendingFrames.append(PendingPair(key: p.key, primary: p.primary.url, backup: p.backup.url))
                continue
            }
            hashChecked += 1
            if r.matched {
                frames[p.key] = .checksumVerified
                lastVerified = max(lastVerified ?? r.at, r.at)
            } else {
                hashMismatches += 1
                frames[p.key] = .problem
            }
        }

        // Every other file the sync copies (video, non-CR3 RAWs, sidecars, exports): check presence,
        // size and modification date first so missing or out-of-date copies are always reported
        // (including in Verify Only mode), and queue in-sync copies for checksum verification.
        let storedFiles = store?.backupFileChecks(destinationID: destination.id) ?? [:]
        var fileChecked = 0
        var fileMismatches: [String] = []
        var fileMissing: [String] = []
        var fileOutOfDate: [String] = []
        var pendingFiles: [PendingPair] = []
        let effectiveIncludeCaches = destination.isClientDrive ? true : includeCaptureOneCaches
        let effectiveExcludeTrash = destination.isClientDrive
        let primaryRoot = URL(fileURLWithPath: destination.primarySessionID, isDirectory: true)
        if !isWholeDrive {
            for (rel, primaryURL, ps) in otherSessionFiles(
                in: primaryRoot, now: now, settleWindow: settleWindow,
                includeCaptureOneCaches: effectiveIncludeCaches,
                excludeSessionTrash: effectiveExcludeTrash
            ) {
                let backupURL = destination.backupURL.appendingPathComponent(rel)
                guard let bs = FileStamp.of(backupURL) else {
                    fileMissing.append(rel)
                    continue
                }
                guard bs.size == ps.size, abs(bs.mtime - ps.mtime) <= mtimeTolerance else {
                    fileOutOfDate.append(rel)
                    continue
                }
                if let r = storedFiles[rel], r.isCurrent(primary: ps, backup: bs) {
                    fileChecked += 1
                    if r.matched { lastVerified = max(lastVerified ?? r.at, r.at) } else { fileMismatches.append(rel) }
                } else {
                    pendingFiles.append(PendingPair(key: rel, primary: primaryURL, backup: backupURL))
                }
            }
        }

        var interrupted = false
        var disconnectedMidVerify = false
        var driveFailing = false
        var readErrors = 0
        var filesComparedNow = 0
        var backupDevStat = stat()
        let backupDeviceID: Int32 = (stat(destination.backupURL.path, &backupDevStat) == 0) ? backupDevStat.st_dev : 0
        let ioTracker = ConsecutiveIOErrorTracker()
        if verifyHash, !(pendingFrames.isEmpty && pendingFiles.isEmpty) {
            let total = pendingFrames.count + pendingFiles.count
            var done = 0
            let stop: () -> Bool = { shouldStop?() == true }
            // Frames first: they drive the timeline. Results are saved in batches so an interrupted run
            // keeps its progress.
            for (isFrame, list) in [(true, pendingFrames), (false, pendingFiles)] {
                if disconnectedMidVerify || driveFailing { break }
                var records: [String: BackupHashRecord] = [:]
                func flush() {
                    if isFrame {
                        store?.recordBackupHashes(destinationID: destination.id, records)
                    } else {
                        store?.recordBackupFileChecks(destinationID: destination.id, records)
                    }
                    if records.values.contains(where: \.matched) { lastVerified = now }
                    records.removeAll()
                }
                for p in list {
                    if interrupted || stop() { interrupted = true; break }
                    done += 1
                    if done % 10 == 0 || done == total { progress?(done, total) }
                    switch compare(p, shouldStop: stop) {
                    case .stopped:
                        interrupted = true
                    case .unreadable(let backupError):
                        // A read error isn't a verdict on the bytes: report it, but leave the file pending
                        // (not counted or stored as checked) so it's retried.
                        readErrors += 1
                        if isFrame { frames[p.key] = .problem }
                        if let backupError {
                            if BackupIOErrors.isDestinationDisconnected(
                                backupError,
                                backupRoot: destination.backupURL,
                                expectedDeviceID: backupDeviceID,
                                expectedVolumeUUID: destination.volumeUUID
                            ) {
                                disconnectedMidVerify = true
                                interrupted = true
                                break
                            }
                            if ioTracker.recordFailure(backupError) {
                                driveFailing = true
                                interrupted = true
                                break
                            }
                        }
                    case .changed:
                        // Written to while being read (an edit, or a sync in progress): no verdict, retry later.
                        break
                    case .compared(let matched, let ps, let bs, let xxh64):
                        ioTracker.recordSuccess()
                        if isFrame {
                            hashChecked += 1
                            if matched { frames[p.key] = .checksumVerified } else { hashMismatches += 1; frames[p.key] = .problem }
                        } else {
                            fileChecked += 1
                            filesComparedNow += 1
                            if !matched { fileMismatches.append(p.key) }
                        }
                        let knownHash = xxh64 ?? (isFrame ? stored[p.key]?.xxh64 : storedFiles[p.key]?.xxh64)
                        records[p.key] = BackupHashRecord(primary: ps, backup: bs, at: now, matched: matched, xxh64: knownHash)
                        if records.count >= 25 { flush() }
                    }
                }
                flush()
            }
        }

        var status = BackupStatus(
            destination: destination,
            isConnected: !disconnectedMidVerify,
            primaryCR3Count: primaryByKey.count,
            matchedCount: matchedPairs.count,
            missingCount: missing,
            damagedCount: damaged,
            hashCheckedCount: hashChecked,
            hashMismatchCount: hashMismatches,
            checkedAt: now,
            frames: frames,
            backupOnlyCaptures: backupOnlyCaptures,
            lastHashVerifiedAt: lastVerified,
            hashInterrupted: interrupted,
            hashReadErrorCount: readErrors
        )
        status.driveFailing = driveFailing
        if disconnectedMidVerify { status.unavailableReason = .driveNotConnected }
        status.isWholeDrive = isWholeDrive
        status.isOnSessionDrive = BackupDiscovery.isOnSameDrive(
            destination.backupURL, as: URL(fileURLWithPath: destination.primarySessionID)
        )
        status.spaceStatus = VolumeSpaceStatus.probe(at: destination.backupURL)
        status.hasArchive = FileManager.default.fileExists(
            atPath: destination.backupURL.appendingPathComponent(BackupExclusions.archiveFolderName, isDirectory: true).path
        )
        status.hasSessionTrash = FileManager.default.fileExists(
            atPath: destination.backupURL.appendingPathComponent("Trash", isDirectory: true).path
        )
        status.hasTempFiles = destination.isClientDrive && !isWholeDrive && Self.containsTempFiles(under: destination.backupURL)
        status.fileCheckedCount = fileChecked
        status.fileMismatchPaths = fileMismatches.sorted()
        status.fileMissingPaths = fileMissing.sorted()
        status.fileOutOfDatePaths = fileOutOfDate.sorted()
        status.filePendingCount = pendingFiles.count - filesComparedNow
        return status
    }

    struct PendingPair {
        var key: String
        var primary: URL
        var backup: URL
    }

    enum Comparison {
        case compared(matched: Bool, primary: FileStamp, backup: FileStamp, xxh64: String?)
        case unreadable(backupError: Error?)
        case changed
        case stopped
    }

    /// Hashes both copies, then re-reads their stamps so a file written to mid-read isn't judged.
    static func compare(_ p: PendingPair, shouldStop: @escaping () -> Bool) -> Comparison {
        guard let ps = FileStamp.of(p.primary) else { return .unreadable(backupError: nil) }
        guard let bs = FileStamp.of(p.backup) else {
            return .unreadable(backupError: ParityError.io("Stat \(p.backup.lastPathComponent)", errno))
        }
        let h1: UInt64
        do {
            h1 = try XXHash64.hashFile(p.primary, shouldStop: shouldStop)
        } catch is XXHash64.HashCancelled {
            return .stopped
        } catch {
            return .unreadable(backupError: nil)
        }
        let h2: UInt64
        do {
            h2 = try XXHash64.hashFile(p.backup, shouldStop: shouldStop)
        } catch is XXHash64.HashCancelled {
            return .stopped
        } catch {
            return .unreadable(backupError: error)
        }
        guard FileStamp.of(p.primary) == ps, FileStamp.of(p.backup) == bs else { return .changed }
        return .compared(matched: h1 == h2, primary: ps, backup: bs, xxh64: h1 == h2 ? h1.hex16 : nil)
    }

    /// Regular files under `root` that a sync copies, other than CR3s and the session database,
    /// outside the active settle window around `now`.
    static func otherSessionFiles(
        in root: URL,
        now: Date,
        settleWindow: TimeInterval,
        includeCaptureOneCaches: Bool = false,
        excludeSessionTrash: Bool = false
    ) -> [(String, URL, FileStamp)] {
        let root = root.standardizedFileURL
        let rootParts = root.pathComponents
        guard let e = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey],
            options: []
        ) else { return [] }
        let nowSecs = now.timeIntervalSince1970
        var out: [(String, URL, FileStamp)] = []
        for case let raw as URL in e {
            let rv = try? raw.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey])
            let url = raw.standardizedFileURL
            let parts = url.pathComponents
            guard parts.starts(with: rootParts), parts.count > rootParts.count else { continue }
            let relParts = Array(parts.dropFirst(rootParts.count))
            if rv?.isSymbolicLink == true {
                if rv?.isDirectory == true { e.skipDescendants() }
                continue
            }
            if rv?.isDirectory == true {
                if BackupExclusions.shouldSkipDirectory(
                    relativeComponents: relParts,
                    includeCaptureOneCaches: includeCaptureOneCaches,
                    excludeSessionTrash: excludeSessionTrash
                ) { e.skipDescendants() }
                continue
            }
            guard rv?.isRegularFile == true else { continue }
            let name = relParts.last ?? ""
            let ext = (name as NSString).pathExtension.lowercased()
            if ext == "cr3" || ext == "cosessiondb" || BackupExclusions.shouldSkipFile(name: name) { continue }
            // Online-only placeholders: hashing would download them (the sync skips them too).
            if ProjectScanner.isDataless(url) { continue }
            guard let stamp = FileStamp.of(url), stamp.size > 0 else { continue }
            let age = nowSecs - stamp.mtime
            guard age >= settleWindow || age < -settleWindow else { continue }
            out.append((relParts.joined(separator: "/"), url, stamp))
        }
        return out
    }

    /// True if any unfinished Parity temporary, partial, or staged-move file exists anywhere under `root`.
    static func containsTempFiles(under root: URL) -> Bool {
        let root = root.standardizedFileURL
        guard let e = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey],
            options: []
        ) else { return false }
        for case let raw as URL in e {
            let rv = try? raw.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey])
            if rv?.isSymbolicLink == true {
                if rv?.isDirectory == true { e.skipDescendants() }
                continue
            }
            guard rv?.isRegularFile == true else { continue }
            let name = raw.lastPathComponent
            if BackupExclusions.isParityTempFile(name: name) || BackupExclusions.isParityStagedMove(name: name) {
                return true
            }
        }
        return false
    }

    /// Weakest state of each frame across the given (connected) backups.
    public static func combinedFrames(_ statuses: [BackupStatus]) -> [String: BackupFrameState] {
        var out: [String: BackupFrameState] = [:]
        for s in statuses where s.isConnected {
            for (k, v) in s.frames { out[k] = out[k].map { combine($0, v) } ?? v }
        }
        return out
    }

    /// The weaker of two copies, except that a frame another drive already holds isn't "not copied".
    private static func combine(_ a: BackupFrameState, _ b: BackupFrameState) -> BackupFrameState {
        max(a, b) == .notCopied && min(a, b) != .notCopied ? .notOnEveryDrive : max(a, b)
    }
}

public enum WrapNotes {
    public static func format(
        project: ProjectSnapshot,
        days: [DayTimeline],
        gaps: [FrameGap],
        resolutions: [String: Set<ResolutionAction>],
        backups: [BackupStatus],
        clientHandoverStatuses: [String: ClientDriveHandoverStatus] = [:],
        proxyGracePeriod: TimeInterval = 90
    ) -> String {
        var lines: [String] = []
        let sessionNames = project.sessions.map(\.name).joined(separator: ", ")
        let dateFmt = DateFormatter()
        dateFmt.setLocalizedDateFormatFromTemplate("EEE d MMM yyyy")
        let dayRange: String = {
            let sorted = days.map(\.day).sorted()
            guard let first = sorted.first, let last = sorted.last else { return "" }
            return first == last ? dateFmt.string(from: first) : "\(dateFmt.string(from: first)) – \(dateFmt.string(from: last))"
        }()

        lines.append("Parity Wrap Report — \(sessionNames.isEmpty ? "Session" : sessionNames)\(dayRange.isEmpty ? "" : " (\(dayRange))")")

        // Frame counts
        let totalFrames = days.reduce(0) { $0 + $1.frames }
        let waivedFrames = days.reduce(0) { $0 + $1.waived }
        let verifiedFrames = totalFrames - days.reduce(0) { $0 + $1.unseen + $1.proxies + $1.exempt } - waivedFrames
        let exemptFrames = days.reduce(0) { $0 + $1.exempt }
        let uncheckedFrames = days.reduce(0) { $0 + $1.unseen }
        let settledProxies = project.stubs.filter { project.scannedAt.timeIntervalSince($0.modified) > proxyGracePeriod }.count
        let trashedCount = project.files.filter { $0.bucket == .trash && $0.health == .intact }.count

        var frameLine = "Frames: \(totalFrames.formatted()) total"
        if verifiedFrames > 0 || exemptFrames == 0 { frameLine += " · \(verifiedFrames.formatted()) verified on cards" }
        if exemptFrames > 0 {
            // Name the count only when other sessions here are still being verified.
            frameLine += uncheckedFrames + waivedFrames > 0
                ? " · \(exemptFrames.formatted()) with card verification skipped"
                : " · card verification skipped"
        }
        if uncheckedFrames > 0 { frameLine += " · \(uncheckedFrames.formatted()) unchecked" }
        if waivedFrames > 0 { frameLine += " · \(waivedFrames.formatted()) not verified (card wiped)" }
        if trashedCount > 0 { frameLine += " · \(trashedCount.formatted()) in Trash" }
        lines.append(frameLine)

        // Per-body breakdown
        var perBody: [String: Int] = [:]
        for d in days {
            for lane in d.lanes { perBody[lane.label, default: 0] += lane.frames }
        }
        if !perBody.isEmpty {
            let bodySummary = perBody.keys.sorted().map { "\($0) (\(perBody[$0, default: 0].formatted()))" }.joined(separator: ", ")
            lines.append("Cameras: \(bodySummary)")
        }

        // Issues
        var issues: [String] = []
        if settledProxies > 0 {
            issues.append("\(settledProxies.formatted()) incomplete \(settledProxies == 1 ? "file" : "files") remaining")
        }
        let gapMissing = gaps.reduce(0) { $0 + $1.missingCount }
        if gapMissing > 0 {
            issues.append("\(gapMissing.formatted()) dropped \(gapMissing == 1 ? "frame" : "frames") across \(gaps.count.formatted()) \(gaps.count == 1 ? "gap" : "gaps")")
        }
        if !project.damaged.isEmpty {
            issues.append("\(project.damaged.count.formatted()) damaged \(project.damaged.count == 1 ? "file" : "files")")
        }
        if !project.offline.isEmpty {
            issues.append("\(project.offline.count.formatted()) online-only \(project.offline.count == 1 ? "file" : "files")")
        }
        lines.append("Issues: \(issues.isEmpty ? "None" : issues.joined(separator: ", "))")

        // Actions taken in this project
        let projectKeys = Set(project.files.compactMap { $0.key?.description })
        let repaired = projectKeys.filter { resolutions[$0]?.contains(.repaired) == true }.count
        let recovered = projectKeys.filter { resolutions[$0]?.contains(.recovered) == true }.count
        if repaired > 0 || recovered > 0 {
            var actions: [String] = []
            if repaired > 0 { actions.append("\(repaired.formatted()) \(repaired == 1 ? "proxy" : "proxies") repaired") }
            if recovered > 0 { actions.append("\(recovered.formatted()) missing \(recovered == 1 ? "frame" : "frames") recovered") }
            lines.append("Actions: \(actions.joined(separator: ", "))")
        }

        // External backup drives (CR3)
        if !backups.isEmpty {
            lines.append("Backups (CR3):")
            for b in backups {
                let roleTag = b.destination.isClientDrive ? " [Client Drive]" : ""
                defer {
                    if b.isConnected && b.isOnSessionDrive { lines[lines.count - 1] += " — same drive as the session" }
                }
                if !b.isConnected {
                    let label = (b.unavailableReason ?? .driveNotConnected).shortLabel.lowercased()
                    lines.append("  • \(b.destination.volumeName)\(roleTag): \(label)")
                } else if b.isHashVerified && !b.hasBackupOnlyCaptures {
                    lines.append("  • \(b.destination.volumeName)\(roleTag): \(b.matchedCount.formatted())/\(b.primaryCR3Count.formatted()) intact (xxHash64 verified)")
                } else if b.isComplete && !b.hasBackupOnlyCaptures {
                    lines.append("  • \(b.destination.volumeName)\(roleTag): \(b.matchedCount.formatted())/\(b.primaryCR3Count.formatted()) intact")
                } else {
                    var details: [String] = []
                    if b.driveFailing { details.append("repeated I/O errors — drive may be failing") }
                    if b.isWholeDrive { details.append("whole drive — not synced") }
                    if b.missingCount > 0 { details.append("\(b.missingCount.formatted()) missing") }
                    if b.fileMissingCount > 0 { details.append("\(b.fileMissingCount.formatted()) other \(b.fileMissingCount == 1 ? "file" : "files") missing") }
                    if b.fileOutOfDateCount > 0 { details.append("\(b.fileOutOfDateCount.formatted()) other \(b.fileOutOfDateCount == 1 ? "file" : "files") out of date") }
                    if b.damagedCount > 0 { details.append("\(b.damagedCount.formatted()) damaged") }
                    if b.hashMismatchCount > 0 { details.append("\(b.hashMismatchCount.formatted()) CR3 checksum mismatch") }
                    if b.fileMismatchCount > 0 { details.append("\(b.fileMismatchCount.formatted()) other \(b.fileMismatchCount == 1 ? "file" : "files") checksum mismatch") }
                    if b.hashReadErrorCount > 0 { details.append("\(b.hashReadErrorCount.formatted()) unreadable") }
                    if b.backupOnlyCount > 0 { details.append("\(b.backupOnlyCount.formatted()) backup-only") }
                    let suffix = details.isEmpty ? "" : " (\(details.joined(separator: ", ")))"
                    lines.append("  • \(b.destination.volumeName)\(roleTag): \(b.matchedCount.formatted())/\(b.primaryCR3Count.formatted()) copied\(suffix)")
                }
            }
            let clientBackups = backups.filter { $0.destination.isClientDrive }
            if !clientBackups.isEmpty {
                let iso = ISO8601DateFormatter()
                iso.formatOptions = [.withInternetDateTime]
                lines.append("Client Drive Handover:")
                for b in clientBackups {
                    if let handover = clientHandoverStatuses[b.destination.id] {
                        let when = iso.string(from: handover.checkedAt)
                        if handover.isReady {
                            lines.append("  • \(b.destination.volumeName): Ready to hand over (confirmed \(when))")
                        } else {
                            lines.append("  • \(b.destination.volumeName): Not ready (checked \(when)) — \(handover.blockers.joined(separator: "; "))")
                        }
                    } else {
                        lines.append("  • \(b.destination.volumeName): Not confirmed yet")
                    }
                }
            }
        }

        return lines.joined(separator: "\n")
    }

    /// Suggested filename for an exported Markdown wrap report, e.g. `ShootA-wrap-report-2026-12-23.md`.
    public static func suggestedReportFilename(sessions: [SessionRef], date: Date = Date()) -> String {
        let rawName = sessions.first?.name ?? "Parity-Session"
        let safe = rawName
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let stem = safe.isEmpty ? "Parity-Session" : safe
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy-MM-dd"
        return "\(stem)-wrap-report-\(df.string(from: date)).md"
    }

    /// Structured Markdown wrap & checksum report suitable for client/agency handoff or archiving.
    public static func formatMarkdownReport(
        project: ProjectSnapshot,
        days: [DayTimeline],
        gaps: [FrameGap],
        resolutions: [String: Set<ResolutionAction>],
        backups: [BackupStatus],
        clientHandoverStatuses: [String: ClientDriveHandoverStatus] = [:],
        proxyGracePeriod: TimeInterval = 90,
        generatedAt: Date = Date()
    ) -> String {
        let sessionNames = project.sessions.map(\.name).joined(separator: ", ")
        let dateFmt = DateFormatter()
        dateFmt.setLocalizedDateFormatFromTemplate("EEE d MMM yyyy")
        let dayRange: String = {
            let sorted = days.map(\.day).sorted()
            guard let first = sorted.first, let last = sorted.last else { return "—" }
            return first == last ? dateFmt.string(from: first) : "\(dateFmt.string(from: first)) – \(dateFmt.string(from: last))"
        }()

        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]

        let totalFrames = days.reduce(0) { $0 + $1.frames }
        let waivedFrames = days.reduce(0) { $0 + $1.waived }
        let verifiedFrames = totalFrames - days.reduce(0) { $0 + $1.unseen + $1.proxies + $1.exempt } - waivedFrames
        let exemptFrames = days.reduce(0) { $0 + $1.exempt }
        let uncheckedFrames = days.reduce(0) { $0 + $1.unseen }
        let settledProxies = project.stubs.filter { project.scannedAt.timeIntervalSince($0.modified) > proxyGracePeriod }.count
        let trashedCount = project.files.filter { $0.bucket == .trash && $0.health == .intact }.count

        var lines: [String] = []
        lines.append("# Parity Wrap Report — \(sessionNames.isEmpty ? "Session" : sessionNames)")
        lines.append("")
        lines.append("- **Generated:** \(iso.string(from: generatedAt))")
        lines.append("- **Shoot Days:** \(dayRange)")
        if !project.sessions.isEmpty {
            lines.append("- **Sessions:** \(project.sessions.map { "`\($0.url.path)`" }.joined(separator: ", "))")
        }
        lines.append("")

        lines.append("## Session Summary")
        lines.append("")
        lines.append("| Metric | Count |")
        lines.append("|---|---:|")
        lines.append("| Total frames | \(totalFrames.formatted()) |")
        if verifiedFrames > 0 || exemptFrames == 0 {
            lines.append("| Verified on cards | \(verifiedFrames.formatted()) |")
        }
        if exemptFrames > 0 {
            lines.append("| Card verification skipped | \(exemptFrames.formatted()) |")
        }
        if uncheckedFrames > 0 {
            lines.append("| Unchecked | \(uncheckedFrames.formatted()) |")
        }
        if waivedFrames > 0 {
            lines.append("| Not verified (card wiped) | \(waivedFrames.formatted()) |")
        }
        if trashedCount > 0 {
            lines.append("| In Trash | \(trashedCount.formatted()) |")
        }

        let projectKeys = Set(project.files.compactMap { $0.key?.description })
        let repaired = projectKeys.filter { resolutions[$0]?.contains(.repaired) == true }.count
        let recovered = projectKeys.filter { resolutions[$0]?.contains(.recovered) == true }.count
        if repaired > 0 { lines.append("| Proxies repaired | \(repaired.formatted()) |") }
        if recovered > 0 { lines.append("| Missing frames recovered | \(recovered.formatted()) |") }
        lines.append("")

        var perBody: [String: Int] = [:]
        for d in days {
            for lane in d.lanes { perBody[lane.label, default: 0] += lane.frames }
        }
        if !perBody.isEmpty {
            lines.append("### Cameras")
            lines.append("")
            lines.append("| Camera | Frames |")
            lines.append("|---|---:|")
            for label in perBody.keys.sorted() {
                lines.append("| \(label) | \(perBody[label, default: 0].formatted()) |")
            }
            lines.append("")
        }

        var issues: [String] = []
        if settledProxies > 0 {
            issues.append("\(settledProxies.formatted()) incomplete \(settledProxies == 1 ? "file" : "files") remaining")
        }
        let gapMissing = gaps.reduce(0) { $0 + $1.missingCount }
        if gapMissing > 0 {
            issues.append("\(gapMissing.formatted()) dropped \(gapMissing == 1 ? "frame" : "frames") across \(gaps.count.formatted()) \(gaps.count == 1 ? "gap" : "gaps")")
        }
        if !project.damaged.isEmpty {
            issues.append("\(project.damaged.count.formatted()) damaged \(project.damaged.count == 1 ? "file" : "files")")
        }
        if !project.offline.isEmpty {
            issues.append("\(project.offline.count.formatted()) online-only \(project.offline.count == 1 ? "file" : "files")")
        }
        lines.append("### Issues")
        lines.append("")
        if issues.isEmpty {
            lines.append("None.")
        } else {
            for issue in issues { lines.append("- \(issue)") }
        }
        lines.append("")

        if !backups.isEmpty {
            lines.append("## Backup Drives & Checksums")
            lines.append("")
            lines.append("| Drive | Mode | CR3 Coverage | Checksums | Free Space | Status |")
            lines.append("|---|---|---|---|---|---|")
            for b in backups {
                let mode = b.destination.isClientDrive
                    ? "Client Drive"
                    : (b.destination.syncMode == .sync ? "Sync" : "Verify Only")
                let free = b.isConnected ? (b.spaceStatus?.formattedAvailable ?? "—") : "—"
                if !b.isConnected {
                    let label = (b.unavailableReason ?? .driveNotConnected).shortLabel
                    lines.append("| \(b.destination.volumeName) | \(mode) | — | — | — | \(label) |")
                    continue
                }
                let coverage = "\(b.matchedCount.formatted())/\(b.primaryCR3Count.formatted())"
                let checksums: String
                if b.checksumMismatchCount > 0 {
                    checksums = "\(b.checksumMismatchCount.formatted()) mismatch"
                } else if b.hashReadErrorCount > 0 {
                    checksums = "\(b.hashReadErrorCount.formatted()) unreadable"
                } else if b.isHashVerified {
                    checksums = "xxHash64 verified (\(b.checksumCheckedCount.formatted()))"
                } else if b.checksumCheckedCount > 0 {
                    checksums = "\(b.checksumCheckedCount.formatted()) checked, \(b.checksumPendingCount.formatted()) pending"
                } else {
                    checksums = "Not checked"
                }
                var notes: [String] = []
                if b.driveFailing { notes.append("Repeated I/O errors — drive may be failing") }
                if b.isWholeDrive { notes.append("Whole drive — not synced") }
                if b.missingCount > 0 { notes.append("\(b.missingCount.formatted()) missing") }
                if b.fileMissingCount > 0 { notes.append("\(b.fileMissingCount.formatted()) other \(b.fileMissingCount == 1 ? "file" : "files") missing") }
                if b.fileOutOfDateCount > 0 { notes.append("\(b.fileOutOfDateCount.formatted()) other \(b.fileOutOfDateCount == 1 ? "file" : "files") out of date") }
                if b.damagedCount > 0 { notes.append("\(b.damagedCount.formatted()) damaged") }
                if b.checksumMismatchCount > 0 { notes.append("\(b.checksumMismatchCount.formatted()) checksum \(b.checksumMismatchCount == 1 ? "mismatch" : "mismatches")") }
                if b.hashReadErrorCount > 0 { notes.append("\(b.hashReadErrorCount.formatted()) unreadable") }
                if b.backupOnlyCount > 0 { notes.append("\(b.backupOnlyCount.formatted()) backup-only") }
                if b.isOnSessionDrive { notes.append("Same drive as session") }
                if let spaceWarn = b.spaceStatus?.warningText { notes.append(spaceWarn) }
                let statusText = notes.isEmpty && b.isComplete ? "Intact" : (notes.isEmpty ? "Incomplete" : notes.joined(separator: "; "))
                lines.append("| \(b.destination.volumeName) | \(mode) | \(coverage) | \(checksums) | \(free) | \(statusText) |")
            }
            lines.append("")

            let clientBackups = backups.filter { $0.destination.isClientDrive }
            if !clientBackups.isEmpty {
                lines.append("### Client Drive Handover")
                lines.append("")
                for b in clientBackups {
                    if let handover = clientHandoverStatuses[b.destination.id] {
                        let when = iso.string(from: handover.checkedAt)
                        if handover.isReady {
                            lines.append("- **\(b.destination.volumeName):** Ready to hand over (confirmed \(when)).")
                        } else {
                            lines.append("- **\(b.destination.volumeName):** Not ready to hand over (checked \(when)):")
                            for blocker in handover.blockers {
                                lines.append("  - \(blocker)")
                            }
                        }
                    } else {
                        lines.append("- **\(b.destination.volumeName):** Handover not yet confirmed.")
                    }
                }
                lines.append("")
            }
        }

        return lines.joined(separator: "\n")
    }
}

extension BackupStatus {
    /// A status built directly, for previews and tests. Real statuses come from `BackupVerifier.check`.
    public init(
        destination: BackupDestination, isConnected: Bool, primaryCR3Count: Int, matchedCount: Int,
        missingCount: Int, damagedCount: Int = 0, hashCheckedCount: Int, hashMismatchCount: Int = 0,
        checkedAt: Date = Date(), lastHashVerifiedAt: Date? = nil
    ) {
        self.init(
            destination: destination, isConnected: isConnected, primaryCR3Count: primaryCR3Count,
            matchedCount: matchedCount, missingCount: missingCount, damagedCount: damagedCount,
            hashCheckedCount: hashCheckedCount, hashMismatchCount: hashMismatchCount, checkedAt: checkedAt,
            // Passing a parameter this initialiser lacks makes the call resolve to the memberwise one.
            lastHashVerifiedAt: lastHashVerifiedAt, hashInterrupted: false
        )
    }
}
