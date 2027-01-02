import AppKit
import Observation
import ParityCompanionProtocol
import ParityCore
import UniformTypeIdentifiers

@MainActor @Observable
final class CardModel: Identifiable {
    enum Phase: Equatable {
        case scanning(done: Int, total: Int)
        case working(label: String, done: Int, total: Int)
        case ready
        case ejecting
        case failed(String)
    }

    let ref: CardRef
    var files: [CardFile] = []
    var otherMedia: [CardMediaFile] = []
    var scanHadErrors = false
    var report: CardReport?
    var phase: Phase = .scanning(done: 0, total: 0)
    var errors: [String] = []
    var ejectError: String?
    var lastResult: String?
    var lastRecoveredURLs: [URL] = []
    nonisolated var id: String { ref.id }

    init(ref: CardRef) { self.ref = ref }

    var isBusy: Bool {
        switch phase {
        case .scanning, .working, .ejecting: return true
        default: return false
        }
    }
}

@MainActor @Observable
final class AppModel {
    let settings = AppSettings()
    let captureOne = CaptureOneMonitor()
    let companion = CompanionServer()
    @ObservationIgnored let updater = Updater()
    @ObservationIgnored private(set) var store: IndexStore?
    @ObservationIgnored private(set) var op: Operator?
    @ObservationIgnored private var volumes: VolumeMonitor?
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var knownStubs = Set<String>()
    @ObservationIgnored private var didInitialScan = false
    @ObservationIgnored private var activeRescanTask: Task<Void, Never>?
    /// A full scan was requested (startup, session change, lost events, safety interval, polling).
    @ObservationIgnored private var fullScanPending = false
    /// FSEvents changes waiting to be applied incrementally.
    @ObservationIgnored private var pendingChanges: [FileChange] = []
    @ObservationIgnored private var watcher: FileWatcher?
    @ObservationIgnored private var lastFullScan: Date?
    @ObservationIgnored private var lastScannedRoots: [String] = []
    /// Some watched folder is on a network or cloud volume where FSEvents can miss changes: poll it.
    @ObservationIgnored private var pollingRequired = false
    @ObservationIgnored private var graceTimer: Timer?
    @ObservationIgnored private var idleBackupTimer: Timer?
    #if DEBUG
    @ObservationIgnored private var lastConsistencyCheck = Date.distantPast
    #endif
    /// Even with FSEvents, re-read everything this often in case an event was missed.
    static let safetyScanInterval: TimeInterval = 5 * 60
    /// When external backups were last checked, and for which sessions (see `backupsAreStale`).
    @ObservationIgnored private var lastBackupRefresh: Date?
    @ObservationIgnored private var isRefreshingBackups = false
    @ObservationIgnored private var lastBackupSessionIDs: Set<String> = []
    /// Watches connected drives for a backup of an active session appearing.
    @ObservationIgnored private var driveWatcher: FileWatcher?
    @ObservationIgnored private var driveChangeTask: Task<Void, Never>?
    /// Backup drives are re-checked on mount/unmount, on settings changes, at wrap, when the watched sessions
    /// change and when a copy of one appears on a drive; otherwise at most this often, so spinning drives and NAS shares can idle.
    static let backupRefreshInterval: TimeInterval = 10 * 60
    /// Background backups and checksums start once no new frames have arrived for this long...
    var autoVerifyIdleDelay: TimeInterval {
        #if DEBUG
        if let v = ProcessInfo.processInfo.environment["PARITY_AUTO_VERIFY_DELAY"].flatMap(Double.init) { return v }
        #endif
        return BackupIdleDelay.clamped(settings.autoBackupIdleDelay)
    }
    /// ...and, after a run that finished but left frames unhashed (unreadable files), wait this long
    /// before trying the same frames again.
    static let autoVerifyRetryInterval: TimeInterval = 15 * 60

    var storeError: String?
    var project: ProjectSnapshot?
    var days: [DayTimeline] = []
    var requests: [CardRequest] = []
    var gaps: [FrameGap] = []
    var resolutions: [String: Set<ResolutionAction>] = [:]
    var cards: [CardModel] = []
    /// Card verification is turned off for a session being watched.
    private(set) var cardChecksSkipped = false
    var isScanningProject = false
    var projectProgress: ProjectScanner.Progress?
    var c1Session: SessionRef?
    /// Non-nil when Capture One currently has a backup session open instead of the master session.
    var wrongSessionAlert: BackupSessionGuard.WrongSessionMatch?
    /// Non-nil when the volume holding the active master session is running low on free space.
    var primarySpaceWarning: (volumeName: String, status: VolumeSpaceStatus)?
    @ObservationIgnored private var notifiedSpaceSeverity: [String: VolumeSpaceStatus.Severity] = [:]
    /// Raw session Capture One currently reports as open (including a blocked backup session).
    @ObservationIgnored private var rawCaptureOneSessionURL: URL?
    @ObservationIgnored private var lastNotifiedWrongSessionPath: String?
    /// External-volume sessions the operator explicitly dismissed as standalone masters during this run.
    @ObservationIgnored private var dismissedExternalSessionPaths: Set<String> = []
    @ObservationIgnored private var notifiedBackupOnlyKeys: [String: Set<String>] = [:]
    var isRecoveringBackupCaptures = false
    var pendingPurges: [String] = []
    var reviewCardID: String?
    var trialSyncDestinationID: String?
    var isPlanningTrialSync = false

    var backupSuggestions: [BackupSuggestion] = []
    /// Drives formatted moments ago, offered as backups until they're used, dismissed or ejected.
    /// Kept apart because `refreshBackups` rebuilds `backupSuggestions` from what it discovers.
    private var freshDriveSuggestions: [BackupSuggestion] = []
    var backupStatuses: [BackupStatus] = []
    var isVerifyingBackups = false
    var isSyncingBackups = false
    var isAutoSyncing = false
    /// Live per-destination sync progress keyed by `BackupDestination.id` (supports sequential and simultaneous fan-out).
    var backupSyncProgressByDestination: [String: BackupSyncProgress] = [:]
    var backupSyncResults: [String: BackupSyncResult] = [:]
    var pendingBackupPlans: [String: BackupSyncPlan] = [:]
    var backupSyncNotice: String?
    var backupSyncNoticeAt: Date?
    var backupSyncNoticeIsWarning = false
    /// What went wrong in the run `backupSyncNotice` describes.
    var backupSyncIssues: [BackupIssue] = []
    var backupSyncPaused = false
    var backupPermissionDenied = false
    /// Outcome of the last checksum run ("All 1,823 checksums match").
    var backupVerifyResult: BackupChecksumSummary?
    var backupVerifyResultAt: Date?
    private var notifiedBackupMismatches = 0
    private var slowDriveAlerts = SlowDriveAlerts()
    var backupVerifyProgress: (destinationID: String, volumeName: String, done: Int, total: Int)?
    /// The running checksum pass was started automatically while shooting was idle.
    var isAutoVerifying = false
    /// True while a throttled background backup pass is running during continuous shooting.
    var isBackgroundBackupRunning = false
    /// When the most recent backup sync pass completed (shown alongside background backup status).
    var lastCompletedBackupAt: Date?
    /// Tracks continuous shooting vs idle pauses to enforce the 10-minute background backup cap.
    @ObservationIgnored private var backupSchedule = BackgroundBackupSchedule()
    /// Active run mode while `isSyncingBackups` is true (`nil` when idle).
    @ObservationIgnored private var activeBackupRunMode: BackupRunMode?
    /// Shared bandwidth limiter for an in-flight throttled background pass; lifted immediately if shooting pauses.
    @ObservationIgnored private var activeBackgroundLimiter: IOBandwidthLimiter?
    /// When a session frame or file last arrived or changed (shooting / export activity).
    private var lastFrameActivity: Date {
        get { backupSchedule.lastFrameActivity }
        set { backupSchedule.noteActivity(at: newValue) }
    }
    /// Maximum time shooting can continue without a completed backup pass before a throttled copy starts.
    var backgroundBackupMaxWait: TimeInterval {
        #if DEBUG
        if let v = ProcessInfo.processInfo.environment["PARITY_BACKGROUND_BACKUP_MAX_WAIT"].flatMap(Double.init) { return max(1, v) }
        #endif
        return BackgroundBackupSchedule.defaultMaxWaitSeconds
    }
    private var autoVerifyStop: StopFlag?
    private var activeSyncGate: ExecutionGate?
    private let backupPowerGuard = PowerAssertionGuard()
    private var lastAutoVerify: (at: Date, pending: Int)?
    private var lastAutoSync: Date?
    var wrapNotesCopied = false
    var wrapReportExported = false
    /// Copy Wrap Report is refreshing backups (and checksums, if that's on) before copying.
    var isPreparingWrapNotes = false
    /// Latest wrap handover confirmation per client drive ID; cleared whenever the session or drive changes.
    var clientHandoverStatuses: [String: ClientDriveHandoverStatus] = [:]
    var isCheckingClientHandover = false

    @ObservationIgnored var onOpenSettings: (() -> Void)?
    @ObservationIgnored var onOpenMissingReview: (() -> Void)?
    @ObservationIgnored var onOpenTrialSync: (() -> Void)?

    #if DEBUG
    /// Unbuffered (stderr), so lines survive the app being killed during a scripted test run.
    nonisolated static func debugLog(_ message: String) {
        FileHandle.standardError.write(Data(("Parity: " + message + "\n").utf8))
    }
    #endif

    /// Where the index database and audit log live. Debug builds can point elsewhere with
    /// PARITY_SUPPORT_DIR so test runs never touch the real ones.
    nonisolated static var supportDirectory: URL {
        #if DEBUG
        if let dir = ProcessInfo.processInfo.environment["PARITY_SUPPORT_DIR"] {
            return URL(fileURLWithPath: dir, isDirectory: true)
        }
        // Xcode Previews get a throwaway index, never the real one.
        if isRunningForPreviews {
            return FileManager.default.temporaryDirectory.appendingPathComponent("ParityPreviews", isDirectory: true)
        }
        #endif
        return IndexStore.defaultDirectory
    }

