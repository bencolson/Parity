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
    var report: CardReport?
    var phase: Phase = .scanning(done: 0, total: 0)
    var errors: [String] = []
    var ejectError: String?
    var lastResult: String?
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

    var storeError: String?
    var project: ProjectSnapshot?
    var days: [DayTimeline] = []
    var requests: [CardRequest] = []
    var resolutions: [String: Set<ResolutionAction>] = [:]
    var cards: [CardModel] = []
    var isScanningProject = false
    var projectProgress: ProjectScanner.Progress?
    var c1Session: SessionRef?
    var pendingPurges: [String] = []
    var reviewCardID: String?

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
        guard !isScanningProject, !cards.contains(where: \.isBusy) else { return }
        Task { await rescanProject() }
    }

    // MARK: Derived state

    /// Grace period before an unreplaced proxy stub is flagged as an incomplete transfer.
    static let proxyGracePeriod: TimeInterval = 90

    var sessions: [SessionRef] { project?.sessions ?? [] }
    var stubs: [SessionFile] { project?.stubs ?? [] }
    /// Proxy stubs that have remained unreplaced past the grace period.
    var settledStubs: [SessionFile] {
        guard let project else { return [] }
        return project.stubs.filter { project.scannedAt.timeIntervalSince($0.modified) > Self.proxyGracePeriod }
    }
    /// Proxy stubs modified within the grace period (transfers still in flight).
    var transferringStubs: [SessionFile] {
        guard let project else { return [] }
        return project.stubs.filter { project.scannedAt.timeIntervalSince($0.modified) <= Self.proxyGracePeriod }
    }

    /// Bodies whose clocks Parity is compensating for.
    var clockNotes: [BodyClock] {
        (project?.clock.bodies.values.filter(\.isSignificant) ?? []).sorted { $0.label < $1.label }
    }

    var statusSymbol: String {
        if cards.contains(where: \.isBusy) { return "sdcard.fill" }
        if !settledStubs.isEmpty { return "exclamationmark.triangle.fill" }
        if sessions.isEmpty { return "equal.circle" }
        return "equal.circle.fill"
    }

    func gate(for card: CardModel) -> FormatGate? {
        guard let r = card.report, case .ready = card.phase else { return nil }
        return Reconciler.gate(r, resolutions: resolutions, requireHashVerification: settings.hashVerifyAll)
    }

    func isResolved(_ item: CardItem, _ action: ResolutionAction, cardID: String? = nil) -> Bool {
        let key = cardID.map { item.resolutionKey(cardID: $0) } ?? item.file.key?.description
        guard let key else { return false }
        return resolutions[key]?.contains(action) == true
    }

    // MARK: Project scanning

    private func currentRoots() async -> [URL] {
        var roots = settings.projectRoots
        if settings.followCaptureOne, captureOne.isRunning, let doc = await captureOne.currentDocumentURL(),
           let s = SessionLocator.session(containing: doc) {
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
            } while rescanPending
        }
        activeRescanTask = task
        await task.value
    }

    private func refreshDerived() {
        guard let project else { return }
        resolutions = store?.resolutions() ?? [:]
        for card in cards where !card.files.isEmpty {
            card.report = Reconciler.reconcile(card: card.ref, files: card.files, project: project)
        }
        let seen = store?.seenFrameKeys() ?? []
        let mounted = Set(cards.flatMap { $0.files.compactMap { $0.key?.description } })
        let built = TimelineBuilder.build(project, seen: seen, available: mounted, proxyGracePeriod: Self.proxyGracePeriod)
        days = built.days
        requests = built.requests
    }

    private func announceNewStubs(_ snapshot: ProjectSnapshot) {
        // Ignore stubs still arriving (a transfer in flight is briefly a proxy).
        let settled = snapshot.stubs.filter { snapshot.scannedAt.timeIntervalSince($0.modified) > Self.proxyGracePeriod }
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

    // MARK: Cards

    private func volumeMounted(_ url: URL) {
        guard let ref = CardDiscovery.card(at: url) else { return }
        addCard(ref)
    }

    private func volumeUnmounted(_ url: URL) {
        cards.removeAll { $0.ref.volumeURL.standardizedFileURL == url.standardizedFileURL }
        refreshDerived()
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
            let files = await Task.detached(priority: .userInitiated) {
                CardScanner.scan(ref, progress: { done, total in
                    Task { @MainActor in card.phase = .scanning(done: done, total: total) }
                })
            }.value
            card.files = files
            guard let project else { card.phase = .failed("No project loaded"); return }
            let report = Reconciler.reconcile(card: ref, files: files, project: project)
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
        if repair + missing == 0 {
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
        Task {
            let done = await run(card, label: "Recovering frames", items: items) { op, item, id in try op.recover(item, cardID: id) }
            card.lastResult = done.count == items.count
                ? "Recovered \(done.count.formatted()) \(done.count == 1 ? "frame" : "frames") to Capture/Recovered."
                : "Recovered \(done.count.formatted()) of \(items.count.formatted()) frames to Capture/Recovered."
        }
    }

    func skip(_ items: [CardItem], on card: CardModel) {
        for i in items { mark(i, .skipped, cardID: card.ref.id) }
    }

    func acknowledge(_ items: [CardItem], on card: CardModel) {
        for i in items { mark(i, .acknowledged, cardID: card.ref.id) }
    }

    private func mark(_ item: CardItem, _ action: ResolutionAction, cardID: String) {
        let k = item.resolutionKey(cardID: cardID)
        store?.setResolution(Resolution(frameKey: k, action: action, detail: nil, at: Date()))
        resolutions[k, default: []].insert(action)
    }

    func verifyAll(_ card: CardModel) {
        guard !card.isBusy, let r = card.report else { return }
        let items = r.items.filter { ($0.verdict == .intact || $0.verdict == .trashed) && !isResolved($0, .verified, cardID: card.id) }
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

    /// Shots whose intact copy is in a session (incl. its Trash).
    func deletableItems(_ card: CardModel) -> [CardItem] {
        card.report?.items.filter { ($0.verdict == .intact || $0.verdict == .trashed) && $0.match?.health == .intact } ?? []
    }

    /// Missing shots the user reviewed and chose not to import.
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
