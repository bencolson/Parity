import AppKit
import Observation
import ParityCore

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
    @ObservationIgnored let updater = Updater()
    @ObservationIgnored let store: IndexStore?
    @ObservationIgnored let op: Operator?
    @ObservationIgnored private var volumes: VolumeMonitor?
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var knownStubs = Set<String>()
    @ObservationIgnored private var didInitialScan = false
    @ObservationIgnored private var activeRescanTask: Task<Void, Never>?
    @ObservationIgnored private var rescanPending = false
    /// When external backups were last checked, and for which sessions (see `backupsAreStale`).
    @ObservationIgnored private var lastBackupRefresh: Date?
    @ObservationIgnored private var lastBackupSessionIDs: Set<String> = []
    /// Backup drives are re-checked on mount/unmount, on settings changes, at wrap and when the watched
    /// sessions change; otherwise at most this often, so spinning drives and NAS shares can idle.
    static let backupRefreshInterval: TimeInterval = 10 * 60

    var storeError: String?
    var project: ProjectSnapshot?
    var days: [DayTimeline] = []
    var requests: [CardRequest] = []
    var gaps: [FrameGap] = []
    var resolutions: [String: Set<ResolutionAction>] = [:]
    var cards: [CardModel] = []
    var isScanningProject = false
    var projectProgress: ProjectScanner.Progress?
    var c1Session: SessionRef?
    var pendingPurges: [String] = []
    var reviewCardID: String?

    var backupSuggestions: [BackupSuggestion] = []
    var backupStatuses: [BackupStatus] = []
    var isVerifyingBackups = false
    var backupVerifyProgress: (done: Int, total: Int)?
    var wrapNotesCopied = false

    @ObservationIgnored var onOpenSettings: (() -> Void)?
    @ObservationIgnored var onOpenMissingReview: (() -> Void)?

    func showSettings() {
        onOpenSettings?()
    }

    func showMissingReview(for card: CardModel) {
        reviewCardID = card.id
        onOpenMissingReview?()
    }

    init() {
        do {
            let s = try IndexStore()
            store = s
            op = Operator(store: s, audit: AuditLog())
        } catch {
            store = nil
            op = nil
            storeError = error.localizedDescription
        }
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
        captureOne.onTerminate = { [weak self] in self?.flushPendingPurges() }
        volumes = VolumeMonitor(
            onMount: { [weak self] url in self?.volumeMounted(url) },
            onUnmount: { [weak self] url in self?.volumeUnmounted(url) })
        for ref in CardDiscovery.mountedCards() { addCard(ref) }

        pendingPurges = store?.pendingPurges() ?? []
        if !captureOne.isRunning { flushPendingPurges() }

        timer = Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.backgroundTick() }
        }
        Task { await rescanProject() }
    }

    private func backgroundTick() {
        guard !isScanningProject, !cards.contains(where: \.isBusy), !isVerifyingBackups else { return }
        Task { await rescanProject() }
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

    /// Bodies whose clocks Parity is compensating for.
    var clockNotes: [BodyClock] {
        (project?.clock.bodies.values.filter(\.isSignificant) ?? []).sorted { $0.label < $1.label }
    }

    enum StatusIcon: Equatable {
        case idle
        case active
        case busy
        case warning
        case alert
    }

    var statusIcon: StatusIcon {
        if !settledStubs.isEmpty { return .alert }
        if cards.contains(where: \.isBusy) || isVerifyingBackups { return .busy }
        if settings.detectDroppedFrames && !gaps.isEmpty { return .warning }
        if sessions.isEmpty { return .idle }
        return .active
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
        let key = cardID.map { item.resolutionKey(cardID: $0) } ?? item.file.key?.description
        guard let key else { return false }
        return resolutions[key]?.contains(action) == true
    }

    func isMediaAcknowledged(_ media: CardMediaFile, on card: CardModel) -> Bool {
        resolutions[media.resolutionKey(cardID: card.ref.id)]?.contains(.acknowledged) == true
    }

    // MARK: Project scanning

    private func currentRoots() async -> [URL] {
        var roots = settings.projectRoots
        if settings.followCaptureOne, captureOne.isRunning, let s = await captureOne.currentSession() {
            c1Session = s
            roots.append(s.url)
        } else if !captureOne.isRunning {
            // Keep following the last open session after Capture One quits.
            if let s = c1Session, settings.followCaptureOne { roots.append(s.url) }
        }
        return roots
    }

    func rescanProject() async {
        if let active = activeRescanTask {
            rescanPending = true
            await active.value
            return
        }
        let task = Task { @MainActor in
            isScanningProject = true
            defer {
                isScanningProject = false
                activeRescanTask = nil
            }
            repeat {
                rescanPending = false
                let roots = await currentRoots()
                let store = self.store
                let snapshot = await Task.detached(priority: .utility) { () -> ProjectSnapshot in
                    let sessions = SessionLocator.sessions(under: roots)
                    return ProjectScanner.scan(sessions: sessions, store: store) { p in
                        Task { @MainActor in self.projectProgress = p }
                    }
                }.value
                projectProgress = nil
                project = snapshot
                refreshDerived()
                announceNewStubs(snapshot)
                didInitialScan = true
                if backupsAreStale(for: snapshot) { await refreshBackups(verifyHash: false) }
            } while rescanPending
        }
        activeRescanTask = task
        await task.value
    }

    func refreshDerived() {
        guard let project else { return }
        resolutions = store?.resolutions() ?? [:]
        for card in cards where !card.files.isEmpty || !card.otherMedia.isEmpty {
            card.report = Reconciler.reconcile(card: card.ref, files: card.files, project: project, otherMedia: card.otherMedia)
        }
        let seen = store?.seenFrameKeys() ?? []
        let mounted = Set(cards.flatMap { $0.files.compactMap { $0.key?.description } })
        let grace = settings.proxyGracePeriod
        let built = TimelineBuilder.build(project, seen: seen, available: mounted, proxyGracePeriod: grace)
        days = built.days
        requests = built.requests
        gaps = settings.detectDroppedFrames ? GapDetector.detect(project, gracePeriod: grace) : []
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

    func refreshBackups(verifyHash: Bool) async {
        guard let project, !project.sessions.isEmpty else {
            backupSuggestions = []
            backupStatuses = []
            return
        }
        if verifyHash {
            guard !isVerifyingBackups else { return }
            isVerifyingBackups = true
            backupVerifyProgress = (0, 0)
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
        let configuredIDs = Set(configured.map(\.id))
        let dismissed = settings.dismissedBackupSuggestions
        let store = self.store
        let existingHashStatuses = Dictionary(backupStatuses.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })

        let (suggestions, statuses) = await Task.detached(priority: .utility) { () -> ([BackupSuggestion], [BackupStatus]) in
            let discovered = BackupDiscovery.discover(for: sessions).filter { s in
                let dest = BackupDestination(primarySessionID: s.primarySession.id, backupURL: s.backupSession.url, volumeName: s.volumeName)
                return !configuredIDs.contains(dest.id) && !dismissed.contains(s.id)
            }
            var out: [BackupStatus] = []
            for dest in configured {
                var status = BackupVerifier.check(primary: project, destination: dest, store: store, verifyHash: verifyHash) { done, total in
                    if verifyHash {
                        Task { @MainActor in self.backupVerifyProgress = (done, total) }
                    }
                }
                // Preserve previous xxHash64 result during cursory scans if CR3 counts didn't change.
                if !verifyHash,
                   let prev = existingHashStatuses[dest.id],
                   prev.isHashVerified,
                   status.isComplete,
                   prev.primaryCR3Count == status.primaryCR3Count,
                   prev.matchedCount == status.matchedCount {
                    status.hashCheckedCount = prev.hashCheckedCount
                    status.hashMismatchCount = prev.hashMismatchCount
                }
                out.append(status)
            }
            return (discovered, out)
        }.value

        backupSuggestions = suggestions
        backupStatuses = statuses
    }

    func acceptBackupSuggestion(_ suggestion: BackupSuggestion) {
        let dest = BackupDestination(
            primarySessionID: suggestion.primarySession.id,
            backupURL: suggestion.backupSession.url,
            volumeName: suggestion.volumeName
        )
        if !settings.backupDestinations.contains(where: { $0.id == dest.id }) {
            settings.backupDestinations.append(dest)
        }
        backupSuggestions.removeAll { $0.id == suggestion.id }
        Task { await refreshBackups(verifyHash: settings.hashVerifyBackups) }
    }

    func dismissBackupSuggestion(_ suggestion: BackupSuggestion) {
        settings.dismissedBackupSuggestions.insert(suggestion.id)
        backupSuggestions.removeAll { $0.id == suggestion.id }
    }

    func addBackupDestination(for session: SessionRef) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Add Backup"
        panel.message = "Select the backup copy of \(session.name) on an external drive."
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let target = SessionLocator.session(containing: url)?.url ?? url
        guard target.standardizedFileURL != session.url.standardizedFileURL else { return }
        let volName = (try? target.resourceValues(forKeys: [.volumeNameKey]).volumeName) ?? target.lastPathComponent
        let dest = BackupDestination(primarySessionID: session.id, backupURL: target, volumeName: volName)
        if !settings.backupDestinations.contains(where: { $0.id == dest.id }) {
            settings.backupDestinations.append(dest)
        }
        Task { await refreshBackups(verifyHash: settings.hashVerifyBackups) }
    }

    func removeBackupDestination(_ dest: BackupDestination) {
        settings.backupDestinations.removeAll { $0.id == dest.id }
        backupStatuses.removeAll { $0.id == dest.id }
        Task { await refreshBackups(verifyHash: false) }
    }

    func verifyBackupsWithHash() {
        Task { await refreshBackups(verifyHash: true) }
    }

    // MARK: Wrap Notes & Finder Helpers

    func copyWrapNotes() {
        Task {
            guard let project else { return }
            if !activeBackupDestinations.isEmpty {
                await refreshBackups(verifyHash: settings.hashVerifyBackups)
            }
            let text = WrapNotes.format(
                project: project,
                days: days,
                gaps: settings.detectDroppedFrames ? gaps : [],
                resolutions: resolutions,
                backups: backupStatuses,
                proxyGracePeriod: settings.proxyGracePeriod
            )
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            wrapNotesCopied = true
            try? await Task.sleep(for: .seconds(2))
            wrapNotesCopied = false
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
            Task { await refreshBackups(verifyHash: false) }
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
            let (files, otherMedia) = await Task.detached(priority: .userInitiated) { () -> ([CardFile], [CardMediaFile]) in
                let raws = CardScanner.scan(ref, progress: { done, total in
                    Task { @MainActor in card.phase = .scanning(done: done, total: total) }
                })
                let media = CardScanner.scanMedia(ref)
                return (raws, media)
            }.value
            card.files = files
            card.otherMedia = otherMedia
            guard let project else { card.phase = .failed("No project loaded"); return }
            let report = Reconciler.reconcile(card: ref, files: files, project: project, otherMedia: otherMedia)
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
        if repair + missing + otherMedia == 0 {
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
            Notifier.post("\(card.ref.name) Needs Attention", parts.joined(separator: ", ") + ".")
        }
    }

    /// Runs `work` for each item off the main thread with progress, then rescans.
    private func run(_ card: CardModel, label: String, items: [CardItem],
                     _ work: @escaping @Sendable (Operator, CardItem, String) throws -> OperationRecord?) async -> [OperationRecord] {
        guard let op, !items.isEmpty else { return [] }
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
        guard !card.isBusy, let items = card.report?.items(.repair) else { return }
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
        let k = item.resolutionKey(cardID: cardID)
        store?.setResolution(Resolution(frameKey: k, action: action, detail: nil, at: Date()))
        resolutions[k, default: []].insert(action)
    }

    func verifyAll(_ card: CardModel) {
        guard !card.isBusy, let r = card.report else { return }
        card.lastRecoveredURLs = []
        let items = r.items.filter { $0.isHashVerifiable && !isResolved($0, .verified, cardID: card.id) }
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
    func deleteVerified(_ card: CardModel) {
        guard !card.isBusy else { return }
        let verified = deletableItems(card)
        let skipped = skippedItems(card)
        let total = verified.count + skipped.count
        guard total > 0 else { return }
        card.lastRecoveredURLs = []
        let hash = settings.hashBeforeDelete
        Task {
            let done = await run(card, label: "Clearing card", items: verified + skipped) { op, item, id in
                item.verdict == .missing
                    ? try op.deleteUnmatchedFromCard(item, cardID: id)
                    : try op.deleteFromCard(item, cardID: id, hashVerify: hash)
            }
            card.lastResult = done.count == total
                ? "Cleared \(done.count.formatted()) \(done.count == 1 ? "frame" : "frames") from \(card.ref.name)."
                : "Cleared \(done.count.formatted()) of \(total.formatted()) frames from \(card.ref.name)."
            scan(card, preserveErrors: true)
        }
    }

    func deleteOtherShoots(_ card: CardModel) {
        guard !card.isBusy else { return }
        let items = otherShootItems(card)
        guard !items.isEmpty else { return }
        card.lastRecoveredURLs = []
        Task {
            let done = await run(card, label: "Removing other shoots", items: items) { op, item, id in
                try op.deleteUnmatchedFromCard(item, cardID: id)
            }
            card.lastResult = "Removed \(done.count.formatted()) \(done.count == 1 ? "file" : "files") from other shoots."
            scan(card, preserveErrors: true)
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
            PreviewCache.purge(for: urls)
        }
    }

    func flushPendingPurges() {
        guard let store, !captureOne.isRunning else { return }
        let paths = store.pendingPurges()
        guard !paths.isEmpty else { pendingPurges = []; return }
        PreviewCache.purge(for: paths.map { URL(fileURLWithPath: $0) })
        store.clearPendingPurges(paths)
        pendingPurges = []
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

    func revealAuditLog() {
        NSWorkspace.shared.activateFileViewerSelecting([AuditLog().url])
    }
}