    /// True inside Xcode Previews, which must never touch real settings, data or the Keychain.
    nonisolated static var isRunningForPreviews: Bool {
        ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] == "1"
    }

    func showSettings() {
        onOpenSettings?()
    }

    func showMissingReview(for card: CardModel) {
        reviewCardID = card.id
        onOpenMissingReview?()
    }

    func showTrialSync(for destinationID: String? = nil) {
        if let destinationID {
            trialSyncDestinationID = destinationID
        } else if trialSyncDestinationID == nil {
            trialSyncDestinationID = heldBackupPlans.first?.destination.id
                ?? pendingBackupPlans.values.first(where: { !$0.isEmpty })?.destination.id
                ?? activeSyncDestinations.first?.id
        }
        onOpenTrialSync?()
        let needsPlan = trialSyncDestinationID.map { pendingBackupPlans[$0] == nil } ?? pendingBackupPlans.isEmpty
        if needsPlan && !isPlanningTrialSync {
            Task { await refreshTrialSyncPlans() }
        }
    }

    func refreshTrialSyncPlans() async {
        guard !isPlanningTrialSync else { return }
        isPlanningTrialSync = true
        defer { isPlanningTrialSync = false }
        await previewBackupSync()
    }

    var isStoreAvailable: Bool { storeError == nil && store != nil && op != nil }

    init() {
        openStore()
    }

    @discardableResult
    private func openStore() -> Bool {
        do {
            let s = try IndexStore(directory: Self.supportDirectory)
            store = s
            op = Operator(store: s, audit: AuditLog(directory: Self.supportDirectory))
            storeError = nil
            let logs = Self.transferLogsDirectory
            Task.detached(priority: .background) { TransferLog.prune(root: logs, keepingDays: Self.transferLogRetentionDays) }
            return true
        } catch {
            store = nil
            op = nil
            storeError = error.localizedDescription
            return false
        }
    }

    func retryOpenStore() {
        guard openStore() else { return }
        pendingPurges = store?.pendingPurges() ?? []
        if !captureOne.isRunning { flushPendingPurges() }
        Task {
            await rescanProject()
            await refreshBackups(verifyHash: false)
        }
    }

    func revealSupportFolder() {
        let dir = Self.supportDirectory
        let target = FileManager.default.fileExists(atPath: dir.path) ? dir : dir.deletingLastPathComponent()
        NSWorkspace.shared.activateFileViewerSelecting([target])
    }

    // MARK: Lifecycle

    func start() {
        #if DEBUG
        // Dev builds never register themselves as login items.
        if ProcessInfo.processInfo.environment["PARITY_UNREGISTER_LOGIN"] != nil { LaunchAtLogin.set(false); exit(0) }
        #else
        if settings.consumeFirstLaunch() { LaunchAtLogin.set(true) }
        #endif
        Diagnostics.start(enabled: settings.sendDiagnostics)
        Notifier.requestAuthorization()

        captureOne.onLaunch = { [weak self] in
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(2))
                await self?.rescanProject()
            }
        }
        captureOne.onTerminate = { [weak self] in
            guard let self else { return }
            self.rawCaptureOneSessionURL = nil
            self.wrongSessionAlert = nil
            self.lastNotifiedWrongSessionPath = nil
            self.flushPendingPurges()
            Task { if await self.clearUntouchedSession() { await self.rescanProject() } }
        }
        volumes = VolumeMonitor(
            onMount: { [weak self] url in self?.volumeMounted(url) },
            onUnmount: { [weak self] url in self?.volumeUnmounted(url) })
        for ref in CardDiscovery.mountedCards() { addCard(ref) }

        pendingPurges = store?.pendingPurges() ?? []
        if !captureOne.isRunning { flushPendingPurges() }

        watcher = FileWatcher { [weak self] batch in
            Task { @MainActor [weak self] in self?.enqueue(batch) }
        }
        driveWatcher = FileWatcher { [weak self] batch in
            Task { @MainActor [weak self] in self?.drivesChanged(batch) }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.backgroundTick() }
        }
        scheduleIdleBackupTimer()
        startCompanion()
        Task { await rescanProject() }
    }

    /// Every 20 s: follow Capture One's open session, and fall back to a full scan when FSEvents can't
    /// be relied on. On local disks file changes arrive through `enqueue` instead.
    private func backgroundTick() {
        startAutoBackupWorkIfIdle()
        checkPrimaryVolumeSpace()
        // Keep watching Capture One during manual syncs too so opening a backup session mid-sync
        // surfaces the wrong-session alert and cancels the run immediately.
        if isSyncingBackups && !isAutoSyncing {
            Task { await refreshCaptureOneSessionState() }
            return
        }
        // An automatic backup/checksum pass yields to scanning: a rescan is how polled (network) sessions
        // notice new frames, which is what pauses it.
        guard !isScanningProject, !cards.contains(where: \.isBusy),
              (!isVerifyingBackups || isAutoVerifying),
              (!isSyncingBackups || isAutoSyncing) else { return }
        Task {
            let roots = await currentRoots().map(\.standardizedFileURL.path)
            let safetyDue = lastFullScan.map { Date().timeIntervalSince($0) >= Self.safetyScanInterval } ?? true
            let watching = !(watcher?.paths.isEmpty ?? true)
            if roots != lastScannedRoots || pollingRequired || safetyDue || !watching {
                await rescanProject()
            } else if let project, backupsAreStale(for: project), !isRefreshingBackups,
                      !isSyncingBackups, !isVerifyingBackups {
                isRefreshingBackups = true
                await refreshBackups(verifyHash: false)
                isRefreshingBackups = false
            }
        }
    }

    private func enqueue(_ batch: [FileChange]) {
        guard !batch.isEmpty else { return }
        let hasSessionActivity = batch.contains { change in
            let parts = change.path.split(separator: "/").map(String.init)
            if let last = parts.last, BackupExclusions.shouldSkipFile(name: last) { return false }
            if BackupExclusions.shouldSkipDirectory(relativeComponents: parts) { return false }
            return !parts.contains("Cache")
        }
        if hasSessionActivity {
            recordFrameActivity()
            if let mode = activeBackupRunMode, backupSchedule.shouldCancelOnNewFrame(activeMode: mode) {
                activeSyncGate?.cancel()
            }
        }
        pendingChanges += batch
        if activeRescanTask == nil { Task { await runUpdates() } }
    }

    /// Looks for new backups shortly after a copy of an active session appears on a connected drive.
    private func drivesChanged(_ batch: [FileChange]) {
        guard driveChangeTask == nil else { return }
        let existing = settings.backupDestinations
        guard batch.contains(where: { BackupDiscovery.mayRevealBackup($0, of: sessions, existing: existing) }) else { return }
        driveChangeTask = Task {
            // A copy creates the session's folder first and its database a moment later.
            try? await Task.sleep(for: .seconds(3))
            driveChangeTask = nil
            while isRefreshingBackups { try? await Task.sleep(for: .seconds(1)) }
            isRefreshingBackups = true
            await refreshBackups(verifyHash: false)
            isRefreshingBackups = false
        }
    }

    // MARK: Derived state

    var sessions: [SessionRef] { project?.sessions ?? [] }
    var stubs: [SessionFile] { project?.stubs ?? [] }

    /// Active primary session to reveal in Finder (follows Capture One first, else first watched session).
    var activeSession: SessionRef? {
        if let c1Session, sessions.contains(where: { $0.id == c1Session.id }) { return c1Session }
        return sessions.first
    }

    /// Proxy stubs that have remained unreplaced past the configured grace period.
    var settledStubs: [SessionFile] {
        guard let project else { return [] }
        let grace = settings.proxyGracePeriod
        return project.stubs.filter { project.scannedAt.timeIntervalSince($0.modified) > grace }
    }

    /// Proxy stubs modified within the grace period (transfers still in flight).
    var transferringStubs: [SessionFile] {
        guard let project else { return [] }
        let grace = settings.proxyGracePeriod
        return project.stubs.filter { project.scannedAt.timeIntervalSince($0.modified) <= grace }
    }

    /// Configured external backup destinations for currently active sessions.
    var activeBackupDestinations: [BackupDestination] {
        let ids = Set(sessions.map(\.id))
        return settings.backupDestinations.filter { ids.contains($0.primarySessionID) }.uniquedByID()
    }

    /// Bumped when clock notices are dismissed or restored, so views re-read the stored dismissals.
    private var clockDismissalVersion = 0

    private var clockDismissals: [String: Double] {
        _ = clockDismissalVersion
        return store?.clockDismissals(sessionIDs: sessions.map(\.id)) ?? [:]
    }

    /// Bodies whose clocks Parity is compensating for (all of them, dismissed or not).
    var significantClocks: [BodyClock] {
        (project?.clock.bodies.values.filter(\.isSignificant) ?? []).sorted { $0.label < $1.label }
    }

    /// Clock notices to show: those not dismissed for this session at about their current offset.
    var clockNotes: [BodyClock] {
        let dismissed = clockDismissals
        return significantClocks.filter { !$0.staysDismissed(dismissedOffset: dismissed[$0.body]) }
    }

    /// Clock notices currently hidden for this session.
    var hiddenClockNoteCount: Int { significantClocks.count - clockNotes.count }

    /// Hides a camera's clock notice for the current session. Correction still applies.
    func dismissClockNote(_ clock: BodyClock) {
        store?.dismissClockNotice(body: clock.body, offset: clock.offset, sessionIDs: sessions.map(\.id))
        clockDismissalVersion += 1
    }

    /// Shows dismissed clock notices for the current session again.
    func restoreClockNotes() {
        store?.restoreClockNotices(sessionIDs: sessions.map(\.id))
        clockDismissalVersion += 1
    }

    enum StatusIcon: Equatable {
        case idle
        case active
        case busy
        case warning
        case alert
    }

    var statusIcon: StatusIcon {
        if !settledStubs.isEmpty || wrongSessionAlert != nil || hasBackupOnlyCaptures { return .alert }
        if cards.contains(where: \.isBusy) || isVerifyingBackups || isSyncingBackups || isRecoveringBackupCaptures { return .busy }
        if settings.detectDroppedFrames && !gaps.isEmpty { return .warning }
        if sessions.isEmpty { return .idle }
        return .active
    }

    var hasBackupOnlyCaptures: Bool {
        backupStatuses.contains { $0.isConnected && $0.hasBackupOnlyCaptures }
            || pendingBackupPlans.values.contains(where: \.requiresBackupOnlyConfirmation)
    }

    /// Unified per-destination warning for backup-only captures detected during verification or sync planning.
    struct BackupOnlyWarning: Identifiable, Hashable {
        var id: String { destination.id }
        var destination: BackupDestination
        var primaryRoot: URL
        var captures: [BackupOnlyCapture]
        var heldPlan: BackupSyncPlan?
    }

    var backupOnlyWarnings: [BackupOnlyWarning] {
        var byID: [String: BackupOnlyWarning] = [:]
        let sessionsByID = Dictionary(uniqueKeysWithValues: sessions.map { ($0.id, $0) })

        for status in backupStatuses where status.isConnected && status.hasBackupOnlyCaptures {
            let primaryRoot = sessionsByID[status.destination.primarySessionID]?.url
                ?? URL(fileURLWithPath: status.destination.primarySessionID, isDirectory: true)
            let held = pendingBackupPlans[status.destination.id]
            byID[status.destination.id] = BackupOnlyWarning(
                destination: status.destination,
                primaryRoot: primaryRoot,
                captures: status.backupOnlyCaptures,
                heldPlan: (held?.requiresBackupOnlyConfirmation == true) ? held : nil
            )
        }

        for plan in pendingBackupPlans.values where plan.requiresBackupOnlyConfirmation {
            let destID = plan.destination.id
            if var existing = byID[destID] {
                existing.heldPlan = plan
                byID[destID] = existing
            } else {
                let captures = plan.backupOnlyCaptureArchives.compactMap { item -> BackupOnlyCapture? in
                    guard let fk = item.frameKey else { return nil }
                    let mtime = (try? item.destinationURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date()
                    return BackupOnlyCapture(
                        relativePath: item.archiveRelativePath,
                        url: item.destinationURL,
                        frameKey: fk,
                        size: item.size,
                        modified: mtime,
                        cameraName: URL(fileURLWithPath: item.archiveRelativePath).lastPathComponent
                    )
                }
                guard !captures.isEmpty else { continue }
                byID[destID] = BackupOnlyWarning(
                    destination: plan.destination,
                    primaryRoot: plan.primaryRoot,
                    captures: captures,
                    heldPlan: plan
                )
            }
        }

        return byID.values.sorted { $0.destination.volumeName < $1.destination.volumeName }
    }

    func gate(for card: CardModel) -> FormatGate? {
        guard let r = card.report, case .ready = card.phase else { return nil }
        return Reconciler.gate(
            r,
            resolutions: resolutions,
            requireHashVerification: settings.hashVerifyAll,
            flagNonCR3Media: settings.flagNonCR3Media
        )
    }

    func isResolved(_ item: CardItem, _ action: ResolutionAction, cardID: String? = nil) -> Bool {
        let key = item.resolutionKey(for: action, cardID: cardID ?? "")
        return resolutions[key]?.contains(action) == true
    }

    func isMediaAcknowledged(_ media: CardMediaFile, on card: CardModel) -> Bool {
        resolutions[media.resolutionKey(cardID: card.ref.id)]?.contains(.acknowledged) == true
    }

    // MARK: Project scanning

    /// Queries Capture One's currently open session and classifies it against configured backups
    /// and known local master sessions so Parity never follows a backup copy as the master session.
    private func refreshCaptureOneSessionState() async {
        guard captureOne.isRunning else {
            rawCaptureOneSessionURL = nil
            wrongSessionAlert = nil
            lastNotifiedWrongSessionPath = nil
            return
        }
        guard settings.followCaptureOne || !settings.backupDestinations.isEmpty else {
            rawCaptureOneSessionURL = nil
            wrongSessionAlert = nil
            lastNotifiedWrongSessionPath = nil
            return
        }

        let opened = await captureOne.currentSession()
        guard let opened else {
            // Only clear tracked Capture One session state when Capture One actually confirmed no
            // document is open. A transient AppleScript timeout (e.g., modal dialog) must preserve
            // the previous state so we never drop the active session or open-backup guard.
            if captureOne.confirmedNoDocument {
                rawCaptureOneSessionURL = nil
                wrongSessionAlert = nil
                lastNotifiedWrongSessionPath = nil
            }
            return
        }
        rawCaptureOneSessionURL = opened.url

        var knownMasters = sessions
        if let currentMaster = c1Session, !knownMasters.contains(where: { $0.id == currentMaster.id }) {
            knownMasters.append(currentMaster)
        }
        if knownMasters.isEmpty && !settings.projectRoots.isEmpty {
            let configuredRoots = settings.projectRoots
            let rootSessions = await Task.detached(priority: .utility) {
                SessionLocator.sessions(under: configuredRoots)
            }.value
            knownMasters.append(contentsOf: rootSessions)
        }

        let backups = settings.backupDestinations
        let match = await Task.detached(priority: .utility) {
            BackupSessionGuard.classify(
                openedSession: opened,
                configuredBackups: backups,
                knownMasterSessions: knownMasters
            )
        }.value

        if let match, !(match.reason == .externalCopyOfMaster && dismissedExternalSessionPaths.contains(match.openedSession.id)) {
            wrongSessionAlert = match
            // Never switch the followed master session to the backup copy; anchor on the expected master if available.
            if c1Session == nil, let expected = match.expectedMaster {
                c1Session = expected
            }
            if isAutoSyncing {
                activeSyncGate?.cancel()
            }
            notifyWrongSession(match)
        } else {
            wrongSessionAlert = nil
            lastNotifiedWrongSessionPath = nil
            if settings.followCaptureOne {
                c1Session = opened
            }
        }
    }

    /// Allows the operator to treat an unconfigured external-volume session as a legitimate master session
    /// for the rest of this run (never dismisses a configured backup destination).
    func dismissWrongSessionAlert() {
        guard let alert = wrongSessionAlert, alert.reason == .externalCopyOfMaster else { return }
        dismissedExternalSessionPaths.insert(alert.openedSession.id)
        wrongSessionAlert = nil
        lastNotifiedWrongSessionPath = nil
        Task { await rescanProject() }
    }

    private func notifyWrongSession(_ match: BackupSessionGuard.WrongSessionMatch) {
        guard lastNotifiedWrongSessionPath != match.openedSession.id else { return }
        lastNotifiedWrongSessionPath = match.openedSession.id
        SoundAlerts.play(.critical, enabled: settings.playAlertSounds)
        guard settings.notify else { return }
        let body: String
        if let master = match.expectedMaster {
            body = "Capture One opened backup session \"\(match.openedSession.name)\" on \(match.volumeName) instead of master session \"\(master.name)\"."
        } else {
            body = "Capture One opened backup session \"\(match.openedSession.name)\" on \(match.volumeName). Switch back to the master session on internal storage."
        }
        Notifier.post("Backup Session Open in Capture One", body, id: "parity.wrong-session.\(match.openedSession.id)")
    }

    private func notifyBackupOnlyCaptures(_ warnings: [BackupOnlyWarning]) {
        let activeIDs = Set(warnings.map(\.id))
        notifiedBackupOnlyKeys = notifiedBackupOnlyKeys.filter { activeIDs.contains($0.key) }

        for w in warnings {
            let keys = Set(w.captures.map(\.frameKey))
            let previous = notifiedBackupOnlyKeys[w.id] ?? []
            let fresh = keys.subtracting(previous)
            notifiedBackupOnlyKeys[w.id] = keys
            guard !fresh.isEmpty else { continue }
            SoundAlerts.play(.critical, enabled: settings.playAlertSounds)
            guard settings.notify else { continue }
            let count = w.captures.count
            Notifier.post(
                "Backup-Only Captures on \(w.destination.volumeName)",
                "\(count.formatted()) \(count == 1 ? "frame exists" : "frames exist") only on \(w.destination.volumeName) and not in the master session. Copy to master before syncing.",
                id: "parity.backup-only.\(w.id)"
            )
        }
    }

    func openMasterSession(_ session: SessionRef) {
        if let dbURL = BackupSessionGuard.sessionDatabaseURL(in: session.url) {
            NSWorkspace.shared.open(dbURL)
        } else {
            NSWorkspace.shared.activateFileViewerSelecting([session.url])
        }
    }

    func revealBackupOnlyCaptures(for destinationID: String) {
        guard let warning = backupOnlyWarnings.first(where: { $0.id == destinationID }) else { return }
        let urls = warning.captures.map(\.url).filter { FileManager.default.fileExists(atPath: $0.path) }
        NSWorkspace.shared.activateFileViewerSelecting(urls.isEmpty ? [warning.destination.backupURL] : urls)
    }

    func recoverBackupOnlyCaptures(for destinationID: String) {
        guard !isRecoveringBackupCaptures, !isSyncingBackups,
              let warning = backupOnlyWarnings.first(where: { $0.id == destinationID }),
              let op = self.op else { return }
        isRecoveringBackupCaptures = true
        let captures = warning.captures
        let primaryRoot = warning.primaryRoot
        let volumeName = warning.destination.volumeName
        Task {
            defer { isRecoveringBackupCaptures = false }
            let result = await Task.detached(priority: .userInitiated) {
                op.recoverBackupOnlyCaptures(captures, into: primaryRoot)
            }.value

            pendingBackupPlans[destinationID] = nil
            backupSyncIssues = result.errors.map { BackupIssue(volumeName: volumeName, error: $0) }
            if !result.errors.isEmpty {
                backupSyncNotice = "Recovered \(result.recovered.count.formatted()) from \(volumeName) with \(result.errors.count.formatted()) \(result.errors.count == 1 ? "error" : "errors")"
                backupSyncNoticeIsWarning = true
            } else {
                let totalRecovered = result.recovered.count + result.alreadyPresent.count
                var msg = "Copied \(totalRecovered.formatted()) \(totalRecovered == 1 ? "frame" : "frames") from \(volumeName) to master"
                if result.sidecarsCopied > 0 {
                    msg += " (+\(result.sidecarsCopied.formatted()) \(result.sidecarsCopied == 1 ? "sidecar" : "sidecars"))"
                }
                backupSyncNotice = msg
                backupSyncNoticeIsWarning = false
            }
            backupSyncNoticeAt = Date()
            await rescanProject()
            await refreshBackups(verifyHash: false)
            if trialSyncDestinationID == destinationID {
                await refreshTrialSyncPlans()
            }
        }
    }

    /// Forgets the followed session once it is closed in Capture One, if it was never used: no files, no
    /// backup set up, and no card waiting to be checked against it. Opening it again follows it again.
    /// Closed means Capture One quit or said nothing is open; a failed query never counts.
    @discardableResult
    private func clearUntouchedSession() async -> Bool {
        func canClear(_ session: SessionRef) -> Bool {
            c1Session?.id == session.id
                && (!captureOne.isRunning || captureOne.confirmedNoDocument)
                && wrongSessionAlert == nil
                && cards.isEmpty
                && !settings.backupDestinations.contains { $0.primarySessionID == session.id }
                && !(project?.files.contains { $0.session.id == session.id } ?? false)
        }
        guard let session = c1Session, canClear(session) else { return false }
        let untouched = await Task.detached(priority: .utility) { SessionLocator.isUntouched(session) }.value
        // Capture One may have reopened it, or a card arrived, while the folder was being read.
        guard untouched, canClear(session) else { return false }
        c1Session = nil
        return true
    }

    private func currentRoots() async -> [URL] {
        var roots = settings.projectRoots
        await refreshCaptureOneSessionState()
        await clearUntouchedSession()
        if settings.followCaptureOne {
            if captureOne.isRunning {
                // Only follow `c1Session` when it is a genuine master session (or the expected master while a backup is open).
                if let s = c1Session, wrongSessionAlert != nil || rawCaptureOneSessionURL != nil {
                    roots.append(s.url)
                }
            } else if let s = c1Session {
                // Keep following the last open master session after Capture One quits.
                roots.append(s.url)
            }
        }
        return roots
    }

    /// Re-reads every watched session from disk. Callers that just wrote files await this to see them.
    func rescanProject() async {
        fullScanPending = true
        await runUpdates()
    }

    /// The single serialized loop that changes `project`: full scans when requested, otherwise the queued
    /// FSEvents changes applied incrementally.
    private func runUpdates() async {
        if let active = activeRescanTask {
            await active.value
            if !fullScanPending && pendingChanges.isEmpty { return }
            if let next = activeRescanTask { await next.value; return }
        }
        let task = Task { @MainActor in
            defer { activeRescanTask = nil }
            while fullScanPending || !pendingChanges.isEmpty {
                if fullScanPending || project == nil {
                    await performFullScan()
                } else {
                    await applyPendingChanges()
                }
            }
        }
        activeRescanTask = task
        await task.value
        scheduleIdleBackupTimer()
    }

    private func performFullScan() async {
        fullScanPending = false
        pendingChanges.removeAll()  // the scan reads the current state; later events queue up again
        isScanningProject = true
        defer { isScanningProject = false }
        let roots = await currentRoots()
        let store = self.store
        let snapshot = await Task.detached(priority: .utility) { () -> ProjectSnapshot in
            let sessions = SessionLocator.sessions(under: roots)
            return ProjectScanner.scan(sessions: sessions, store: store) { p in
                Task { @MainActor in self.projectProgress = p }
            }
        }.value
        lastFullScan = Date()
        lastScannedRoots = roots.map(\.standardizedFileURL.path)
        projectProgress = nil
        updateWatcher(roots: roots, sessions: snapshot.sessions)
        await install(snapshot, via: "full scan")
    }

    private func applyPendingChanges() async {
        guard let current = project else { fullScanPending = true; return }
        let batch = pendingChanges
        pendingChanges.removeAll()
        let store = self.store
        let outcome = await Task.detached(priority: .utility) {
            ProjectScanner.apply(batch, to: current, store: store)
        }.value
        switch outcome {
        case .unchanged:
            break
        case .needsFullScan:
            fullScanPending = true
        case .updated(let snapshot):
            await install(snapshot, via: "incremental (\(batch.count) events)")
            #if DEBUG
            verifyIncrementalUpdate(snapshot)
            #endif
        }
    }

    private func install(_ snapshot: ProjectSnapshot, via source: String) async {
        noteFrameActivity(from: project, to: snapshot)
        #if DEBUG
        if ProcessInfo.processInfo.environment["PARITY_LOG_SCANS"] != nil {
            Self.debugLog("\(source) → \(snapshot.files.count) files, \(snapshot.stubs.count) stubs, watching \(watcher?.paths.count ?? 0) folders\(pollingRequired ? " (polling)" : "")")
        }
        #endif
        project = snapshot
        refreshDerived()
        announceNewStubs(snapshot)
        didInitialScan = true
        scheduleGraceTimer()
        checkPrimaryVolumeSpace()
        // Backup discovery walks every external volume; don't hold file updates up behind it.
        if backupsAreStale(for: snapshot), !isRefreshingBackups {
            isRefreshingBackups = true
            Task {
                await refreshBackups(verifyHash: false)
                isRefreshingBackups = false
            }
        }
    }

    /// Watches the project roots (for new sessions) and every session with FSEvents. Folders on volumes
    /// where FSEvents is unreliable are left out and polled by `backgroundTick` instead.
    private func updateWatcher(roots: [URL], sessions: [SessionRef]) {
        let folders = roots + sessions.map(\.url)
        let reliable = folders.filter { FileWatcher.isReliable(for: $0) }
        pollingRequired = reliable.count < folders.count
        watcher?.watch(reliable.map(\.path))
    }

    /// Incomplete transfers settle, and dropped-frame gaps surface, when a grace period runs out, which
    /// is often when nothing changes on disk. Wake at the next such moment to re-evaluate.
    private func scheduleGraceTimer() {
        graceTimer?.invalidate()
        graceTimer = nil
        guard let project, let deadline = project.nextGraceDeadline(after: Date(), gracePeriod: settings.proxyGracePeriod) else { return }
        let timer = Timer(fire: deadline.addingTimeInterval(0.5), interval: 0, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.graceDeadlinePassed() }
        }
        RunLoop.main.add(timer, forMode: .common)
        graceTimer = timer
    }

    private func graceDeadlinePassed() {
        guard var snapshot = project else { return }
        #if DEBUG
        if ProcessInfo.processInfo.environment["PARITY_LOG_SCANS"] != nil {
            Self.debugLog("grace deadline → re-evaluating \(snapshot.stubs.count) stubs without reading disk")
        }
        #endif
        snapshot.scannedAt = Date()
        project = snapshot
        refreshDerived()
        announceNewStubs(snapshot)
        scheduleGraceTimer()
    }

    #if DEBUG
    /// Debug builds compare an incremental update with a full scan (at most every 30 s) and log any
    /// difference. Files changing between the two reads can cause a harmless mismatch while shooting.
    private func verifyIncrementalUpdate(_ incremental: ProjectSnapshot) {
        guard Date().timeIntervalSince(lastConsistencyCheck) > 30 else { return }
        lastConsistencyCheck = Date()
        let sessions = incremental.sessions
        let store = self.store
        Task.detached(priority: .background) {
            let full = ProjectScanner.scan(sessions: sessions, store: store)
            let a = incremental.consistencySignature, b = full.consistencySignature
            guard a != b else { return }
            let onlyIncremental = a.subtracting(b).sorted().prefix(5)
            let onlyFull = b.subtracting(a).sorted().prefix(5)
            Self.debugLog("incremental update differs from full scan.\n  only incremental: \(onlyIncremental)\n  only full scan: \(onlyFull)")
        }
    }
    #endif

    func refreshDerived() {
        guard let project else { return }
        resolutions = store?.resolutions() ?? [:]
        for card in cards where !card.files.isEmpty || !card.otherMedia.isEmpty || card.scanHadErrors {
            card.report = Reconciler.reconcile(
                card: card.ref, files: card.files, project: project,
                otherMedia: card.otherMedia, scanHadErrors: card.scanHadErrors
            )
        }
        let seen = store?.seenFrameKeys() ?? []
        let mounted = Set(cards.flatMap { $0.files.compactMap { $0.key?.description } })
        let grace = settings.proxyGracePeriod
        let waived = store?.waivedFrameKeys() ?? []
        let exempt = store?.cardCheckExemptSessions() ?? []
        cardChecksSkipped = project.sessions.contains { exempt.contains($0.id) }
        let backup = BackupVerifier.combinedFrames(backupStatuses)
        let built = TimelineBuilder.build(project, seen: seen, available: mounted, waived: waived, exemptSessions: exempt, backup: backup,
                                          proxyGracePeriod: grace)
        days = built.days
        requests = built.requests
        gaps = settings.detectDroppedFrames ? GapDetector.detect(project, gracePeriod: grace) : []
        pruneStaleClientHandoverStatuses()
    }

    /// Clears any cached client-drive handover confirmation whose session/drive fingerprint has moved
    /// or whose destination is no longer configured as a client drive. Computes fingerprints off the
    /// main actor so large `CaptureOne/Cache` trees or NAS sessions never stall the UI.
    private func pruneStaleClientHandoverStatuses() {
        guard !clientHandoverStatuses.isEmpty else { return }
        guard let project else {
            clientHandoverStatuses = [:]
            return
        }
        let clientIDs = Set(activeBackupDestinations.filter(\.isClientDrive).map(\.id))
        let statusesByID = Dictionary(backupStatuses.map { ($0.id, $0) }, uniquingKeysWith: { _, b in b })
        var toVerify: [(id: String, sessionID: String, status: BackupStatus, expectedFP: String)] = []
        for (id, existing) in clientHandoverStatuses {
            guard clientIDs.contains(id), let status = statusesByID[id] else {
                clientHandoverStatuses[id] = nil
                continue
            }
            toVerify.append((id, status.destination.primarySessionID, status, existing.fingerprint))
        }
        guard !toVerify.isEmpty else { return }
        Task.detached(priority: .utility) { [toVerify, project] in
            var staleIDs: [String] = []
            for item in toVerify {
                let currentFP = ClientDriveHandoverEvaluator.fingerprint(
                    primary: project,
                    sessionID: item.sessionID,
                    clientStatus: item.status
                )
                if currentFP != item.expectedFP {
                    staleIDs.append(item.id)
                }
            }
            guard !staleIDs.isEmpty else { return }
            await MainActor.run {
                for id in staleIDs {
                    if let current = self.clientHandoverStatuses[id],
                       toVerify.first(where: { $0.id == id })?.expectedFP == current.fingerprint {
                        self.clientHandoverStatuses[id] = nil
                    }
                }
            }
        }
    }

    private func announceNewStubs(_ snapshot: ProjectSnapshot) {
        // Ignore stubs still arriving (a transfer in flight is briefly a proxy).
        let grace = settings.proxyGracePeriod
        let settled = snapshot.stubs.filter { snapshot.scannedAt.timeIntervalSince($0.modified) > grace }
        let fresh = settled.filter { !knownStubs.contains($0.id) }
        knownStubs = Set(settled.map(\.id))
        guard didInitialScan, !fresh.isEmpty, settings.notify else { return }
        let bodies = Set(fresh.compactMap { $0.metadata?.bodyLabel }).sorted().joined(separator: ", ")
        let detail = bodies.isEmpty
            ? "Insert the memory card to repair."
            : "Insert the card from \(bodies) to repair."
        Notifier.post(
            "\(fresh.count.formatted()) Incomplete \(fresh.count == 1 ? "Transfer" : "Transfers")",
            detail
        )
    }

    // MARK: External Backup Drives (CR3)

    private func backupsAreStale(for snapshot: ProjectSnapshot) -> Bool {
        guard let last = lastBackupRefresh else { return true }
        if Set(snapshot.sessions.map(\.id)) != lastBackupSessionIDs { return true }
        return Date().timeIntervalSince(last) >= Self.backupRefreshInterval
    }

    // MARK: Automatic backup sync & checksums

    var backupSyncPolicy: BackupSyncPolicy {
        var policy = BackupSyncPolicy(
            archiveRemovedFiles: settings.archiveRemovedBackupFiles,
            archiveReplacedFiles: settings.archiveReplacedBackupFiles
        )
        policy.writesLogsToBackup = settings.keepTransferLogsOnBackups
        policy.includeCaptureOneCaches = settings.includeCaptureOneCaches
        policy.tuning = settings.syncTuning
        return policy
    }

    // MARK: Transfer logs

    /// Daily human-readable logs kept on this Mac. Copies on backup drives are never pruned.
    nonisolated static let transferLogRetentionDays = 90

    nonisolated static var transferLogsDirectory: URL {
        supportDirectory.appendingPathComponent(TransferLog.folderName, isDirectory: true)
    }

    /// Opens today's log in the default text viewer (or the logs folder if nothing was logged yet).
    func showTodaysLog() {
        let today = TransferLog.fileURL(in: Self.transferLogsDirectory, for: Date())
        if FileManager.default.fileExists(atPath: today.path) {
            NSWorkspace.shared.open(today)
        } else {
            revealTransferLogs()
        }
    }

    func revealTransferLogs() {
        let dir = Self.transferLogsDirectory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(dir)
    }

    /// Header line for a sync run on one destination.
    nonisolated static func runStartEntry(_ plan: BackupSyncPlan, auto: Bool, approved: Bool) -> AuditLog.Entry {
        var parts = ["\(auto ? "automatic" : "started by you")\(approved ? ", approved in Trial Sync" : "")"]
        var work: [String] = []
        let copies = plan.copies.count
        if copies > 0 {
            work.append("\(copies) to copy (\(ByteCountFormatter.string(fromByteCount: Int64(clamping: plan.totalBytesToCopy), countStyle: .file)))")
        }
        if !plan.moves.isEmpty { work.append("\(plan.moves.count) to move") }
        if !plan.archives.isEmpty { work.append("\(plan.archives.count) to \(plan.policy.archiveRemovedFiles ? "archive" : "delete")") }
        parts.append(work.isEmpty ? "nothing to copy" : work.joined(separator: ", "))
        return AuditLog.Entry(action: "backup-run-start", source: plan.primaryRoot.path, destination: plan.backupRoot.path,
                              note: "dest=\(plan.destination.volumeName): " + parts.joined(separator: "; "))
    }

    /// Footer line summarising a sync run on one destination.
    nonisolated static func runEndEntry(_ r: BackupSyncResult, plan: BackupSyncPlan?, started: Date) -> AuditLog.Entry {
        let seconds = Date().timeIntervalSince(started)
        var counts: [String] = []
        func add(_ n: Int, _ what: String) { if n > 0 { counts.append("\(n) \(what)") } }
        add(r.copiedCount - r.repairedCount, "copied")
        add(r.repairedCount, "damaged copies replaced")
        add(r.movedCount, "moved")
        add(r.archivedCount, "archived")
        add(r.deletedCount, "deleted")
        add(r.datesCorrectedCount, "dates corrected")
        add(r.changedDuringCopy.count, "changed during copy")
        if r.cleanupPostponed { counts.append("cleanup postponed") }
        add(r.errors.count, "errors")
        let outcome: String
        if r.disconnected { outcome = "stopped: drive disconnected" }
        else if r.driveFailing { outcome = "stopped: repeated I/O errors (drive may be failing)" }
        else if r.interrupted { outcome = "paused, will resume" }
        else if r.confirmationBlocked { outcome = "held for confirmation" }
        else if let issue = r.preflightIssue { outcome = "not started: \(issue.message)" }
        else if !r.errors.isEmpty { outcome = "finished with errors" }
        else { outcome = "complete" }
        var note = "dest=\(r.destination.volumeName): \(outcome)"
        if !counts.isEmpty { note += "; " + counts.joined(separator: ", ") }
        let mb = Double(r.bytesCopied) / 1_000_000
        if seconds >= 1 {
            note += String(format: "; %.0f s", seconds)
            if mb >= 1 { note += String(format: ", %.0f MB/s overall", mb / seconds) }
        }
        if let speed = r.writeSpeed?.summary { note += "; " + speed }
        return AuditLog.Entry(action: "backup-run-end", destination: (plan?.backupRoot ?? r.destination.backupURL).path,
                              note: note, bytes: r.bytesCopied > 0 ? r.bytesCopied : nil, writeSpeed: r.writeSpeed)
    }

    /// Configured active destinations opted into Sync mode.
    var activeSyncDestinations: [BackupDestination] {
        activeBackupDestinations.filter { $0.syncMode == .sync }
    }

    /// Destinations held by bulk-removal or substantial-change guards awaiting operator review
    /// (excluding destinations already surfaced under the higher-priority backup-only captures banner).
    var confirmationHeldPlans: [BackupSyncPlan] {
        pendingBackupPlans.values
            .filter { $0.requiresConfirmation && !$0.requiresBackupOnlyConfirmation }
            .sorted { $0.destination.volumeName < $1.destination.volumeName }
    }

    /// All destinations currently held for any confirmation reason (backup-only, bulk removal, or substantial changes).
    var heldBackupPlans: [BackupSyncPlan] {
        pendingBackupPlans.values
            .filter(\.requiresConfirmation)
            .sorted { $0.destination.volumeName < $1.destination.volumeName }
    }

    /// True when at least one pending plan has changes, a safety hold, or a preflight issue worth inspecting in Trial Sync.
    var hasInspectableBackupPlan: Bool {
        pendingBackupPlans.values.contains { !$0.isEmpty || $0.requiresConfirmation || $0.preflightIssue != nil }
    }

    private func recordFrameActivity(at now: Date = Date()) {
        backupSchedule.idleDelay = autoVerifyIdleDelay
        backupSchedule.maxWaitWithoutBackup = backgroundBackupMaxWait
        backupSchedule.noteActivity(at: now)
        scheduleIdleBackupTimer(now: now)
    }

    /// Schedules a one-shot timer for the next automatic backup trigger: either `lastFrameActivity + idleDelay`
    /// (normal speed once shooting pauses) or `activityStreakStart + 10 min` (throttled background copy
    /// during non-stop shooting), whichever comes first.
    func scheduleIdleBackupTimer(now: Date = Date()) {
        idleBackupTimer?.invalidate()
        idleBackupTimer = nil
        guard settings.autoSyncBackups || settings.hashVerifyBackups else { return }
        backupSchedule.idleDelay = autoVerifyIdleDelay
        backupSchedule.maxWaitWithoutBackup = backgroundBackupMaxWait
        switch backupSchedule.decision(at: now) {
        case .startIdleNormal, .startBackgroundThrottled:
            startAutoBackupWorkIfIdle(now: now)
            return
        case .wait(let deadline):
            let timer = Timer(fire: deadline, interval: 0, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.startAutoBackupWorkIfIdle() }
            }
            RunLoop.main.add(timer, forMode: .common)
            idleBackupTimer = timer
        }
    }

    /// New or changed CR3s in the session mean shooting is under way: pause any normal-speed automatic
    /// sync or checksum pass so it doesn't compete with transfers for disk bandwidth. Throttled
    /// background passes are never cancelled by new frames; new frames join the next pass.
    private func noteFrameActivity(from old: ProjectSnapshot?, to new: ProjectSnapshot) {
        guard let old else { return }
        let before = Dictionary(old.files.map { ($0.id, $0.modified) }, uniquingKeysWith: { a, _ in a })
        let changed = new.files.count != old.files.count || new.files.contains { before[$0.id] != $0.modified }
        guard changed else { return }
        recordFrameActivity()
        if isAutoVerifying { autoVerifyStop?.stop() }
        if let mode = activeBackupRunMode, backupSchedule.shouldCancelOnNewFrame(activeMode: mode) {
            activeSyncGate?.cancel()
        }
    }

    private func startAutoBackupWorkIfIdle(now: Date = Date()) {
        backupSchedule.idleDelay = autoVerifyIdleDelay
        backupSchedule.maxWaitWithoutBackup = backgroundBackupMaxWait

        // If a throttled background pass is already running and shooting has now paused for `idleDelay`,
        // lift the throttle immediately so the in-flight pass finishes at normal speed.
        if isSyncingBackups, let mode = activeBackupRunMode,
           backupSchedule.shouldUpgradeToNormalSpeed(activeMode: mode, at: now) {
            activeBackgroundLimiter?.setEnabled(false)
            activeBackupRunMode = .autoIdle
            isBackgroundBackupRunning = false
            return
        }

        guard !isSyncingBackups, !isVerifyingBackups, !isScanningProject,
              !cards.contains(where: \.isBusy) else { return }

        let decision = backupSchedule.decision(at: now)
        switch decision {
        case .wait:
            return
        case .startBackgroundThrottled:
            guard settings.autoSyncBackups else { return }
            let syncDests = activeSyncDestinations
            let connectedIDs = Set(backupStatuses.filter(\.isConnected).map(\.destination.id))
            let readySyncDests = syncDests.filter { connectedIDs.contains($0.id) || pendingBackupPlans[$0.id] == nil }
            guard !readySyncDests.isEmpty else { return }
            Task { await runBackupSync(auto: true, backgroundThrottled: true, approvals: [:]) }
        case .startIdleNormal:
            // 1. Continue backups on opted-in Sync destinations first.
            let syncDests = activeSyncDestinations
            let connectedIDs = Set(backupStatuses.filter(\.isConnected).map(\.destination.id))
            let readySyncDests = syncDests.filter { connectedIDs.contains($0.id) || pendingBackupPlans[$0.id] == nil }
            if settings.autoSyncBackups, !readySyncDests.isEmpty {
                let syncDue = lastAutoSync.map { now.timeIntervalSince($0) >= Self.autoVerifyRetryInterval || lastFrameActivity > $0 } ?? true
                if syncDue {
                    Task { await runBackupSync(auto: true, backgroundThrottled: false, approvals: [:]) }
                    return
                }
            }
            // 2. Verify any remaining unhashed frames across connected destinations.
            startAutoVerifyIfIdle()
        }
    }

    private func startAutoVerifyIfIdle() {
        guard settings.hashVerifyBackups, !isSyncingBackups, !isVerifyingBackups, !isScanningProject,
              !cards.contains(where: \.isBusy),
              Date().timeIntervalSince(lastFrameActivity) >= autoVerifyIdleDelay else { return }
        let pending = backupStatuses.filter(\.isConnected).reduce(0) { $0 + $1.checksumPendingCount }
        guard pending > 0 else { return }
        if let last = lastAutoVerify, last.pending == pending,
           Date().timeIntervalSince(last.at) < Self.autoVerifyRetryInterval { return }
        let flag = StopFlag()
        autoVerifyStop = flag
        isAutoVerifying = true
        Task {
            await refreshBackups(verifyHash: true, stop: flag)
            isAutoVerifying = false
            autoVerifyStop = nil
            let left = backupStatuses.filter(\.isConnected).reduce(0) { $0 + $1.checksumPendingCount }
            lastAutoVerify = backupStatuses.contains(where: \.hashInterrupted) ? nil : (Date(), left)
        }
    }

    func invalidateBackupPreviews() {
        pendingBackupPlans = [:]
    }

    func clientDriveEligibility(for dest: BackupDestination) -> ClientDriveEligibility {
        ClientDrivePolicy.canNominateAsClient(dest, among: settings.backupDestinations)
    }

    func canModifyRegularBackup(_ dest: BackupDestination, actionDescription: String) -> (allowed: Bool, reason: String?) {
        ClientDrivePolicy.canModifyRegularBackup(
            dest,
            actionDescription: actionDescription,
            among: settings.backupDestinations
        )
    }

    func setBackupSyncMode(_ dest: BackupDestination, mode: BackupSyncMode) {
        guard let idx = settings.backupDestinations.firstIndex(where: { $0.id == dest.id }) else { return }
        let liveDest = settings.backupDestinations[idx]
        if mode == .verifyOnly && liveDest.role == .regular {
            let check = canModifyRegularBackup(liveDest, actionDescription: "switch to Verify Only")
            if !check.allowed, let reason = check.reason {
                Self.showBackupAlert("Regular Backup Required", reason)
                return
            }
        }
        settings.backupDestinations[idx].syncMode = mode
        if mode == .verifyOnly && settings.backupDestinations[idx].role == .client {
            settings.backupDestinations[idx].role = .regular
        }
        backupStatuses = backupStatuses.applyingLiveDestinations(settings.backupDestinations)
        pendingBackupPlans[dest.id] = nil
        backupSyncResults[dest.id] = nil
        clientHandoverStatuses[dest.id] = nil
        if mode == .sync {
            Task { await previewBackupSync() }
        }
    }

    private var nominatingClientDriveIDs = Set<String>()

    func setBackupRole(_ dest: BackupDestination, role: BackupRole) {
        guard !isSyncingBackups && !isVerifyingBackups else {
            Self.showBackupAlert("Backup Activity in Progress", "Wait for the current backup or verification pass to finish before changing Client Drive mode.")
            return
        }
        guard let idx = settings.backupDestinations.firstIndex(where: { $0.id == dest.id }) else { return }
        let liveDest = settings.backupDestinations[idx]
        guard liveDest.role != role else { return }

        if role == .regular {
            settings.backupDestinations[idx].role = .regular
            backupStatuses = backupStatuses.applyingLiveDestinations(settings.backupDestinations)
            pendingBackupPlans[dest.id] = nil
            backupSyncResults[dest.id] = nil
            clientHandoverStatuses[dest.id] = nil
            Task {
                await refreshBackups(verifyHash: false)
                await previewBackupSync()
            }
            return
        }

        let eligibility = clientDriveEligibility(for: liveDest)
        if case .ineligible(let reason) = eligibility {
            Self.showBackupAlert("Can’t Nominate as Client Drive", reason)
            return
        }
        let depCheck = canModifyRegularBackup(liveDest, actionDescription: "convert to a client drive")
        if !depCheck.allowed, let reason = depCheck.reason {
            Self.showBackupAlert("Regular Backup Required", reason)
            return
        }
        guard nominatingClientDriveIDs.insert(liveDest.id).inserted else { return }

        let primaryRoot = URL(fileURLWithPath: liveDest.primarySessionID, isDirectory: true)
        let allDestinations = settings.backupDestinations
        let store = self.store
        let archivePath = liveDest.backupURL.appendingPathComponent(BackupExclusions.archiveFolderName, isDirectory: true).path
        let hasArchive = FileManager.default.fileExists(atPath: archivePath)

        Task {
            defer { nominatingClientDriveIDs.remove(liveDest.id) }
            let cleanupPlan: ArchiveReclaimPlan? = hasArchive
                ? await Task.detached(priority: .userInitiated) {
                    BackupArchiveReclaimer.planClientArchiveCleanup(
                        primaryRoot: primaryRoot,
                        destination: liveDest,
                        allDestinations: allDestinations,
                        store: store
                    )
                }.value
                : nil

            let fmt = ByteCountFormatter()
            fmt.countStyle = .file
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Make \(liveDest.volumeName) a Client Drive?"

            var sections: [String] = [
                """
                A client drive is a clean deliverable copy ready to hand over:
                • No _Parity archive or drive logs — deleted and edited files are permanently removed or replaced once a regular backup is up to date.
                • Capture One previews and caches are included.
                • The session’s Trash folder is excluded.
                """
            ]

            let canClearEmptyArchive = hasArchive && cleanupPlan?.protectedCount == 0
            if let plan = cleanupPlan {
                if plan.canReclaim {
                    let count = plan.entriesToRemove.count
                    let sizeText = fmt.string(fromByteCount: Int64(clamping: plan.reclaimableBytes))
                    sections.append("Existing _Parity archive: \(count.formatted()) archived \(count == 1 ? "file" : "files") (\(sizeText)) — including old versions, logs, and session database history — can be cleared now.")
                } else if canClearEmptyArchive {
                    sections.append("An empty _Parity archive folder is present on \(liveDest.volumeName) and can be removed now.")
                } else {
                    sections.append("\(liveDest.volumeName) already has a _Parity folder, and none of its files are eligible to delete right now.")
                }
                if plan.protectedCount > 0 {
                    let examples = plan.protectedPaths.prefix(5).joined(separator: "\n• ")
                    let extra = plan.protectedPaths.count > 5 ? "\n• (+\(plan.protectedPaths.count - 5) more)" : ""
                    sections.append("\(plan.protectedCount.formatted()) archived \(plan.protectedCount == 1 ? "capture has" : "captures have") no verified copy in the session or on a regular backup and will be kept:\n• \(examples)\(extra)\n\n\(liveDest.volumeName) won’t be shown as clean until those captures are resolved.")
                }
            }
            alert.informativeText = sections.joined(separator: "\n\n")

            let clearArchiveAvailable = (cleanupPlan?.canReclaim == true) || canClearEmptyArchive
            if clearArchiveAvailable {
                let clearBtn = alert.addButton(withTitle: "Make Client Drive & Clear _Parity")
                clearBtn.hasDestructiveAction = true
                alert.addButton(withTitle: "Make Client Drive (Keep _Parity)")
                alert.addButton(withTitle: "Cancel")
            } else {
                alert.addButton(withTitle: "Make Client Drive")
                alert.addButton(withTitle: "Cancel")
            }

            NSApp.activate(ignoringOtherApps: true)
            let response = alert.runModal()
            let confirmed: Bool
            let shouldClearArchive: Bool
            if clearArchiveAvailable {
                confirmed = response == .alertFirstButtonReturn || response == .alertSecondButtonReturn
                shouldClearArchive = response == .alertFirstButtonReturn
            } else {
                confirmed = response == .alertFirstButtonReturn
                shouldClearArchive = false
            }
            guard confirmed else { return }

            guard !isSyncingBackups && !isVerifyingBackups else {
                Self.showBackupAlert("Backup Activity in Progress", "Wait for the current backup or verification pass to finish before changing Client Drive mode.")
                return
            }
            guard let liveIdx = settings.backupDestinations.firstIndex(where: { $0.id == liveDest.id }) else { return }
            let currentDest = settings.backupDestinations[liveIdx]
            // Re-validate eligibility and regular-backup dependencies right before committing so two
            // overlapping dialogs can never convert the session's last regular backup.
            if case .ineligible(let reason) = clientDriveEligibility(for: currentDest) {
                Self.showBackupAlert("Can’t Nominate as Client Drive", reason)
                return
            }
            let recheck = canModifyRegularBackup(currentDest, actionDescription: "convert to a client drive")
            if !recheck.allowed, let reason = recheck.reason {
                Self.showBackupAlert("Regular Backup Required", reason)
                return
            }

            settings.backupDestinations[liveIdx].role = .client
            settings.backupDestinations[liveIdx].syncMode = .sync
            backupStatuses = backupStatuses.applyingLiveDestinations(settings.backupDestinations)
            pendingBackupPlans[liveDest.id] = nil
            backupSyncResults[liveDest.id] = nil
            clientHandoverStatuses[liveDest.id] = nil

            if shouldClearArchive, let plan = cleanupPlan {
                let regulars = ClientDrivePolicy.qualifyingRegularBackups(for: currentDest, among: settings.backupDestinations)
                let audit = AuditLog(directory: Self.supportDirectory)
                let result = await Task.detached(priority: .userInitiated) {
                    BackupArchiveReclaimer.execute(plan: plan, audit: audit, store: store, regularBackups: regulars)
                }.value

                if !result.errors.isEmpty {
                    Self.showBackupAlert("Couldn’t Clear All of _Parity", result.errors.prefix(3).joined(separator: "\n"))
                } else if result.skippedProtectedCount > 0 || result.skippedChangedCount > 0 {
                    let kept = result.skippedProtectedCount + result.skippedChangedCount
                    backupSyncNotice = "Cleared \(result.removedCount.formatted()) archived \(result.removedCount == 1 ? "file" : "files") on \(currentDest.volumeName) · \(kept.formatted()) kept for safety"
                    backupSyncNoticeIsWarning = true
                    backupSyncNoticeAt = Date()
                } else {
                    let freed = fmt.string(fromByteCount: Int64(clamping: result.bytesFreed))
                    backupSyncNotice = result.removedCount > 0
                        ? "Cleared _Parity archive on \(currentDest.volumeName) (\(freed) freed)"
                        : "Removed empty _Parity folder on \(currentDest.volumeName)"
                    backupSyncNoticeIsWarning = false
                    backupSyncNoticeAt = Date()
                }
            }

            await refreshBackups(verifyHash: false)
            await previewBackupSync()
        }
    }

    /// Runs the full wrap handover confirmation for a client drive (verifying checksums including
    /// previews and caches first), stores the result for the menu and wrap report, and alerts if
    /// anything still needs attention.
    func confirmClientDriveHandover(for dest: BackupDestination, presentAlert: Bool = true) {
        guard !isCheckingClientHandover, !isSyncingBackups else { return }
        isCheckingClientHandover = true
        Task {
            defer { isCheckingClientHandover = false }
            await prepareWrapBackups(forceHashVerify: true, settleWindow: 0)
            let evaluated: ClientDriveHandoverStatus?
            if let existing = clientHandoverStatuses[dest.id] {
                evaluated = existing
            } else {
                evaluated = await evaluateClientHandover(for: dest)
            }
            guard let status = evaluated else { return }
            clientHandoverStatuses[dest.id] = status
            if presentAlert {
                NSApp.activate(ignoringOtherApps: true)
                let alert = NSAlert()
                if status.isReady {
                    alert.alertStyle = .informational
                    alert.messageText = "\(dest.volumeName) Is Ready to Hand Over"
                    alert.informativeText = "All session files, previews, and caches match and passed checksum verification, no _Parity or Trash folder is present, and the regular backup is up to date."
                } else {
                    alert.alertStyle = .warning
                    alert.messageText = "\(dest.volumeName) Is Not Ready to Hand Over"
                    alert.informativeText = status.blockers.map { "• \($0)" }.joined(separator: "\n")
                }
                alert.addButton(withTitle: "OK")
                alert.runModal()
            }
        }
    }

    private func evaluateClientHandover(for dest: BackupDestination) async -> ClientDriveHandoverStatus? {
        guard dest.isClientDrive,
              let project,
              let session = project.sessions.first(where: { $0.id == dest.primarySessionID }),
              let clientStatus = backupStatuses.first(where: { $0.id == dest.id }) else {
            return nil
        }
        let allDestinations = settings.backupDestinations
        let regularStatuses = Dictionary(
            backupStatuses.filter { !$0.destination.isClientDrive }.map { ($0.id, $0) },
            uniquingKeysWith: { _, b in b }
        )
        let basePolicy = backupSyncPolicy
        let store = self.store
        let openC1 = rawCaptureOneSessionURL ?? c1Session?.url
        return await Task.detached(priority: .userInitiated) {
            ClientDriveHandoverEvaluator.evaluate(
                primary: project,
                primarySession: session,
                destination: dest,
                allDestinations: allDestinations,
                clientStatus: clientStatus,
                regularStatuses: regularStatuses,
                basePolicy: basePolicy,
                store: store,
                openCaptureOneSessionURL: openC1
            )
        }.value
    }

    func hasBackupArchive(for dest: BackupDestination) -> Bool {
        backupStatuses.first(where: { $0.id == dest.id })?.hasArchive == true
    }

    func revealBackupArchive(for dest: BackupDestination) {
        let url = dest.backupURL.appendingPathComponent(BackupExclusions.archiveFolderName, isDirectory: true)
        let target = FileManager.default.fileExists(atPath: url.path) ? url : dest.backupURL
        NSWorkspace.shared.activateFileViewerSelecting([target])
    }

    func dismissBulkRemovalHold(for destID: String) {
        pendingBackupPlans[destID] = nil
    }

    /// Stops the active backup pass cleanly by cancelling its gate, flushing open staging files
    /// and recording a clean-pause checkpoint (`clean_flush = 1`) for instant zero-reread resume.
    func pauseBackupSync() {
        let now = Date()
        backupSchedule.noteUserPaused(at: now)
        activeSyncGate?.cancel()
        scheduleIdleBackupTimer(now: now)
    }

    /// Computes dry-run sync plans for all active Sync destinations without modifying disk.
    func previewBackupSync() async {
        await refreshCaptureOneSessionState()
        guard let project, !activeSyncDestinations.isEmpty else {
            pendingBackupPlans = [:]
            return
        }
        let sessionsByID = Dictionary(uniqueKeysWithValues: project.sessions.map { ($0.id, $0) })
        let dests = activeSyncDestinations
        let allDestinations = settings.backupDestinations
        let policy = backupSyncPolicy
        let store = self.store
        let openC1 = rawCaptureOneSessionURL ?? c1Session?.url

        let plans = await Task.detached(priority: .userInitiated) { () -> [BackupSyncPlan] in
            dests.compactMap { dest in
                guard let session = sessionsByID[dest.primarySessionID] else { return nil }
                return BackupPlanner.plan(
                    primarySession: session,
                    destination: dest,
                    store: store,
                    policy: policy,
                    openCaptureOneSessionURL: openC1,
                    regularBackups: allDestinations
                )
            }
        }.value

        var map: [String: BackupSyncPlan] = [:]
        var permDenied = false
        for p in plans {
            map[p.destination.id] = p
            if case .permissionDenied = p.preflightIssue { permDenied = true }
        }
        pendingBackupPlans = map
        backupPermissionDenied = permDenied
        notifyBackupOnlyCaptures(backupOnlyWarnings)
    }

    /// Runs sync across active Sync destinations (or a single reviewed destination from Trial Sync).
    /// `approvals` maps destination IDs to exact reviewed path sets (`BackupSyncApproval`) so any
    /// unreviewed change that appears after preview automatically re-holds.
    func syncBackupsNow(
        approvals: [String: BackupSyncApproval] = [:],
        onlyDestinationID: String? = nil
    ) {
        Task { await runBackupSync(auto: false, approvals: approvals, onlyDestinationID: onlyDestinationID) }
    }

    /// Runs the single destination reviewed in the Trial Sync window with its exact approval set.
    func syncReviewedPlan(_ plan: BackupSyncPlan, approval: BackupSyncApproval) {
        BackupSyncer.logAudit(AuditLog(directory: Self.supportDirectory), for: plan)?.append(.init(
            action: "backup-approved", source: plan.primaryRoot.path, destination: plan.backupRoot.path,
            note: "dest=\(plan.destination.volumeName): \(plan.copies.count) copies, \(plan.copies.filter(\.isOverwrite).count) overwrites, \(plan.moves.count) moves, \(plan.archives.count) removals reviewed"))
        syncBackupsNow(approvals: [plan.destination.id: approval], onlyDestinationID: plan.destination.id)
    }

    private func runBackupSync(
        auto: Bool,
        backgroundThrottled: Bool = false,
        approvals: [String: BackupSyncApproval],
        onlyDestinationID: String? = nil
    ) async {
        guard !isSyncingBackups, !isVerifyingBackups, !isRecoveringBackupCaptures else { return }
        // Claim the sync lock synchronously BEFORE any `await` so concurrent callers (double-click,
        // idle timer, auto-verify) can never overlap on the same backup drive.
        let passStartedAt = Date()
        let gate = ExecutionGate()
        let runMode: BackupRunMode = !auto ? .manual : (backgroundThrottled ? .autoBackgroundThrottled : .autoIdle)
        activeSyncGate = gate
        activeBackupRunMode = runMode
        isSyncingBackups = true
        isAutoSyncing = auto
        isBackgroundBackupRunning = backgroundThrottled
        backupSyncProgressByDestination = [:]
        backupSyncPaused = false

        // Prevent macOS idle sleep and App Nap while an active backup transfer is running (display may still sleep).
        backupPowerGuard.begin(reason: "Parity backup sync")
        defer {
            backupPowerGuard.end()
            isSyncingBackups = false
            isAutoSyncing = false
            isBackgroundBackupRunning = false
            activeBackupRunMode = nil
            activeBackgroundLimiter = nil
            backupSyncProgressByDestination = [:]
            activeSyncGate = nil
        }

        // Always verify Capture One's currently open session (even on auto-sync) so we never write
        // into a backup session that was just opened in Capture One.
        await refreshCaptureOneSessionState()
        guard !gate.isCancelled, let project else { return }
        let dests: [BackupDestination] = {
            if let onlyDestinationID {
                return activeSyncDestinations.filter { $0.id == onlyDestinationID }
            }
            return activeSyncDestinations
        }()
        guard !dests.isEmpty else { return }

        let sessionsByID = Dictionary(uniqueKeysWithValues: project.sessions.map { ($0.id, $0) })
        let allDestinations = settings.backupDestinations
        let policy: BackupSyncPolicy = {
            var p = backupSyncPolicy
            p.backgroundThrottled = backgroundThrottled
            return p
        }()
        let sharedLimiter: IOBandwidthLimiter? = backgroundThrottled
            ? {
                let firstProfile = project.sessions.first.map { BackupVolumeProfile.probe(at: $0.url) } ?? BackupVolumeProfile()
                return IOBandwidthLimiter(bytesPerSecond: IOBandwidthLimiter.recommendedBytesPerSecond(for: firstProfile, policy: policy))
            }()
            : nil
        activeBackgroundLimiter = sharedLimiter
        let store = self.store
        let audit = AuditLog(directory: Self.supportDirectory)
        let openC1 = rawCaptureOneSessionURL ?? c1Session?.url
        let simultaneous = settings.syncBackupsSimultaneously
        let taskPriority: TaskPriority = !auto ? .userInitiated : (backgroundThrottled ? .background : .utility)

        let onProgress: @Sendable (BackupSyncProgress) -> Void = { p in
            Task { @MainActor in
                self.backupSyncProgressByDestination[p.destinationID] = p
                self.notifySlowDrive(p)
            }
        }

        let (plans, results, validatedApprovals) = await Task.detached(priority: taskPriority) {
            () -> ([BackupSyncPlan], [BackupSyncResult], [String: BackupSyncApproval]) in
            // Plan all destinations first.
            let planned: [BackupSyncPlan] = dests.compactMap { dest in
                guard let session = sessionsByID[dest.primarySessionID] else { return nil }
                return BackupPlanner.plan(
                    primarySession: session,
                    destination: dest,
                    store: store,
                    policy: policy,
                    openCaptureOneSessionURL: openC1,
                    regularBackups: allDestinations
                )
            }

            var validated: [String: BackupSyncApproval] = [:]
            for p in planned {
                if let approval = approvals[p.destination.id], approval.approves(p) {
                    validated[p.destination.id] = approval
                }
            }

            let runnable = planned.filter { p in
                if p.preflightIssue != nil { return false }
                let hadUnmetApproval = approvals[p.destination.id] != nil && validated[p.destination.id] == nil
                let isHeld = hadUnmetApproval || (p.requiresConfirmation && validated[p.destination.id] == nil)
                if isHeld {
                    // Brand-new files still copy safely while overwrites, moves, archives, and deletions wait.
                    return p.additiveOnlyPlan() != nil
                }
                return p.hasWork
            }

            // Each drive's run is logged with its own start and finish, written only when it actually runs.
            func logStart(_ p: BackupSyncPlan) {
                BackupSyncer.logAudit(audit, for: p)?.append(
                    Self.runStartEntry(p, auto: auto, approved: validated[p.destination.id] != nil))
            }
            func logEnd(_ r: BackupSyncResult, _ p: BackupSyncPlan, started: Date) {
                BackupSyncer.logAudit(audit, for: p)?.append(Self.runEndEntry(r, plan: p, started: started))
            }

            var out: [BackupSyncResult] = []
            for p in planned where !runnable.contains(where: { $0.destination.id == p.destination.id }) {
                var r = BackupSyncResult(destination: p.destination)
                r.preflightIssue = p.preflightIssue
                if !p.deferredForRegularBackup.isEmpty {
                    r.deferredForRegularBackupCount = p.deferredForRegularBackup.count
                    r.waitingOnRegularBackups = p.waitingOnRegularBackups
                }
                let hadUnmetApproval = approvals[p.destination.id] != nil && validated[p.destination.id] == nil
                if hadUnmetApproval || (p.requiresConfirmation && validated[p.destination.id] == nil) {
                    r.confirmationBlocked = true
                    r.backupOnlyBlocked = p.requiresBackupOnlyConfirmation
                    r.bulkRemovalBlocked = p.requiresBulkRemovalConfirmation
                }
                out.append(r)
            }

            if simultaneous && runnable.count > 1 {
                // Drives run concurrently here, so they genuinely share one start time.
                let started = Date()
                runnable.forEach(logStart)
                let fanoutResults = BackupSyncer.executeFanout(
                    plans: runnable,
                    store: store,
                    audit: audit,
                    approvalsByDestination: validated,
                    gate: gate,
                    bandwidthLimiter: sharedLimiter,
                    throttleProgress: true,
                    progress: onProgress
                )
                for r in fanoutResults {
                    if let p = runnable.first(where: { $0.destination.id == r.destination.id }) { logEnd(r, p, started: started) }
                }
                out.append(contentsOf: fanoutResults)
            } else {
                for p in runnable {
                    if gate.isCancelled { break }
                    let started = Date()
                    logStart(p)
                    let r = BackupSyncer.execute(
                        plan: p,
                        store: store,
                        audit: audit,
                        approval: validated[p.destination.id],
                        gate: gate,
                        bandwidthLimiter: sharedLimiter,
                        throttleProgress: true,
                        progress: onProgress
                    )
                    let finishedID = p.destination.id
                    Task { @MainActor in self.backupSyncProgressByDestination.removeValue(forKey: finishedID) }
                    logEnd(r, p, started: started)
                    out.append(r)
                }
            }
            return (planned, out, validated)
        }.value

        var newPlans: [String: BackupSyncPlan] = onlyDestinationID != nil ? pendingBackupPlans : [:]
        var permDenied = false
        for var p in plans {
            if case .permissionDenied = p.preflightIssue { permDenied = true }
            // Retain plans held for confirmation, whose supplied approval went stale, or blocked by a preflight issue.
            let hadUnmetApproval = approvals[p.destination.id] != nil && validatedApprovals[p.destination.id] == nil
            if hadUnmetApproval || (p.requiresConfirmation && validatedApprovals[p.destination.id] == nil) {
                // Remove brand-new files that were just copied in additive-only mode so Trial Sync
                // shows only the remaining held operations.
                p.copies.removeAll { !$0.isOverwrite && FileManager.default.fileExists(atPath: $0.destinationURL.path) }
                p.totalBytesToCopy = p.copies.reduce(UInt64(0)) { $0 &+ $1.bytesRemaining }
                newPlans[p.destination.id] = p
            } else if p.preflightIssue != nil {
                newPlans[p.destination.id] = p
            } else if !p.deferredForRegularBackup.isEmpty {
                // Keep the deferred client-drive changes visible in the menu, Trial Sync, and Squawk
                // while clearing operations that just ran in this pass.
                p.copies = []
                p.moves = []
                p.archives = []
                p.staleTempFiles = []
                p.hasExcludedTrashDirectory = false
                p.totalBytesToCopy = 0
                newPlans[p.destination.id] = p
            } else {
                newPlans[p.destination.id] = nil
            }
        }
        for (id, p) in newPlans where p.requiresConfirmation && pendingBackupPlans[id] == nil {
            audit.append(.init(action: "backup-held", source: p.primaryRoot.path, destination: p.backupRoot.path,
                               note: "dest=\(p.destination.volumeName): \(p.copies.filter(\.isOverwrite).count) overwrites, \(p.archives.count) removals, \(p.moves.count) moves waiting for review in Trial Sync"))
        }
        pendingBackupPlans = newPlans
        let remainingPermDenied = newPlans.values.contains {
            if case .permissionDenied = $0.preflightIssue { return true }
            return false
        }
        backupPermissionDenied = onlyDestinationID == nil ? permDenied : (permDenied || remainingPermDenied)
        notifyBackupOnlyCaptures(backupOnlyWarnings)

        for r in results {
            backupSyncResults[r.destination.id] = r
        }

        let interrupted = results.contains(where: \.interrupted)
        let disconnectedNow = results.contains(where: \.disconnected)
        let copied = results.reduce(0) { $0 + $1.copiedCount }
        let moved = results.reduce(0) { $0 + $1.movedCount }
        let archived = results.reduce(0) { $0 + $1.archivedCount }
        let deleted = results.reduce(0) { $0 + $1.deletedCount }
        let repaired = results.reduce(0) { $0 + $1.repairedCount }
        let datesCorrected = results.reduce(0) { $0 + $1.datesCorrectedCount }
        let errors = results.flatMap(\.errors)
        let changedDuringCopy = results.reduce(0) { $0 + $1.changedDuringCopy.count }
        let spaceSkipped = results.reduce(0) { $0 + $1.spaceSkippedCount }
        let incompatibleSkipped = results.reduce(0) { $0 + $1.incompatibleSkippedCount }
        let deferredForRegular = results.reduce(0) { $0 + $1.deferredForRegularBackupCount }
        let waitingRegularNames = Array(Set(results.flatMap(\.waitingOnRegularBackups))).sorted()
        let cleanupPostponed = results.contains(where: \.cleanupPostponed)
        let disconnected = results.contains(where: \.disconnected)
        let failingDrives = results.filter(\.driveFailing).map(\.destination.volumeName)
        let backupOnlyHeld = results.contains(where: \.backupOnlyBlocked)
        let confirmationHeld = results.contains(where: \.confirmationBlocked)
        let hadChanges = (copied + moved + archived + deleted + datesCorrected) > 0

        if !interrupted {
            let completedAt = Date()
            lastAutoSync = completedAt
            let anyCleanPass = hadChanges || results.contains {
                !$0.confirmationBlocked && $0.preflightIssue == nil && !$0.disconnected && $0.errors.isEmpty
            }
            if !disconnectedNow && anyCleanPass {
                backupSchedule.noteBackupCompleted(passStartedAt: passStartedAt, finishedAt: completedAt)
                lastCompletedBackupAt = completedAt
            }
            scheduleIdleBackupTimer(now: completedAt)
        }

        backupSyncPaused = interrupted
        // An automatic run with nothing to do leaves the last notice up, so its details stay too.
        let previousNoticeAt = backupSyncNoticeAt
        if interrupted {
            backupSyncNotice = auto ? "Backup paused while shooting" : "Backup paused — large files will resume next run"
            backupSyncNoticeIsWarning = false
            backupSyncNoticeAt = Date()
        } else if disconnected {
            backupSyncNotice = "Backup stopped because a drive was disconnected"
            backupSyncNoticeIsWarning = true
            backupSyncNoticeAt = Date()
        } else if !failingDrives.isEmpty {
            let names = failingDrives.joined(separator: ", ")
            backupSyncNotice = "Backup stopped — \(names) had repeated I/O errors and may be failing"
            backupSyncNoticeIsWarning = true
            backupSyncNoticeAt = Date()
        } else if backupOnlyHeld {
            if copied > 0 {
                backupSyncNotice = "Backed up \(copied.formatted()) new \(copied == 1 ? "file" : "files") · other changes held (captures exist only on backup)"
            } else {
                backupSyncNotice = "Backup paused — captures exist only on backup storage"
            }
            backupSyncNoticeIsWarning = true
            backupSyncNoticeAt = Date()
        } else if confirmationHeld {
            if copied > 0 {
                backupSyncNotice = "Backed up \(copied.formatted()) new \(copied == 1 ? "file" : "files") · overwrites/removals waiting for review in Trial Sync"
            } else {
                backupSyncNotice = "Backup paused for review — open Trial Sync to inspect changes"
            }
            backupSyncNoticeIsWarning = true
            backupSyncNoticeAt = Date()
        } else if !errors.isEmpty {
            let suffix = cleanupPostponed ? " — cleanup postponed" : ""
            backupSyncNotice = "Backup finished with \(errors.count.formatted()) \(errors.count == 1 ? "error" : "errors")\(suffix)"
            backupSyncNoticeIsWarning = true
            backupSyncNoticeAt = Date()
        } else if hadChanges || changedDuringCopy > 0 || cleanupPostponed || spaceSkipped > 0 || incompatibleSkipped > 0 || deferredForRegular > 0 {
            var parts: [String] = []
            if copied > repaired { parts.append("\((copied - repaired).formatted()) copied") }
            if repaired > 0 { parts.append("\(repaired.formatted()) damaged \(repaired == 1 ? "copy" : "copies") replaced") }
            if datesCorrected > 0 { parts.append("\(datesCorrected.formatted()) \(datesCorrected == 1 ? "date" : "dates") corrected") }
            if moved > 0 { parts.append("\(moved.formatted()) moved") }
            if archived > 0 { parts.append("\(archived.formatted()) archived") }
            if deleted > 0 { parts.append("\(deleted.formatted()) deleted") }
            // Files that changed on the primary mid-copy were skipped, not backed up: say so.
            if changedDuringCopy > 0 { parts.append("\(changedDuringCopy.formatted()) changed during copy, will retry") }
            if spaceSkipped > 0 { parts.append("\(spaceSkipped.formatted()) couldn't fit (low space)") }
            if incompatibleSkipped > 0 { parts.append("\(incompatibleSkipped.formatted()) skipped (incompatible filename)") }
            if deferredForRegular > 0 {
                let waiting = waitingRegularNames.isEmpty ? "regular backup" : waitingRegularNames.joined(separator: ", ")
                parts.append("\(deferredForRegular.formatted()) waiting on \(waiting)")
            }
            if cleanupPostponed { parts.append("cleanup postponed") }
            backupSyncNotice = "Backup synced: " + parts.joined(separator: " · ")
            backupSyncNoticeIsWarning = cleanupPostponed || spaceSkipped > 0 || incompatibleSkipped > 0 || deferredForRegular > 0
            backupSyncNoticeAt = Date()
        } else if let blockingIssue = results.compactMap(\.preflightIssue).first(where: { $0 != .driveNotConnected }) {
            backupSyncNotice = blockingIssue.message
            backupSyncNoticeIsWarning = true
            backupSyncNoticeAt = Date()
        } else if !auto {
            let issueMsg = results.compactMap(\.preflightIssue?.message).first
            backupSyncNotice = issueMsg ?? "Backups are up to date"
            backupSyncNoticeIsWarning = issueMsg != nil
            backupSyncNoticeAt = Date()
        }
        if backupSyncNoticeAt != previousNoticeAt {
            backupSyncIssues = results.flatMap { r in
                var list = r.errors.map { BackupIssue(volumeName: r.destination.volumeName, error: $0) }
                for reason in r.incompatibleSkippedReasons {
                    list.append(BackupIssue(volumeName: r.destination.volumeName, error: reason))
                }
                if r.spaceSkippedCount > 0 {
                    list.append(BackupIssue(
                        volumeName: r.destination.volumeName,
                        error: "\(r.spaceSkippedCount.formatted()) \(r.spaceSkippedCount == 1 ? "file" : "files") (\(Fmt.bytes(r.spaceSkippedBytes))) couldn't fit on drive"
                    ))
                }
                return list
            }
        }

        await refreshBackups(verifyHash: false)
        if auto && !interrupted && !disconnected {
            startAutoVerifyIfIdle()
        }
    }

    func refreshBackups(verifyHash: Bool, stop: StopFlag? = nil, settleWindow: TimeInterval? = nil) async {
        guard let project, !project.sessions.isEmpty else {
            backupSuggestions = []
            backupStatuses = []
            return
        }
        if verifyHash {
            guard !isVerifyingBackups else { return }
            isVerifyingBackups = true
            backupVerifyProgress = nil
        }
        defer {
            if verifyHash {
                isVerifyingBackups = false
                backupVerifyProgress = nil
            }
        }

        let sessions = project.sessions
        lastBackupRefresh = Date()
        lastBackupSessionIDs = Set(sessions.map(\.id))
        let configured = activeBackupDestinations
        let allConfigured = settings.backupDestinations
        let configuredIDs = Set(configured.map(\.id))
        let dismissed = settings.dismissedBackupSuggestions
        let suggestPatterns = settings.suggestPatternBackups
        let store = self.store
        let shouldStop: (@Sendable () -> Bool)? = stop.map { flag in { @Sendable in flag.isStopped } }

        let driveWatcher = self.driveWatcher

        let includeCaches = settings.includeCaptureOneCaches
        let effectiveSettleWindow = settleWindow ?? 20
        let (suggestions, statuses) = await Task.detached(priority: .utility) { () -> ([BackupSuggestion], [BackupStatus]) in
            driveWatcher?.watch(BackupDiscovery.externalVolumes().filter { FileWatcher.isReliable(for: $0) }.map(\.path))
            var discoveredMap: [String: BackupSuggestion] = [:]
            for s in BackupDiscovery.discover(for: sessions) {
                let dest = BackupDestination(primarySessionID: s.primarySession.id, backupURL: s.backupSession.url, volumeName: s.volumeName)
                if !configuredIDs.contains(dest.id) && !dismissed.contains(s.id) {
                    discoveredMap[s.id] = s
                }
            }
            if suggestPatterns {
                for s in BackupDiscovery.suggestFromPattern(for: sessions, existing: allConfigured) {
                    if discoveredMap[s.id] == nil && !configuredIDs.contains(s.id) && !dismissed.contains(s.id) {
                        discoveredMap[s.id] = s
                    }
                }
            }
            let discovered = discoveredMap.values.sorted { ($0.volumeName, $0.backupSession.url.path) < ($1.volumeName, $1.backupSession.url.path) }
            var out: [BackupStatus] = []
            for dest in configured {
                if verifyHash {
                    let destID = dest.id
                    let destName = dest.volumeName
                    Task { @MainActor in self.backupVerifyProgress = (destID, destName, 0, 0) }
                }
                let status = BackupVerifier.check(primary: project, destination: dest, store: store, verifyHash: verifyHash,
                                                  settleWindow: effectiveSettleWindow,
                                                  includeCaptureOneCaches: includeCaches,
                                                  shouldStop: shouldStop) { done, total in
                    if verifyHash {
                        let destID = dest.id
                        let destName = dest.volumeName
                        Task { @MainActor in self.backupVerifyProgress = (destID, destName, done, total) }
                    }
                }
                out.append(status)
            }
            return (discovered, out)
        }.value

        let configuredDestIDs = Set(settings.backupDestinations.map(\.id))
        freshDriveSuggestions.removeAll { s in
            !FileManager.default.fileExists(atPath: s.volumeURL.path)
                || (s.replacesDestinationID == nil && configuredDestIDs.contains("\(s.primarySession.id)|\(s.backupSession.url.path)"))
        }
        let freshIDs = Set(freshDriveSuggestions.map(\.id))
        backupSuggestions = freshDriveSuggestions + suggestions.filter { !freshIDs.contains($0.id) }
        backupStatuses = backupStatuses.mergingRefresh(statuses, activeDestinations: activeBackupDestinations)
        notifyBackupOnlyCaptures(backupOnlyWarnings)
        for s in backupStatuses where s.isConnected {
            if let space = s.spaceStatus {
                notifyLowSpace(volumeKey: s.destination.id, volumeName: s.destination.volumeName, status: space, isPrimary: false)
            }
        }
        if verifyHash {
            let connected = statuses.filter(\.isConnected)
            Self.logChecksumRun(connected, audit: AuditLog(directory: Self.supportDirectory))
            backupVerifyResult = BackupChecksumSummary(connected)
            backupVerifyResultAt = Date()
            notifyBackupProblems(connected)
        } else if let last = backupVerifyResult {
            // The row is hidden while a backup runs; don't bring back a problem the backup has fixed.
            let updated = last.updated(for: statuses)
            if updated != last {
                backupVerifyResult = updated
                backupVerifyResultAt = Date()
            }
        }
        refreshDerived()
    }

    /// Notifies once per newly found checksum mismatch count, so a background pass can't fail silently.
    private func notifyBackupProblems(_ statuses: [BackupStatus]) {
        let mismatches = statuses.reduce(0) { $0 + $1.checksumMismatchCount }
        defer { notifiedBackupMismatches = mismatches }
        guard mismatches > notifiedBackupMismatches else { return }
        SoundAlerts.play(.critical, enabled: settings.playAlertSounds)
        guard settings.notify else { return }
        let drives = statuses.filter { $0.checksumMismatchCount > 0 }.map(\.destination.volumeName).joined(separator: ", ")
        Notifier.post("Backup Checksum Mismatch",
                      "\(mismatches.formatted()) backed-up \(mismatches == 1 ? "file differs" : "files differ") from the session on \(drives). Syncing replaces them.")
    }

    private func checkPrimaryVolumeSpace() {
        guard let session = activeSession else {
            primarySpaceWarning = nil
            return
        }
        guard let status = VolumeSpaceStatus.probe(at: session.url) else { return }
        let rv = try? session.url.resourceValues(forKeys: [.volumeNameKey, .volumeUUIDStringKey])
        let volumeName = rv?.volumeName ?? "Startup Disk"
        let key = "primary|\(rv?.volumeUUIDString ?? volumeName)"
        primarySpaceWarning = status.severity >= .low ? (volumeName, status) : nil
        notifyLowSpace(volumeKey: key, volumeName: volumeName, status: status, isPrimary: true)
    }

    private func notifyLowSpace(volumeKey: String, volumeName: String, status: VolumeSpaceStatus, isPrimary: Bool) {
        let previous = notifiedSpaceSeverity[volumeKey] ?? .ok
        notifiedSpaceSeverity[volumeKey] = status.severity
        guard status.severity > previous, status.severity >= .low else { return }
        SoundAlerts.play(status.severity == .critical ? .critical : .warning, enabled: settings.playAlertSounds)
        guard settings.notify else { return }
        let title = status.severity == .critical
            ? "Critically Low Space on \(volumeName)"
            : "Low Space on \(volumeName)"
        let role = isPrimary ? "the session volume" : "backup drive \(volumeName)"
        let body = "Only \(status.formattedAvailable) free on \(role)."
        Notifier.post(title, body, id: "parity.low-space.\(volumeKey)")
    }

    /// Records each checksum run per destination, with a line per file that differs.
    static func logChecksumRun(_ statuses: [BackupStatus], audit: AuditLog) {
        for s in statuses where s.checksumCheckedCount > 0 || s.hashReadErrorCount > 0 || s.hashInterrupted {
            var parts = ["\(s.checksumCheckedCount) compared", "\(s.checksumMismatchCount) differ"]
            if s.hashReadErrorCount > 0 { parts.append("\(s.hashReadErrorCount) unreadable, will retry") }
            if s.hashInterrupted { parts.append("paused while shooting, \(s.checksumPendingCount) left") }
            audit.append(.init(action: "checksum-run", destination: s.destination.backupURL.path,
                               note: "dest=\(s.destination.volumeName): " + parts.joined(separator: ", ")))
            for rel in s.fileMismatchPaths {
                audit.append(.init(action: "checksum-mismatch", destination: s.destination.backupURL.appendingPathComponent(rel).path,
                                   note: "backup copy differs from the session; the next sync replaces it"))
            }
            if s.hashMismatchCount > 0 {
                audit.append(.init(action: "checksum-mismatch", destination: s.destination.backupURL.path,
                                   note: "\(s.hashMismatchCount) CR3 \(s.hashMismatchCount == 1 ? "frame differs" : "frames differ") from the session; the next sync replaces them"))
            }
        }
    }

    func acceptBackupSuggestion(_ suggestion: BackupSuggestion) {
        Task {
            let isNew = suggestion.isNewFolderSuggestion
            guard let mode = await confirmNewBackup(
                at: suggestion.backupSession.url, volumeName: suggestion.volumeName,
                for: suggestion.primarySession, isNew: isNew
            ) else { return }
            if isNew {
                do {
                    try FileManager.default.createDirectory(at: suggestion.backupSession.url, withIntermediateDirectories: true)
                } catch {
                    Diagnostics.captureCode(of: error, context: "create-backup-folder")
                    Self.showBackupAlert("Couldn’t create a folder for the backup", error.localizedDescription)
                    return
                }
            }
            let existingReplaced: BackupDestination? = suggestion.replacesDestinationID.flatMap { rid in
                settings.backupDestinations.first { $0.id == rid }
            }
            if let existingReplaced, existingReplaced.role == .regular && mode == .verifyOnly {
                let check = canModifyRegularBackup(existingReplaced, actionDescription: "switch to Verify Only")
                if !check.allowed, let reason = check.reason {
                    Self.showBackupAlert("Regular Backup Required", reason)
                    return
                }
            }
            let dest = BackupDestination(
                primarySessionID: suggestion.primarySession.id,
                backupURL: suggestion.backupSession.url,
                volumeName: suggestion.volumeName,
                volumeUUID: suggestion.volumeUUID,
                syncMode: mode,
                role: (mode == .sync ? (existingReplaced?.role ?? .regular) : .regular)
            )
            if let replaced = suggestion.replacesDestinationID,
               let index = settings.backupDestinations.firstIndex(where: { $0.id == replaced }) {
                // The drive was erased: what Parity knew about the old copy no longer applies.
                store?.removeBackupHashes(destinationID: replaced)
                clientHandoverStatuses[replaced] = nil
                settings.backupDestinations[index] = dest
                settings.backupDestinations = settings.backupDestinations.uniquedByID()
            } else if !settings.backupDestinations.contains(where: { $0.id == dest.id }) {
                settings.backupDestinations.append(dest)
            }
            insertCheckingBackupStatus(for: dest, replacing: suggestion.replacesDestinationID)
            freshDriveSuggestions.removeAll { $0.id == suggestion.id }
            backupSuggestions.removeAll { $0.id == suggestion.id }
            await refreshBackups(verifyHash: false)
            if isNew && mode == .sync {
                await runBackupSync(auto: false, approvals: [:])
            }
        }
    }

    private func notifySlowDrive(_ p: BackupSyncProgress) {
        guard let alert = slowDriveAlerts.alert(for: p) else { return }
        SoundAlerts.play(.warning, enabled: settings.playAlertSounds)
        guard settings.notify else { return }
        Notifier.post(alert.title, alert.body, id: "parity.slow-drive.\(p.destinationID)")
    }

    /// Active backup sync progresses ordered to match `backupStatuses`.
    var activeBackupSyncProgresses: [BackupSyncProgress] {
        guard !backupSyncProgressByDestination.isEmpty else { return [] }
        let order = Dictionary(uniqueKeysWithValues: backupStatuses.enumerated().map { ($1.destination.id, $0) })
        return backupSyncProgressByDestination.values.sorted { a, b in
            let ia = order[a.destinationID] ?? Int.max
            let ib = order[b.destinationID] ?? Int.max
            if ia != ib { return ia < ib }
            return a.volumeName.localizedStandardCompare(b.volumeName) == .orderedAscending
        }
    }

    /// True while `destinationID` is actively syncing or having its checksums verified.
    func isDestinationWorking(_ destinationID: String) -> Bool {
        if isSyncingBackups, backupSyncProgressByDestination[destinationID] != nil { return true }
        if isVerifyingBackups, backupVerifyProgress?.destinationID == destinationID { return true }
        return false
    }

    func dismissBackupSuggestion(_ suggestion: BackupSuggestion) {
        // A fresh drive is only offered once, so there's nothing to remember. Remembering it would hide
        // the offer if the same drive is formatted again later.
        if suggestion.isFreshDrive {
            freshDriveSuggestions.removeAll { $0.id == suggestion.id }
        } else {
            settings.dismissedBackupSuggestions.insert(suggestion.id)
        }
        backupSuggestions.removeAll { $0.id == suggestion.id }
    }

    /// Accepts the suggestion a notification's "Use as Backup…" button refers to, if it's still offered.
    func acceptBackupSuggestion(id: String) {
        guard let suggestion = backupSuggestions.first(where: { $0.id == id }) else { return }
        acceptBackupSuggestion(suggestion)
    }

    /// Offers a drive mounted at `volumeURL` as a backup for the active session if it was just
    /// formatted (Disk Utility's Erase unmounts the old volume and mounts the new, empty one).
    private func checkFreshDrive(_ volumeURL: URL) {
        guard settings.offerFreshDrives, let session = activeSession else { return }
        let minimum = settings.freshDriveMinimumBytes
        Task {
            let fresh = await Task.detached(priority: .utility) {
                BackupDiscovery.freshlyFormattedDrive(at: volumeURL, minimumCapacity: minimum)
            }.value
            if let fresh { offerFreshDrive(fresh, for: session) }
        }
    }

    func offerFreshDrive(_ fresh: FreshDrive, for session: SessionRef) {
        let volumePath = fresh.volumeURL.standardizedFileURL.path
        // Same name as an offline/missing backup of this session (whose drive UUID differs or folder
        // vanished): that drive was erased, so offer to re-point it rather than add a duplicate.
        // Never treat a still-mounted drive sharing a generic name like "Untitled" as erased.
        let erased = settings.backupDestinations.first { dest in
            guard dest.primarySessionID == session.id, dest.volumeName == fresh.volumeName else { return false }
            let sameUUID = (dest.volumeUUID != nil && dest.volumeUUID == fresh.volumeUUID)
            let stillPresent = FileManager.default.fileExists(atPath: dest.backupURL.path)
            return !stillPresent && !sameUUID
        }
        let folder: URL
        if let erased, erased.backupURL.standardizedFileURL.path.hasPrefix(volumePath + "/") {
            folder = erased.backupURL
        } else {
            folder = fresh.volumeURL.appendingPathComponent(session.name, isDirectory: true)
        }
        let suggestion = BackupSuggestion(
            primarySession: session, backupSession: SessionRef(url: folder),
            volumeName: fresh.volumeName, volumeURL: fresh.volumeURL, volumeUUID: fresh.volumeUUID,
            isNewFolderSuggestion: true, freshDriveCapacity: fresh.capacity, replacesDestinationID: erased?.id
        )
        freshDriveSuggestions.removeAll { $0.volumeURL.standardizedFileURL.path == volumePath }
        freshDriveSuggestions.insert(suggestion, at: 0)
        backupSuggestions.removeAll { $0.id == suggestion.id || $0.volumeURL.standardizedFileURL.path == volumePath }
        backupSuggestions.insert(suggestion, at: 0)
        AuditLog(directory: Self.supportDirectory).append(.init(
            action: "fresh-drive", destination: volumePath,
            note: "offered as a backup for \(session.name)", bytes: UInt64(fresh.capacity)
        ))

        guard settings.notify else { return }
        let title = erased != nil
            ? "\(fresh.volumeName) was erased"
            : "New \(Fmt.bytes(UInt64(fresh.capacity))) drive: \(fresh.volumeName)"
        let body = erased != nil
            ? "Copy \(session.name) to it again?"
            : "Use it to back up \(session.name)?"
        Notifier.post(title, body, id: "parity.fresh-drive.\(fresh.volumeUUID ?? volumePath)",
                      category: Notifier.freshDriveCategory, userInfo: [Notifier.suggestionIDKey: suggestion.id])
    }

    func addBackupDestination(for session: SessionRef) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Add Backup"
        panel.message = "Choose a drive or parent folder for \(session.name). Parity automatically creates a “\(session.name)” folder inside it (or uses an existing one if present)."
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await addBackupDestination(for: session, in: url) }
    }

    private func insertCheckingBackupStatus(for dest: BackupDestination, replacing replacedID: String? = nil) {
        let primaryCount = project?.files.filter {
            $0.session.id == dest.primarySessionID && $0.health == .intact && $0.bucket != .trash
        }.count ?? 0
        let placeholder = BackupStatus.checking(
            destination: dest,
            primaryCR3Count: primaryCount,
            spaceStatus: VolumeSpaceStatus.probe(at: dest.backupURL)
        )
        backupStatuses = backupStatuses.insertingCheckingPlaceholder(placeholder, replacing: replacedID)
    }

    private func addBackupDestination(for session: SessionRef, in chosen: URL) async {
        let target = await Task.detached(priority: .userInitiated) {
            BackupDiscovery.backupFolder(for: session, in: chosen)
        }.value
        guard target.resolvingSymlinksInPath() != session.url else {
            Self.showBackupAlert("That’s where \(session.name) itself is stored", "Choose a different drive or folder for the backup.")
            return
        }
        let isNew = !FileManager.default.fileExists(atPath: target.path)
        let volumeName = (try? chosen.resourceValues(forKeys: [.volumeNameKey]))?.volumeName ?? chosen.lastPathComponent
        guard let mode = await confirmNewBackup(at: target, volumeName: volumeName, for: session, isNew: isNew) else { return }
        if isNew {
            do {
                try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
            } catch {
                Diagnostics.captureCode(of: error, context: "create-backup-folder")
                Self.showBackupAlert("Couldn’t create a folder for the backup", error.localizedDescription)
                return
            }
        }
        let rv = try? target.resourceValues(forKeys: [.volumeNameKey, .volumeUUIDStringKey])
        let dest = BackupDestination(
            primarySessionID: session.id,
            backupURL: target,
            volumeName: rv?.volumeName ?? target.lastPathComponent,
            volumeUUID: rv?.volumeUUIDString,
            syncMode: mode
        )
        if !settings.backupDestinations.contains(where: { $0.id == dest.id }) {
            settings.backupDestinations.append(dest)
        }
        insertCheckingBackupStatus(for: dest)
        // Checksums follow when shooting is idle (see startAutoBackupWorkIfIdle).
        await refreshBackups(verifyHash: false)
        if isNew && mode == .sync {
            await runBackupSync(auto: false, approvals: [:], onlyDestinationID: dest.id)
        }
    }

    /// Before a backup is added: warns if it's on the same drive as the session, then asks whether to
    /// sync it or only verify it, unless a choice for new backups is saved. Nil when the user cancels.
    private func confirmNewBackup(at target: URL, volumeName: String, for session: SessionRef, isNew: Bool) async -> BackupSyncMode? {
        let sessionURL = session.url
        let sameDrive = await Task.detached(priority: .userInitiated) {
            BackupDiscovery.isOnSameDrive(target, as: sessionURL)
        }.value
        if sameDrive {
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "This backup is on the same drive as \(session.name)"
            alert.informativeText = "It protects against files being changed or deleted by mistake, but not against the drive failing, being lost or being damaged. For a real backup, use a separate drive."
            alert.addButton(withTitle: "Add Anyway")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        }
        if let mode = settings.defaultNewBackupMode { return mode }

        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Sync or verify the backup on “\(volumeName)”?"
        alert.informativeText = isNew
            ? "Sync copies \(session.name) there now and keeps the copy up to date. Verify Only never writes to the drive — choose it if you’re already backing up with another tool such as ChronoSync or Mirror and only want Parity to verify the copy."
            : "Sync keeps this copy up to date with \(session.name), copying new and changed files and moving removed files into _Parity. Verify Only never writes to the drive — choose it if you’re already backing up with another tool such as ChronoSync or Mirror and only want Parity to verify the copy."
        let sync = alert.addButton(withTitle: "Sync")
        let verify = alert.addButton(withTitle: "Verify Only")
        alert.addButton(withTitle: "Cancel")
        // Return picks what used to happen without asking: sync a new folder, only verify an existing copy.
        if !isNew {
            sync.keyEquivalent = ""
            verify.keyEquivalent = "\r"
        }
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = "Use this for new backup drives"
        let mode: BackupSyncMode
        switch alert.runModal() {
        case .alertFirstButtonReturn: mode = .sync
        case .alertSecondButtonReturn: mode = .verifyOnly
        default: return nil
        }
        if alert.suppressionButton?.state == .on { settings.newBackupMode = mode.rawValue }
        return mode
    }

    private static func showBackupAlert(_ title: String, _ text: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.runModal()
    }

    enum BackupWarningKind {
        case folderMissing
        case volumeUUIDMismatch
        case wholeDrive
        case sameDrive
        case lowSpace(VolumeSpaceStatus)
        case preflight(BackupPreflightIssue)
        case incomplete
    }

    /// Presents a tailored native macOS alert with direct resolution actions when the user clicks
    /// an orange warning on a backup row.
    func resolveBackupWarning(_ kind: BackupWarningKind, for status: BackupStatus) {
        let dest = settings.backupDestinations.first(where: { $0.id == status.destination.id }) ?? status.destination
        let session = sessions.first(where: { $0.id == dest.primarySessionID }) ?? activeSession
        NSApp.activate(ignoringOtherApps: true)

        switch kind {
        case .folderMissing, .preflight(.destinationFolderMissing):
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Backup Folder Missing on \(dest.volumeName)"
            alert.informativeText = "The backup folder “\(dest.backupURL.lastPathComponent)” isn’t at \(dest.backupURL.path). It may have been deleted, moved, or renamed."
            alert.addButton(withTitle: "Recreate Folder & Re-sync")
            alert.addButton(withTitle: "Relocate Folder…")
            alert.addButton(withTitle: "Remove Backup")
            alert.addButton(withTitle: "Cancel")
            switch alert.runModal() {
            case .alertFirstButtonReturn:
                recreateAndResyncBackup(dest)
            case .alertSecondButtonReturn:
                relocateBackupDestination(dest, for: session)
            case .alertThirdButtonReturn:
                removeBackupDestination(dest)
            default:
                break
            }

        case .volumeUUIDMismatch, .preflight(.volumeUUIDMismatch):
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Different Drive Named “\(dest.volumeName)” Mounted"
            alert.informativeText = "The drive currently mounted as “\(dest.volumeName)” has a different volume ID than the original backup drive (it may have been erased or swapped). Reconnect the original drive, or switch this backup to the mounted drive."
            alert.addButton(withTitle: "Use This Drive Instead")
            alert.addButton(withTitle: "Remove Backup")
            alert.addButton(withTitle: "Cancel")
            switch alert.runModal() {
            case .alertFirstButtonReturn:
                rebindBackupToMountedDrive(dest)
            case .alertSecondButtonReturn:
                removeBackupDestination(dest)
            default:
                break
            }

        case .wholeDrive, .preflight(.destinationIsWholeDrive):
            let sessionName = session?.name ?? "Session"
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Backup Set to Whole Drive “\(dest.volumeName)”"
            alert.informativeText = "Parity won’t sync directly to a drive’s root folder so other files on the drive aren’t touched. Move this backup into a “\(sessionName)” folder on \(dest.volumeName) instead?"
            alert.addButton(withTitle: "Use “\(sessionName)” Folder")
            alert.addButton(withTitle: "Remove Backup")
            alert.addButton(withTitle: "Cancel")
            switch alert.runModal() {
            case .alertFirstButtonReturn:
                moveWholeDriveBackupToSessionFolder(dest, sessionName: sessionName)
            case .alertSecondButtonReturn:
                removeBackupDestination(dest)
            default:
                break
            }

        case .sameDrive:
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Backup Is on the Same Drive as the Session"
            alert.informativeText = "This backup protects against accidental edits or deletions, but won’t survive that drive failing or being lost."
            alert.addButton(withTitle: "Choose Different Drive…")
            alert.addButton(withTitle: "Remove Backup")
            alert.addButton(withTitle: "Keep Anyway")
            switch alert.runModal() {
            case .alertFirstButtonReturn:
                relocateBackupDestination(dest, for: session)
            case .alertSecondButtonReturn:
                removeBackupDestination(dest)
            default:
                break
            }

        case .lowSpace(let space):
            let threshold = VolumeSpaceStatus.warningThreshold(forTotalBytes: space.totalBytes)
            let desiredFree = threshold &+ 10_000_000_000
            let targetBytes = desiredFree > space.availableBytes ? (desiredFree - space.availableBytes) : 10_000_000_000
            let title = space.severity == .critical
                ? "Critically Low Space on \(dest.volumeName)"
                : "Low Space on \(dest.volumeName)"
            let baseText = "Only \(space.formattedAvailable) free on \(dest.volumeName). Free up space on the drive or switch to a larger backup drive."
            presentSpaceResolutionDialog(
                dest: dest,
                session: session,
                hasArchive: hasBackupArchive(for: dest),
                title: title,
                baseText: baseText,
                targetBytesToFree: targetBytes,
                retrySyncAfterReclaim: false
            )

        case .preflight(.insufficientSpace(let needed, let available)):
            let shortfall = needed > available ? (needed - available) : needed
            let targetBytes = shortfall &+ 5_000_000_000
            let baseText = "This sync needs \(Fmt.bytes(needed)), but only \(Fmt.bytes(available)) is available on \(dest.volumeName)."
            presentSpaceResolutionDialog(
                dest: dest,
                session: session,
                hasArchive: hasBackupArchive(for: dest),
                title: "Not Enough Space on \(dest.volumeName)",
                baseText: baseText,
                targetBytesToFree: targetBytes,
                retrySyncAfterReclaim: true
            )

        case .preflight(.permissionDenied(let detail)):
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Permission Denied on \(dest.volumeName)"
            alert.informativeText = "Parity couldn’t access \(dest.volumeName) (\(detail)). Allow Parity access in System Settings › Privacy & Security › Files & Folders."
            alert.addButton(withTitle: "Open Privacy Settings")
            alert.addButton(withTitle: "Retry")
            alert.addButton(withTitle: "Cancel")
            switch alert.runModal() {
            case .alertFirstButtonReturn:
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders") {
                    NSWorkspace.shared.open(url)
                }
            case .alertSecondButtonReturn:
                Task { await refreshBackups(verifyHash: false) }
            default:
                break
            }

        case .preflight(.destinationOpenInCaptureOne):
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Backup Session Open in Capture One"
            alert.informativeText = "Capture One currently has the backup copy on \(dest.volumeName) open. Close it or switch back to the master session before syncing."
            if session != nil {
                alert.addButton(withTitle: "Open Master Session")
            }
            alert.addButton(withTitle: "Retry Sync")
            alert.addButton(withTitle: "Cancel")
            let response = alert.runModal()
            if let session, response == .alertFirstButtonReturn {
                openMasterSession(session)
            } else if (session != nil && response == .alertSecondButtonReturn)
                        || (session == nil && response == .alertFirstButtonReturn) {
                syncBackupsNow(onlyDestinationID: dest.id)
            }

        case .preflight(let issue):
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Backup Issue on \(dest.volumeName)"
            alert.informativeText = issue.message
            let mounted = FileManager.default.fileExists(atPath: dest.backupURL.path)
            if mounted {
                alert.addButton(withTitle: "Reveal in Finder")
            }
            alert.addButton(withTitle: "Remove Backup")
            alert.addButton(withTitle: "OK")
            let response = alert.runModal()
            if mounted && response == .alertFirstButtonReturn {
                NSWorkspace.shared.activateFileViewerSelecting([dest.backupURL])
            } else if (!mounted && response == .alertFirstButtonReturn)
                        || (mounted && response == .alertSecondButtonReturn) {
                removeBackupDestination(dest)
            }

        case .incomplete:
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "\(dest.volumeName) Needs Attention"
            var parts: [String] = []
            if status.missingCount > 0 { parts.append("\(Fmt.plural(status.missingCount, "CR3")) not copied yet") }
            if status.fileMissingCount > 0 { parts.append("\(Fmt.plural(status.fileMissingCount, "other file")) missing") }
            if status.fileOutOfDateCount > 0 { parts.append("\(Fmt.plural(status.fileOutOfDateCount, "other file")) out of date") }
            if status.damagedCount > 0 { parts.append("\(Fmt.plural(status.damagedCount, "damaged file"))") }
            if status.hashMismatchCount > 0 { parts.append("\(Fmt.plural(status.hashMismatchCount, "CR3 checksum mismatch", "CR3 checksum mismatches"))") }
            if status.fileMismatchCount > 0 { parts.append("\(Fmt.plural(status.fileMismatchCount, "other file differs", "other files differ"))") }
            if status.hashReadErrorCount > 0 { parts.append("\(Fmt.plural(status.hashReadErrorCount, "unreadable file"))") }
            let summary = parts.isEmpty ? "Some files on \(dest.volumeName) don’t match the session." : parts.joined(separator: ", ") + "."
            if dest.syncMode == .sync {
                let archiveNote = dest.isClientDrive ? "" : " (previous versions are kept in _Parity)"
                alert.informativeText = "\(summary) Run a sync to copy missing files and replace any damaged copies\(archiveNote)."
                alert.addButton(withTitle: "Repair & Sync Now")
                alert.addButton(withTitle: "Open Trial Sync…")
                alert.addButton(withTitle: "Cancel")
                switch alert.runModal() {
                case .alertFirstButtonReturn:
                    syncBackupsNow(onlyDestinationID: dest.id)
                case .alertSecondButtonReturn:
                    showTrialSync(for: dest.id)
                default:
                    break
                }
            } else {
                alert.informativeText = "\(summary) This backup is currently set to Verify Only. Switch to Sync to repair and update it automatically, or re-check its checksums."
                alert.addButton(withTitle: "Switch to Sync & Repair")
                alert.addButton(withTitle: "Verify Checksums")
                alert.addButton(withTitle: "Cancel")
                switch alert.runModal() {
                case .alertFirstButtonReturn:
                    setBackupSyncMode(dest, mode: .sync)
                    syncBackupsNow(onlyDestinationID: dest.id)
                case .alertSecondButtonReturn:
                    verifyBackupsWithHash()
                default:
                    break
                }
            }
        }
    }

    private func presentSpaceResolutionDialog(
        dest: BackupDestination,
        session: SessionRef?,
        hasArchive: Bool,
        title: String,
        baseText: String,
        targetBytesToFree: UInt64,
        retrySyncAfterReclaim: Bool
    ) {
        let store = self.store
        let op = self.op
        Task {
            let reclaimPlan: ArchiveReclaimPlan?
            if hasArchive, let session {
                reclaimPlan = await Task.detached(priority: .userInitiated) {
                    BackupArchiveReclaimer.plan(
                        primaryRoot: session.url,
                        backupRoot: dest.backupURL,
                        destinationID: dest.id,
                        volumeName: dest.volumeName,
                        targetBytesToFree: targetBytesToFree,
                        store: store
                    )
                }.value
            } else {
                reclaimPlan = nil
            }

            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = title

            if let plan = reclaimPlan, plan.canReclaim {
                var detail = "\(baseText)\n\nParity can reclaim \(Fmt.bytes(plan.reclaimableBytes)) by rotating out \(Fmt.plural(plan.entriesToRemove.count, "oldest archived file")) from this session’s _Parity folder."
                if plan.protectedCount > 0 {
                    detail += " \(Fmt.plural(plan.protectedCount, "unique camera capture")) (\(Fmt.bytes(plan.protectedBytes))) not matched in the session will be kept."
                }
                let unprotected = plan.unprotectedEntries
                if !unprotected.isEmpty {
                    let preview = unprotected.prefix(5).map { $0.url.lastPathComponent }.joined(separator: ", ")
                    let more = unprotected.count > 5 ? " and \(unprotected.count - 5) more" : ""
                    detail += "\n\nUnprotected files to remove (exports, sidecars, edits): \(preview)\(more)."
                }
                if !plan.mismatchedCaptures.isEmpty {
                    detail += "\n\nWarning: \(Fmt.plural(plan.mismatchedCaptures.count, "archived capture")) differed from the session copy and will be kept — the session copy may be damaged."
                }
                alert.informativeText = detail
                let primaryLabel = (retrySyncAfterReclaim && plan.satisfiesTarget)
                    ? "Reclaim \(Fmt.bytes(plan.reclaimableBytes)) & Retry Sync"
                    : "Reclaim \(Fmt.bytes(plan.reclaimableBytes)) from _Parity"
                alert.addButton(withTitle: primaryLabel)
                alert.addButton(withTitle: "Reveal _Parity Archive")
                alert.addButton(withTitle: "Reveal Drive in Finder")
                alert.addButton(withTitle: "Cancel")

                switch alert.runModal() {
                case .alertFirstButtonReturn:
                    let audit = op?.audit
                    let result = await Task.detached(priority: .userInitiated) {
                        BackupArchiveReclaimer.execute(plan: plan, audit: audit, store: store)
                    }.value
                    // Files whose master copy went (or changed) while the dialog was open are kept.
                    let kept = result.skippedChangedCount > 0
                        ? " Kept \(Fmt.plural(result.skippedChangedCount, "file")) that changed in the session since the check."
                        : ""
                    let mismatchNote = !result.mismatchedCaptures.isEmpty
                        ? " \(Fmt.plural(result.mismatchedCaptures.count, "archived capture")) differed from the session copy and was kept — check the session copy for damage."
                        : ""
                    if result.succeeded {
                        backupSyncNotice = "Reclaimed \(Fmt.bytes(result.bytesFreed)) (\(Fmt.plural(result.removedCount, "archived file"))) from _Parity on \(dest.volumeName).\(kept)\(mismatchNote)"
                        backupSyncNoticeIsWarning = result.skippedChangedCount > 0 || !result.mismatchedCaptures.isEmpty
                    } else {
                        backupSyncNotice = "Reclaimed \(Fmt.bytes(result.bytesFreed)) from _Parity on \(dest.volumeName), with \(Fmt.plural(result.errors.count, "error")).\(kept)\(mismatchNote)"
                        backupSyncNoticeIsWarning = true
                    }
                    backupSyncNoticeAt = Date()
                    await refreshBackups(verifyHash: false)
                    if retrySyncAfterReclaim && plan.satisfiesTarget && result.succeeded && result.skippedChangedCount == 0 {
                        syncBackupsNow(onlyDestinationID: dest.id)
                    }
                case .alertSecondButtonReturn:
                    revealBackupArchive(for: dest)
                case .alertThirdButtonReturn:
                    NSWorkspace.shared.activateFileViewerSelecting([dest.backupURL])
                default:
                    break
                }
            } else {
                var detail = baseText
                if let plan = reclaimPlan, plan.protectedCount > 0 {
                    detail += "\n\nThis session’s _Parity folder only contains \(Fmt.plural(plan.protectedCount, "unique camera capture")) (\(Fmt.bytes(plan.protectedBytes))) not matched in the session, so nothing was selected for automatic rotation."
                }
                if let plan = reclaimPlan, !plan.mismatchedCaptures.isEmpty {
                    detail += "\n\nWarning: \(Fmt.plural(plan.mismatchedCaptures.count, "archived capture")) differed from the session copy and was kept — the session copy may be damaged."
                }
                alert.informativeText = detail
                alert.addButton(withTitle: "Reveal Drive in Finder")
                if hasArchive {
                    alert.addButton(withTitle: "Reveal _Parity Archive")
                }
                alert.addButton(withTitle: "Remove Backup")
                alert.addButton(withTitle: "Cancel")
                let response = alert.runModal()
                if response == .alertFirstButtonReturn {
                    NSWorkspace.shared.activateFileViewerSelecting([dest.backupURL])
                } else if hasArchive && response == .alertSecondButtonReturn {
                    revealBackupArchive(for: dest)
                } else if (!hasArchive && response == .alertSecondButtonReturn)
                            || (hasArchive && response == .alertThirdButtonReturn) {
                    removeBackupDestination(dest)
                }
            }
        }
    }

    private func recreateAndResyncBackup(_ dest: BackupDestination) {
        Task {
            do {
                try FileManager.default.createDirectory(at: dest.backupURL, withIntermediateDirectories: true)
            } catch {
                Diagnostics.captureCode(of: error, context: "recreate-backup-folder")
                Self.showBackupAlert("Couldn’t recreate the backup folder", error.localizedDescription)
                return
            }
            store?.removeBackupHashes(destinationID: dest.id)
            var updated = dest
            updated.syncMode = .sync
            if let idx = settings.backupDestinations.firstIndex(where: { $0.id == dest.id }) {
                settings.backupDestinations[idx] = updated
            }
            pendingBackupPlans[dest.id] = nil
            backupSyncResults[dest.id] = nil
            insertCheckingBackupStatus(for: updated, replacing: dest.id)
            await refreshBackups(verifyHash: false)
            await runBackupSync(auto: false, approvals: [:], onlyDestinationID: updated.id)
        }
    }

    private func relocateBackupDestination(_ dest: BackupDestination, for session: SessionRef?) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Select Backup Folder"
        let sessionName = session?.name ?? dest.backupURL.lastPathComponent
        panel.message = "Choose the moved backup folder, or a drive/parent folder for \(sessionName). Parity automatically uses or creates a “\(sessionName)” folder inside it."
        if let vol = BackupVolumeCheck.mountedVolume(for: dest.backupURL) {
            panel.directoryURL = vol
        }
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let chosen = panel.url else { return }
        Task {
            let target: URL
            if let session {
                target = await Task.detached(priority: .userInitiated) {
                    BackupDiscovery.backupFolder(for: session, in: chosen)
                }.value
                guard target.resolvingSymlinksInPath() != session.url else {
                    Self.showBackupAlert("That’s where \(session.name) itself is stored", "Choose a different drive or folder for the backup.")
                    return
                }
            } else {
                target = chosen.standardizedFileURL
            }
            let isNew = !FileManager.default.fileExists(atPath: target.path)
            if isNew {
                do {
                    try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
                } catch {
                    Diagnostics.captureCode(of: error, context: "relocate-backup-folder")
                    Self.showBackupAlert("Couldn’t create a folder for the backup", error.localizedDescription)
                    return
                }
            }
            let rv = try? target.resourceValues(forKeys: [.volumeNameKey, .volumeUUIDStringKey])
            let updated = BackupDestination(
                primarySessionID: dest.primarySessionID,
                backupURL: target,
                volumeName: rv?.volumeName ?? target.lastPathComponent,
                volumeUUID: rv?.volumeUUIDString,
                syncMode: dest.syncMode,
                role: dest.role
            )
            if dest.role == .regular {
                let simulated = settings.backupDestinations.map { $0.id == dest.id ? updated : $0 }
                let strandedClients = simulated.filter {
                    $0.primarySessionID == dest.primarySessionID && $0.isClientDrive
                        && ClientDrivePolicy.qualifyingRegularBackups(for: $0, among: simulated).isEmpty
                }
                if !strandedClients.isEmpty {
                    let names = strandedClients.map(\.volumeName).joined(separator: ", ")
                    Self.showBackupAlert(
                        "Separate Drive Required",
                        "Can’t move \(dest.volumeName) there because client drive \(names) needs a regular Sync backup on a separate physical drive."
                    )
                    return
                }
            }
            store?.removeBackupHashes(destinationID: dest.id)
            pendingBackupPlans[dest.id] = nil
            backupSyncResults[dest.id] = nil
            clientHandoverStatuses[dest.id] = nil
            if let idx = settings.backupDestinations.firstIndex(where: { $0.id == dest.id }) {
                settings.backupDestinations[idx] = updated
                settings.backupDestinations = settings.backupDestinations.uniquedByID()
            }
            insertCheckingBackupStatus(for: updated, replacing: dest.id)
            await refreshBackups(verifyHash: false)
            if isNew && updated.syncMode == .sync {
                await runBackupSync(auto: false, approvals: [:], onlyDestinationID: updated.id)
            }
        }
    }

    private func rebindBackupToMountedDrive(_ dest: BackupDestination) {
        Task {
            guard let vol = BackupVolumeCheck.mountedVolume(for: dest.backupURL) else {
                Self.showBackupAlert("Drive Not Mounted", "Reconnect “\(dest.volumeName)” and try again.")
                return
            }
            if !FileManager.default.fileExists(atPath: dest.backupURL.path) {
                do {
                    try FileManager.default.createDirectory(at: dest.backupURL, withIntermediateDirectories: true)
                } catch {
                    Diagnostics.captureCode(of: error, context: "rebind-backup-folder")
                    Self.showBackupAlert("Couldn’t create the backup folder", error.localizedDescription)
                    return
                }
            }
            let rv = try? vol.resourceValues(forKeys: [.volumeNameKey, .volumeUUIDStringKey])
            let updated = BackupDestination(
                primarySessionID: dest.primarySessionID,
                backupURL: dest.backupURL,
                volumeName: rv?.volumeName ?? dest.volumeName,
                volumeUUID: rv?.volumeUUIDString,
                syncMode: dest.syncMode,
                role: dest.role
            )
            store?.removeBackupHashes(destinationID: dest.id)
            pendingBackupPlans[dest.id] = nil
            backupSyncResults[dest.id] = nil
            clientHandoverStatuses[dest.id] = nil
            if let idx = settings.backupDestinations.firstIndex(where: { $0.id == dest.id }) {
                settings.backupDestinations[idx] = updated
            }
            insertCheckingBackupStatus(for: updated, replacing: dest.id)
            await refreshBackups(verifyHash: false)
            if updated.syncMode == .sync {
                await runBackupSync(auto: false, approvals: [:], onlyDestinationID: updated.id)
            }
        }
    }

    private func moveWholeDriveBackupToSessionFolder(_ dest: BackupDestination, sessionName: String) {
        Task {
            let target = dest.backupURL.appendingPathComponent(sessionName, isDirectory: true).standardizedFileURL
            if !FileManager.default.fileExists(atPath: target.path) {
                do {
                    try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
                } catch {
                    Diagnostics.captureCode(of: error, context: "whole-drive-to-folder")
                    Self.showBackupAlert("Couldn’t create “\(sessionName)” on \(dest.volumeName)", error.localizedDescription)
                    return
                }
            }
            let rv = try? target.resourceValues(forKeys: [.volumeNameKey, .volumeUUIDStringKey])
            let updated = BackupDestination(
                primarySessionID: dest.primarySessionID,
                backupURL: target,
                volumeName: rv?.volumeName ?? dest.volumeName,
                volumeUUID: rv?.volumeUUIDString ?? dest.volumeUUID,
                syncMode: dest.syncMode,
                role: dest.role
            )
            store?.removeBackupHashes(destinationID: dest.id)
            pendingBackupPlans[dest.id] = nil
            backupSyncResults[dest.id] = nil
            clientHandoverStatuses[dest.id] = nil
            if let idx = settings.backupDestinations.firstIndex(where: { $0.id == dest.id }) {
                settings.backupDestinations[idx] = updated
                settings.backupDestinations = settings.backupDestinations.uniquedByID()
            }
            insertCheckingBackupStatus(for: updated, replacing: dest.id)
            await refreshBackups(verifyHash: false)
            if updated.syncMode == .sync {
                await runBackupSync(auto: false, approvals: [:], onlyDestinationID: updated.id)
            }
        }
    }

    func removeBackupDestination(_ dest: BackupDestination) {
        let liveDest = settings.backupDestinations.first(where: { $0.id == dest.id }) ?? dest
        let check = canModifyRegularBackup(liveDest, actionDescription: "remove")
        if !check.allowed, let reason = check.reason {
            Self.showBackupAlert("Regular Backup Required", reason)
            return
        }
        settings.backupDestinations.removeAll { $0.id == dest.id }
        backupStatuses.removeAll { $0.id == dest.id }
        pendingBackupPlans[dest.id] = nil
        backupSyncResults[dest.id] = nil
        clientHandoverStatuses[dest.id] = nil
        store?.removeBackupHashes(destinationID: dest.id)
        Task { await refreshBackups(verifyHash: false) }
    }

    func verifyBackupsWithHash() {
        Task { await refreshBackups(verifyHash: true) }
    }

    // MARK: Reset

    /// Asks first, then forgets every backup destination and the Capture One sessions Parity is
    /// following. Nothing on disk changes: sessions, cards and backup drives are left exactly as they are.
    func confirmAndReset() {
        guard !isSyncingBackups else {
            Self.showBackupAlert("A backup is running", "Pause or finish the backup before resetting Parity.")
            return
        }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Reset Parity?"
        alert.informativeText = "Parity forgets all its backup destinations and the Capture One sessions it's following, so you can start fresh. Nothing is deleted from your sessions, cards or backup drives, and your settings stay as they are."
        let resetButton = alert.addButton(withTitle: "Reset")
        resetButton.hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        reset()
    }

    /// Forgets backup destinations (with their stored checksums and resume records), dismissed backup
    /// suggestions, added project folders and the followed Capture One session. Settings are kept.
    func reset() {
        if isAutoVerifying { autoVerifyStop?.stop() }
        let destinations = settings.backupDestinations
        for dest in destinations { store?.removeBackupHashes(destinationID: dest.id) }
        settings.backupDestinations = []
        settings.dismissedBackupSuggestions = []
        settings.projectRoots = []
        c1Session = nil
        backupStatuses = []
        backupSuggestions = []
        pendingBackupPlans = [:]
        backupSyncResults = [:]
        clientHandoverStatuses = [:]
        AuditLog(directory: Self.supportDirectory).append(.init(
            action: "reset",
            note: "forgot \(destinations.count) backup destination\(destinations.count == 1 ? "" : "s") and the followed sessions; nothing on disk changed"
        ))
        Task { await rescanProject() }
    }

    // MARK: Wrap Report & Finder Helpers

    /// Whether there is anything to report: frames in the session, or a backup of it.
    var canCopyWrapNotes: Bool {
        !sessions.isEmpty && (!(project?.files.isEmpty ?? true) || !activeBackupDestinations.isEmpty)
    }

    /// Copy Wrap Report posts a notification when getting the report ready took at least this long.
    static let wrapNotesNotifyAfter: TimeInterval = 5
    /// How long Copy Wrap Report waits for a checksum run that was already going before copying anyway.
    static let wrapNotesWaitLimit: TimeInterval = 30

    private func prepareWrapBackups(forceHashVerify: Bool = false, settleWindow: TimeInterval? = nil) async {
        guard !activeBackupDestinations.isEmpty else { return }
        // Don't run concurrent verification against drives currently being synced.
        if isSyncingBackups { return }
        // Only one checksum run goes at a time. An idle check is stopped (checksums already
        // compared are kept, so this run carries on from there); any other run gets a short
        // while to finish. Past that, the notes report what is known rather than wait on a
        // drive that may have stopped responding.
        if isAutoVerifying { autoVerifyStop?.stop() }
        let deadline = Date().addingTimeInterval(Self.wrapNotesWaitLimit)
        while isVerifyingBackups, Date() < deadline {
            do { try await Task.sleep(for: .milliseconds(250)) } catch { break }
        }
        guard !isSyncingBackups else { return }
        let shouldVerify = (forceHashVerify || settings.hashVerifyBackups) && !isVerifyingBackups
        await refreshBackups(verifyHash: shouldVerify, settleWindow: settleWindow)
        for dest in activeBackupDestinations where dest.isClientDrive {
            if let status = await evaluateClientHandover(for: dest) {
                clientHandoverStatuses[dest.id] = status
            }
        }
    }

    func copyWrapNotes() {
        guard !isPreparingWrapNotes, project != nil else { return }
        isPreparingWrapNotes = true
        wrapNotesCopied = false
        let started = Date()
        Task {
            await prepareWrapBackups()
            isPreparingWrapNotes = false
            guard let project else { return }
            let text = WrapNotes.format(
                project: project,
                days: days,
                gaps: settings.detectDroppedFrames ? gaps : [],
                resolutions: resolutions,
                backups: backupStatuses,
                clientHandoverStatuses: clientHandoverStatuses,
                proxyGracePeriod: settings.proxyGracePeriod
            )
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            // Copying straight away is confirmed in the menu. After a long wait the menu may have closed,
            // so say so with a notification.
            if settings.notify, Date().timeIntervalSince(started) >= Self.wrapNotesNotifyAfter {
                let name = activeSession?.name ?? project.sessions.first?.name ?? "the session"
                Notifier.post("Wrap report copied", "The wrap report for \(name) is on the clipboard, ready to paste.",
                              id: "parity.wrap-notes")
            }
            wrapNotesCopied = true
            try? await Task.sleep(for: .seconds(2))
            wrapNotesCopied = false
        }
    }

    func exportWrapReport() {
        guard !isPreparingWrapNotes, project != nil else { return }
        isPreparingWrapNotes = true
        wrapReportExported = false
        Task {
            await prepareWrapBackups()
            isPreparingWrapNotes = false
            guard let project else { return }
            let markdown = WrapNotes.formatMarkdownReport(
                project: project,
                days: days,
                gaps: settings.detectDroppedFrames ? gaps : [],
                resolutions: resolutions,
                backups: backupStatuses,
                clientHandoverStatuses: clientHandoverStatuses,
                proxyGracePeriod: settings.proxyGracePeriod
            )
            let panel = NSSavePanel()
            panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
            panel.canCreateDirectories = true
            panel.nameFieldStringValue = WrapNotes.suggestedReportFilename(sessions: project.sessions)
            if let session = activeSession {
                panel.directoryURL = session.url
            }
            NSApp.activate(ignoringOtherApps: true)
            guard panel.runModal() == .OK, let url = panel.url else { return }
            do {
                try markdown.write(to: url, atomically: true, encoding: .utf8)
                NSWorkspace.shared.activateFileViewerSelecting([url])
                wrapReportExported = true
                try? await Task.sleep(for: .seconds(2))
                wrapReportExported = false
            } catch {
                Diagnostics.capture(error, context: "export-wrap-report")
            }
        }
    }

    func revealActiveSession() {
        guard let session = activeSession else { return }
        NSWorkspace.shared.activateFileViewerSelecting([session.url])
    }

    func revealRecovered(_ card: CardModel) {
        if !card.lastRecoveredURLs.isEmpty {
            NSWorkspace.shared.activateFileViewerSelecting(card.lastRecoveredURLs)
        } else if let session = activeSession {
            let folder = session.recoveredFolder
            let target = FileManager.default.fileExists(atPath: folder.path) ? folder : session.captureFolder
            NSWorkspace.shared.activateFileViewerSelecting([target])
        }
    }

    // MARK: Cards

    private func volumeMounted(_ url: URL) {
        if let ref = CardDiscovery.card(at: url) {
            addCard(ref)
        } else {
            checkFreshDrive(url)
            Task {
                await refreshBackups(verifyHash: false)
                lastAutoSync = nil
                startAutoBackupWorkIfIdle()
            }
        }
    }

    private func volumeUnmounted(_ url: URL) {
        let hadCard = cards.contains { $0.ref.volumeURL.standardizedFileURL == url.standardizedFileURL }
        if hadCard {
            cards.removeAll { $0.ref.volumeURL.standardizedFileURL == url.standardizedFileURL }
            refreshDerived()
        } else {
            Task { await refreshBackups(verifyHash: false) }
        }
    }

    private func addCard(_ ref: CardRef) {
        guard !cards.contains(where: { $0.ref.volumeURL == ref.volumeURL }) else { return }
        let card = CardModel(ref: ref)
        cards.append(card)
        Diagnostics.breadcrumb("card mounted", category: "card")
        scan(card)
    }

    func scan(_ card: CardModel, preserveErrors: Bool = false) {
        card.phase = .scanning(done: 0, total: 0)
        if !preserveErrors { card.errors = [] }
        let ref = card.ref
        Task {
            if project == nil { await rescanProject() }
            let (files, otherMedia, hadErrors) = await Task.detached(priority: .userInitiated) { () -> ([CardFile], [CardMediaFile], Bool) in
                let rawScan = CardScanner.scanWithErrors(ref, progress: { done, total in
                    Task { @MainActor in card.phase = .scanning(done: done, total: total) }
                })
                let mediaScan = CardScanner.scanMediaWithErrors(ref)
                return (rawScan.files, mediaScan.media, rawScan.hadErrors || mediaScan.hadErrors)
            }.value
            // Card may have been ejected/unmounted while scanning.
            guard cards.contains(where: { $0.id == card.id }) else { return }
            card.files = files
            card.otherMedia = otherMedia
            card.scanHadErrors = hadErrors
            guard let project else { card.phase = .failed("No project loaded"); return }
            let report = Reconciler.reconcile(card: ref, files: files, project: project, otherMedia: otherMedia, scanHadErrors: hadErrors)
            card.report = report
            card.phase = .ready
            let keys = report.relevant.filter { $0.verdict != .unreadable }.compactMap { $0.file.key?.description }
            store?.recordCardScan(cardID: ref.id, name: ref.name, bodies: report.bodies, frameKeys: keys)
            refreshDerived()
            notifyCardResult(card)
        }
    }

    private func notifyCardResult(_ card: CardModel) {
        guard settings.notify, let r = card.report else { return }
        let repair = r.count(.repair), missing = r.count(.missing)
        let otherMedia = settings.flagNonCR3Media ? r.otherMedia.count : 0
        let gateResult = gate(for: card)
        if repair + missing + otherMedia == 0 && (gateResult?.isSafe ?? false) {
            let intact = r.count(.intact)
            let ignored = r.count(.ignored)
            var body = "\(intact.formatted()) \(intact == 1 ? "frame" : "frames") in session."
            if ignored > 0 {
                body += " \(ignored.formatted()) from other shoots ignored."
            }
            Notifier.post("\(card.ref.name) Verified", body)
        } else {
            var parts: [String] = []
            if repair > 0 { parts.append("\(repair.formatted()) incomplete \(repair == 1 ? "file" : "files") to repair") }
            if missing > 0 { parts.append("\(missing.formatted()) missing \(missing == 1 ? "frame" : "frames")") }
            if otherMedia > 0 { parts.append("\(otherMedia.formatted()) non-CR3 media \(otherMedia == 1 ? "file" : "files")") }
            if parts.isEmpty, let blocker = gateResult?.blockers.first {
                parts.append(blocker)
            }
            Notifier.post("\(card.ref.name) Needs Attention", parts.joined(separator: ", ") + ".")
        }
    }

    /// Runs `work` for each item off the main thread with progress, then rescans.
    private func run(_ card: CardModel, label: String, items: [CardItem],
                     _ work: @escaping @Sendable (Operator, CardItem, String) throws -> OperationRecord?) async -> [OperationRecord] {
        guard let op, !items.isEmpty else {
            card.phase = .ready
            return []
        }
        card.phase = .working(label: label, done: 0, total: items.count)
        let cardID = card.ref.id
        let (records, errors) = await Task.detached(priority: .userInitiated) { () -> ([OperationRecord], [String]) in
            var ok: [OperationRecord] = [], errs: [String] = []
            for (i, item) in items.enumerated() {
                do {
                    if let r = try work(op, item, cardID) { ok.append(r) }
                } catch {
                    errs.append("\(item.file.cameraName): \(error.localizedDescription)")
                    Diagnostics.capture(error, context: label)
                }
                await MainActor.run { card.phase = .working(label: label, done: i + 1, total: items.count) }
            }
            return (ok, errs)
        }.value
        card.errors = errors
        await rescanProject()
        card.phase = .ready
        return records
    }

    func repairAll(_ card: CardModel) {
        guard !card.isBusy, let items = card.report?.items(.repair), !items.isEmpty else { return }
        card.phase = .working(label: "Repairing files", done: 0, total: items.count)
        card.lastRecoveredURLs = []
        Task {
            let done = await run(card, label: "Repairing files", items: items) { op, item, id in try op.repair(item, cardID: id) }
            let repaired = done.compactMap(\.destination)
            card.lastResult = repaired.count == items.count
                ? "Repaired \(repaired.count.formatted()) \(repaired.count == 1 ? "file" : "files")."
                : "Repaired \(repaired.count.formatted()) of \(items.count.formatted()) files."
            regeneratePreviews(for: repaired)
        }
    }

    func recover(_ items: [CardItem], from card: CardModel) {
        guard !card.isBusy, !items.isEmpty else { return }
        card.phase = .working(label: "Recovering frames", done: 0, total: items.count)
        let preferNeighbor = settings.recoverToNeighborFolder
        Task {
            let done = await run(card, label: "Recovering frames", items: items) { op, item, id in
                let targetDir = item.plan?.targetDirectory(preferNeighborFolder: preferNeighbor)
                return try op.recover(item, cardID: id, into: targetDir)
            }
            let destinations = done.compactMap(\.destination)
            card.lastRecoveredURLs = destinations
            let folderLabel = preferNeighbor ? "Capture folders" : "Capture/Recovered"
            card.lastResult = done.count == items.count
                ? "Recovered \(done.count.formatted()) \(done.count == 1 ? "frame" : "frames") to \(folderLabel)."
                : "Recovered \(done.count.formatted()) of \(items.count.formatted()) frames to \(folderLabel)."
        }
    }

    /// The card for this request was wiped before Parity saw it: stop asking for its unchecked frames.
    /// Incomplete frames stay flagged, since there is no longer a card to repair them from.
    func skipVerification(_ request: CardRequest) {
        guard let store, !request.uncheckedKeys.isEmpty else { return }
        let now = Date()
        let detail = "\(request.label) \(Fmt.day.string(from: request.start)), \(Fmt.range(request.start, request.end))"
        store.setResolutions(request.uncheckedKeys.map { Resolution(frameKey: $0, action: .waived, detail: detail, at: now) })
        AuditLog(directory: Self.supportDirectory).append(.init(
            at: now, action: "skipVerification",
            note: "\(request.uncheckedKeys.count) unchecked frames from \(detail): card wiped without verification"))
        refreshDerived()
    }

    /// Turns card verification off (or back on) for the current session, including frames still to be shot.
    /// Incomplete files are still flagged, and any card inserted is still checked.
    func setCardChecksSkipped(_ skipped: Bool) {
        guard let store else { return }
        store.setCardChecksSkipped(skipped, sessionIDs: sessions.map(\.id))
        let audit = AuditLog(directory: Self.supportDirectory)
        for s in sessions {
            audit.append(.init(action: skipped ? "skipCardChecks" : "restoreCardChecks", source: s.url.path))
        }
        refreshDerived()
    }

    var waivedFrameCount: Int { days.reduce(0) { $0 + $1.waived } }
    var hasWaivedFrames: Bool {
        waivedFrameCount > 0 || resolutions.values.contains { $0.contains(.waived) }
    }

    func restoreSkippedVerification() {
        guard let store else { return }
        store.removeResolutions(action: .waived)
        AuditLog(directory: Self.supportDirectory).append(.init(action: "restoreSkippedVerification"))
        refreshDerived()
    }

    func skip(_ items: [CardItem], on card: CardModel) {
        for i in items { mark(i, .skipped, cardID: card.ref.id) }
    }

    func acknowledge(_ items: [CardItem], on card: CardModel) {
        for i in items { mark(i, .acknowledged, cardID: card.ref.id) }
    }

    func acknowledgeMedia(_ media: [CardMediaFile], on card: CardModel) {
        for m in media {
            let k = m.resolutionKey(cardID: card.ref.id)
            store?.setResolution(Resolution(frameKey: k, action: .acknowledged, detail: m.relativePath, at: Date()))
            resolutions[k, default: []].insert(.acknowledged)
        }
    }

    private func mark(_ item: CardItem, _ action: ResolutionAction, cardID: String) {
        let k = item.resolutionKey(for: action, cardID: cardID)
        store?.setResolution(Resolution(frameKey: k, action: action, detail: nil, at: Date()))
        resolutions[k, default: []].insert(action)
    }

    func verifyAll(_ card: CardModel) {
        guard !card.isBusy, let r = card.report else { return }
        let items = r.items.filter { $0.isHashVerifiable && !isResolved($0, .verified, cardID: card.id) }
        guard !items.isEmpty else { return }
        card.phase = .working(label: "Verifying checksums", done: 0, total: items.count)
        card.lastRecoveredURLs = []
        Task {
            let done = await run(card, label: "Verifying checksums", items: items) { op, item, id in
                try op.verify(item, cardID: id) ? OperationRecord(action: .verified, source: item.file.url) : nil
            }
            let bad = items.count - done.count
            card.lastResult = bad == 0
                ? "Verified \(done.count.formatted()) \(done.count == 1 ? "frame" : "frames")."
                : "\(bad.formatted()) \(bad == 1 ? "frame" : "frames") did not match."
        }
    }

    /// Frames whose intact copy is in a session (incl. its Trash).
    func deletableItems(_ card: CardModel) -> [CardItem] {
        // Damaged card copies are left alone: they can't be hash-checked, and formatting removes them.
        card.report?.items.filter(\.isHashVerifiable) ?? []
    }

    /// Missing frames the user reviewed and chose not to import.
    func skippedItems(_ card: CardModel) -> [CardItem] {
        card.report?.items(.missing).filter { isResolved($0, .skipped, cardID: card.id) } ?? []
    }

    /// Files outside this project's shoot days (older jobs on a reused card).
    func otherShootItems(_ card: CardModel) -> [CardItem] {
        card.report?.items(.ignored) ?? []
    }

    /// Clears verified frames and skipped frames, so the card can return to the camera empty.
    func deleteVerified(_ card: CardModel, items snapshot: [CardItem]? = nil, allowSameDriveBackup: Bool = false) {
        guard !card.isBusy else { return }
        let liveClearable = deletableItems(card) + skippedItems(card)
        let toDelete: [CardItem]
        if let snapshot {
            let liveByID = Dictionary(uniqueKeysWithValues: liveClearable.map { ($0.id, $0) })
            let matched = snapshot.compactMap { snap -> CardItem? in
                guard let live = liveByID[snap.id], live.verdict == snap.verdict else { return nil }
                if snap.verdict == .missing, !isResolved(live, .skipped, cardID: card.id) { return nil }
                return live
            }
            guard matched.count == snapshot.count else {
                card.lastResult = "Card status changed while confirming — review and try again."
                return
            }
            toDelete = matched
        } else {
            toDelete = liveClearable
        }
        let total = toDelete.count
        guard total > 0, let op else { return }
        card.phase = .working(label: "Clearing card", done: 0, total: total)
        card.lastRecoveredURLs = []
        let destinations = settings.backupDestinations
        let cardID = card.ref.id
        Task {
            let (done, errors, sameDriveItems) = await Task.detached(priority: .userInitiated) {
                () -> ([OperationRecord], [String], [CardItem]) in
                var ok: [OperationRecord] = []
                var errs: [String] = []
                var sameDrive: [CardItem] = []
                for (i, item) in toDelete.enumerated() {
                    do {
                        let rec = item.verdict == .missing
                            ? try op.deleteUnmatchedFromCard(item, cardID: cardID)
                            : try op.deleteFromCard(
                                item,
                                cardID: cardID,
                                backupDestinations: destinations,
                                allowSameDriveBackup: allowSameDriveBackup
                            )
                        ok.append(rec)
                    } catch let err as ParityError {
                        if case .sameDriveBackupOnly = err, !allowSameDriveBackup {
                            sameDrive.append(item)
                        }
                        errs.append("\(item.file.cameraName): \(err.localizedDescription)")
                        Diagnostics.capture(err, context: "Clearing card")
                    } catch {
                        errs.append("\(item.file.cameraName): \(error.localizedDescription)")
                        Diagnostics.capture(error, context: "Clearing card")
                    }
                    await MainActor.run { card.phase = .working(label: "Clearing card", done: i + 1, total: total) }
                }
                return (ok, errs, sameDrive)
            }.value

            card.errors = errors
            await rescanProject()
            card.phase = .ready

            if !sameDriveItems.isEmpty && !allowSameDriveBackup {
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = "Backup Is on the Same Drive as the Session"
                alert.informativeText = "The only verified backup for \(Fmt.plural(sameDriveItems.count, "frame")) on \(card.ref.name) is on the same physical drive as the session. Clearing the card leaves both copies on one disk.\n\nConnect a backup on a separate drive, or continue anyway if you know what you’re doing."
                alert.addButton(withTitle: "Keep on Card")
                let overrideButton = alert.addButton(withTitle: "I know what I’m doing")
                overrideButton.hasDestructiveAction = true
                if alert.runModal() == .alertSecondButtonReturn {
                    deleteVerified(card, items: sameDriveItems, allowSameDriveBackup: true)
                    return
                }
            }

            let kept = total - done.count
            if kept == 0 {
                card.lastResult = "Cleared \(Fmt.plural(done.count, "frame")) from \(card.ref.name)."
            } else if done.count == 0 {
                card.lastResult = "Kept \(Fmt.plural(kept, "frame")) on \(card.ref.name) — check errors for details."
            } else {
                card.lastResult = "Cleared \(Fmt.plural(done.count, "frame")) from \(card.ref.name); kept \(Fmt.plural(kept, "frame")) that could not be verified."
            }
            if cards.contains(where: { $0.id == card.id }) {
                scan(card, preserveErrors: true)
            }
        }
    }

    func deleteOtherShoots(_ card: CardModel, items snapshot: [CardItem]? = nil) {
        guard !card.isBusy else { return }
        let liveOthers = otherShootItems(card)
        let items: [CardItem]
        if let snapshot {
            let liveByID = Dictionary(uniqueKeysWithValues: liveOthers.map { ($0.id, $0) })
            let matched = snapshot.compactMap { snap -> CardItem? in
                guard let live = liveByID[snap.id], live.verdict == .ignored else { return nil }
                return live
            }
            guard matched.count == snapshot.count else {
                card.lastResult = "Card status changed while confirming — review and try again."
                return
            }
            items = matched
        } else {
            items = liveOthers
        }
        guard !items.isEmpty else { return }
        card.phase = .working(label: "Removing other shoots", done: 0, total: items.count)
        card.lastRecoveredURLs = []
        Task {
            let done = await run(card, label: "Removing other shoots", items: items) { op, item, id in
                try op.deleteUnmatchedFromCard(item, cardID: id)
            }
            card.lastResult = "Removed \(done.count.formatted()) \(done.count == 1 ? "file" : "files") from other shoots."
            if cards.contains(where: { $0.id == card.id }) {
                scan(card, preserveErrors: true)
            }
        }
    }

    func eject(_ card: CardModel) {
        guard !card.isBusy else { return }
        card.ejectError = nil
        card.phase = .ejecting
        let url = card.ref.volumeURL
        Task {
            if let error = await VolumeEjector.eject(url) {
                card.ejectError = error
                card.phase = .ready
            } else {
                cards.removeAll { $0.id == card.id }
                refreshDerived()
            }
        }
    }

    // MARK: Capture One previews

    private func regeneratePreviews(for urls: [URL]) {
        guard settings.regeneratePreviews, !urls.isEmpty else { return }
        if captureOne.isRunning {
            store?.addPendingPurges(urls.map(\.path))
            pendingPurges = store?.pendingPurges() ?? []
        } else {
            Self.logPreviewPurge(PreviewCache.purge(for: urls), files: urls.count)
        }
    }

    private static func logPreviewPurge(_ cleared: Int, files: Int) {
        guard cleared > 0 else { return }
        AuditLog(directory: supportDirectory).append(.init(
            action: "preview-cache-clear",
            note: "\(cleared) cached \(cleared == 1 ? "preview" : "previews") moved to the Trash for \(files) repaired \(files == 1 ? "file" : "files"), so Capture One redraws them"))
    }

    func flushPendingPurges() {
        guard let store, !captureOne.isRunning else { return }
        let paths = store.pendingPurges()
        guard !paths.isEmpty else { pendingPurges = []; return }
        Task {
            let (purged, clearedPaths, remainingPaths) = await Task.detached(priority: .utility) { () -> (Int, [String], [String]) in
                let fm = FileManager.default
                var ready: [String] = []
                var deferred: [String] = []
                for path in paths {
                    let parent = URL(fileURLWithPath: path).deletingLastPathComponent()
                    if fm.fileExists(atPath: parent.path) {
                        ready.append(path)
                    } else {
                        deferred.append(path)
                    }
                }
                let count = ready.isEmpty ? 0 : PreviewCache.purge(for: ready.map { URL(fileURLWithPath: $0) })
                return (count, ready, deferred)
            }.value
            if !clearedPaths.isEmpty {
                Self.logPreviewPurge(purged, files: clearedPaths.count)
                store.clearPendingPurges(clearedPaths)
            }
            pendingPurges = remainingPaths
        }
    }

    func copyPendingFilenames() {
        let names = pendingPurges.map { ($0 as NSString).lastPathComponent }.joined(separator: " ")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(names, forType: .string)
    }

    // MARK: Projects

    func addProjectRoot() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Add"
        panel.message = "Select a Capture One session or a folder containing sessions."
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK else { return }
        for url in panel.urls where !settings.projectRoots.contains(url) { settings.projectRoots.append(url) }
        Task { await rescanProject() }
    }

    func removeProjectRoot(_ url: URL) {
        settings.projectRoots.removeAll { $0 == url }
        Task { await rescanProject() }
    }

    // MARK: Parity Squawk Companion

    func setSquawkEnabled(_ enabled: Bool) {
        settings.squawkEnabled = enabled
        if enabled {
            companion.start()
        } else {
            companion.cancelPairing()
            companion.stop()
        }
    }

    private func startCompanion() {
        companion.onRequestSnapshot = { [weak self] in
            guard let self else {
                return CompanionSnapshot(macID: UUID(), macName: "Mac", appVersion: "0.0", generatedAt: Date(), session: nil)
            }
            return CompanionSnapshotBuilder.build(from: self)
        }
        companion.onCommand = { [weak self] request, role in
            guard let self else {
                return CompanionCommandResult(requestID: request.id, status: .unavailable, message: "Mac isn’t ready.")
            }
            return await self.handleCompanionCommand(request, role: role)
        }
        if settings.squawkEnabled {
            companion.start()
        }
        observeCompanionState()
        #if DEBUG
        // PARITY_SQUAWK_INVITE_FILE=/path shows a Controller pairing code at launch and writes its link
        // there, so pairing can be tested without clicking through Settings.
        if let path = ProcessInfo.processInfo.environment["PARITY_SQUAWK_INVITE_FILE"], settings.squawkEnabled {
            let invitation = companion.beginPairing(role: .controller)
            try? invitation.url.absoluteString.write(toFile: path, atomically: true, encoding: .utf8)
        }
        #endif
    }

    private func observeCompanionState() {
        withObservationTracking {
            _ = project
            _ = days
            _ = gaps
            _ = cards
            for card in cards {
                _ = card.phase
                _ = card.report?.items.count
            }
            _ = backupStatuses
            _ = backupSyncProgressByDestination
            _ = backupVerifyProgress
            _ = backupVerifyResult
            _ = backupSyncPaused
            _ = wrongSessionAlert
            _ = primarySpaceWarning?.volumeName
            _ = primarySpaceWarning?.status
            _ = backupSyncNotice
            _ = pendingBackupPlans
            _ = isSyncingBackups
            _ = isVerifyingBackups
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.companion.scheduleSnapshotBroadcast()
                self.observeCompanionState()
            }
        }
    }

    /// Executes an authenticated command from a paired Parity Squawk device.
    /// Safety Holds can NEVER be approved remotely — held destinations always return `.heldOnMac`
    /// and are skipped by `syncBackupsNow(approvals: [:])`.
    func handleCompanionCommand(
        _ request: CompanionCommandRequest,
        role: CompanionRole
    ) async -> CompanionCommandResult {
        if let refused = CompanionCommandResult.check(request, role: role) {
            return refused
        }
        switch request.command {
        case .syncNow, .resumeBackups:
            if isSyncingBackups {
                return CompanionCommandResult(requestID: request.id, status: .unavailable, message: "Backup is already running.")
            }
            if isVerifyingBackups {
                return CompanionCommandResult(requestID: request.id, status: .unavailable, message: "Checksum check is already running.")
            }
            guard !activeSyncDestinations.isEmpty else {
                return CompanionCommandResult(requestID: request.id, status: .unavailable, message: "No Sync destinations configured for this session.")
            }
            await previewBackupSync()
            let plans = activeSyncDestinations.compactMap { pendingBackupPlans[$0.id] }
            let held = plans.filter(\.requiresConfirmation)
            let preflightFailed = plans.filter { $0.preflightIssue != nil }
            let runnable = plans.filter { $0.preflightIssue == nil && !$0.requiresConfirmation && $0.hasWork }

            if runnable.isEmpty {
                if !held.isEmpty {
                    return CompanionCommandResult.heldOnMac(request, volumes: held.map(\.destination.volumeName))
                }
                if let issue = preflightFailed.first?.preflightIssue {
                    return CompanionCommandResult(requestID: request.id, status: .unavailable, message: issue.message)
                }
                return CompanionCommandResult(requestID: request.id, status: .accepted, message: "Backups are already up to date.")
            }

            syncBackupsNow(approvals: [:])
            let runningNames = runnable.map(\.destination.volumeName).joined(separator: ", ")
            var message = "Backing up to \(runningNames)."
            if !held.isEmpty {
                let heldNames = held.map(\.destination.volumeName).joined(separator: ", ")
                message += " \(heldNames): held on Mac — review on workstation."
            }
            return CompanionCommandResult(requestID: request.id, status: .accepted, message: message)

        case .pauseBackups:
            if isSyncingBackups {
                pauseBackupSync()
                return CompanionCommandResult(requestID: request.id, status: .accepted, message: "Backup paused.")
            }
            if isVerifyingBackups && isAutoVerifying {
                autoVerifyStop?.stop()
                return CompanionCommandResult(requestID: request.id, status: .accepted, message: "Checksum check paused.")
            }
            return CompanionCommandResult(requestID: request.id, status: .unavailable, message: "Nothing is backing up.")

        case .verifyChecksums:
            if isSyncingBackups {
                return CompanionCommandResult(requestID: request.id, status: .unavailable, message: "Wait for the current backup to finish.")
            }
            if isVerifyingBackups {
                return CompanionCommandResult(requestID: request.id, status: .unavailable, message: "Checksum check is already running.")
            }
            let connected = backupStatuses.filter(\.isConnected)
            guard !connected.isEmpty else {
                return CompanionCommandResult(requestID: request.id, status: .unavailable, message: "No backup drives connected.")
            }
            verifyBackupsWithHash()
            let names = connected.map(\.destination.volumeName).joined(separator: ", ")
            return CompanionCommandResult(requestID: request.id, status: .accepted, message: "Comparing checksums on \(names).")

        case .refresh:
            await refreshBackups(verifyHash: false)
            return CompanionCommandResult(requestID: request.id, status: .accepted, message: "Up to date.")
        }
    }

}

/// Thread-safe "please stop" signal for long background work.
final class StopFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false
    var isStopped: Bool { lock.withLock { stopped } }
    func stop() { lock.withLock { stopped = true } }
}
