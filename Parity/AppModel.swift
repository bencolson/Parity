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

    var sessions: [SessionRef] { project?.sessions ?? [] }
    var stubs: [SessionFile] { project?.stubs ?? [] }

    /// Bodies whose clocks Parity is compensating for.
    var clockNotes: [BodyClock] {
        (project?.clock.bodies.values.filter(\.isSignificant) ?? []).sorted { $0.label < $1.label }
    }

    var statusSymbol: String {
        if cards.contains(where: \.isBusy) { return "sdcard.fill" }
        if !stubs.isEmpty { return "exclamationmark.triangle.fill" }
        if sessions.isEmpty { return "equal.circle" }
        return "equal.circle.fill"
    }

    func gate(for card: CardModel) -> FormatGate? {
        guard let r = card.report, case .ready = card.phase else { return nil }
        return Reconciler.gate(r, resolutions: resolutions, requireHashVerification: settings.hashVerifyAll)
    }

    func isResolved(_ item: CardItem, _ action: ResolutionAction) -> Bool {
        guard let k = item.file.key?.description else { return false }
        return resolutions[k]?.contains(action) == true
    }

    // MARK: Project scanning

    private func currentRoots() -> [URL] {
        var roots = settings.projectRoots
        if settings.followCaptureOne, captureOne.isRunning, let doc = captureOne.currentDocumentURL(),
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
        guard !isScanningProject else { return }
        isScanningProject = true
        defer { isScanningProject = false }

        let roots = currentRoots()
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
    }

    private func refreshDerived() {
        guard let project else { return }
        resolutions = store?.resolutions() ?? [:]
        for card in cards where !card.files.isEmpty {
            card.report = Reconciler.reconcile(card: card.ref, files: card.files, project: project)
        }
        let seen = store?.seenFrameKeys() ?? []
        let mounted = Set(cards.flatMap { $0.files.compactMap { $0.key?.description } })
        let built = TimelineBuilder.build(project, seen: seen, available: mounted)
        days = built.days
        requests = built.requests
    }

    private func announceNewStubs(_ snapshot: ProjectSnapshot) {
        // Ignore stubs still arriving (a transfer in flight is briefly a proxy).
        let settled = snapshot.stubs.filter { Date().timeIntervalSince($0.modified) > 90 }
        let fresh = settled.filter { !knownStubs.contains($0.id) }
        knownStubs = Set(settled.map(\.id))
        guard didInitialScan, !fresh.isEmpty, settings.notify else { return }
        let bodies = Set(fresh.compactMap { $0.metadata?.bodyLabel }).sorted().joined(separator: ", ")
        Notifier.post("\(fresh.count) incomplete transfer\(fresh.count == 1 ? "" : "s")",
                      "Capture One received only a proxy. Insert the card from \(bodies) to rebuild.")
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

    func scan(_ card: CardModel) {
        card.phase = .scanning(done: 0, total: 0)
        card.errors = []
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
            Notifier.post("\(card.ref.name) checked", "\(r.count(.intact)) shots safely in session. \(r.count(.ignored)) from other shoots ignored.")
        } else {
            var parts: [String] = []
            if repair > 0 { parts.append("\(repair) proxy file\(repair == 1 ? "" : "s") can be rebuilt") }
            if missing > 0 { parts.append("\(missing) shot\(missing == 1 ? "" : "s") never transferred") }
            Notifier.post("\(card.ref.name): action needed", parts.joined(separator: " · "))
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
        guard let items = card.report?.items(.repair) else { return }
        Task {
            let done = await run(card, label: "Rebuilding proxies", items: items) { op, item, id in try op.repair(item, cardID: id) }
            let repaired = done.compactMap(\.destination)
            card.lastResult = "Rebuilt \(repaired.count) of \(items.count) proxy files (xxHash64 verified)"
            regeneratePreviews(for: repaired)
        }
    }

    func recover(_ items: [CardItem], from card: CardModel) {
        Task {
            let done = await run(card, label: "Recovering", items: items) { op, item, id in try op.recover(item, cardID: id) }
            card.lastResult = "Copied \(done.count) of \(items.count) shots into Capture/Recovered (xxHash64 verified)"
        }
    }

    func skip(_ items: [CardItem]) {
        for i in items { mark(i, .skipped) }
    }

    func acknowledge(_ items: [CardItem]) {
        for i in items { mark(i, .acknowledged) }
    }

    private func mark(_ item: CardItem, _ action: ResolutionAction) {
        guard let k = item.file.key?.description else { return }
        store?.setResolution(Resolution(frameKey: k, action: action, detail: nil, at: Date()))
        resolutions[k, default: []].insert(action)
    }

    func verifyAll(_ card: CardModel) {
        guard let r = card.report else { return }
        let items = r.items.filter { ($0.verdict == .intact || $0.verdict == .trashed) && !isResolved($0, .verified) }
        Task {
            let done = await run(card, label: "Verifying (xxHash64)", items: items) { op, item, id in
                try op.verify(item, cardID: id) ? OperationRecord(action: .verified, source: item.file.url) : nil
            }
            let bad = items.count - done.count
            card.lastResult = bad == 0 ? "All \(done.count) shots match byte-for-byte" : "\(bad) shot\(bad == 1 ? "" : "s") did not match — see details"
        }
    }

    /// Shots whose intact copy is in a session (incl. its Trash).
    func deletableItems(_ card: CardModel) -> [CardItem] {
        card.report?.items.filter { ($0.verdict == .intact || $0.verdict == .trashed) && $0.match?.health == .intact } ?? []
    }

    /// Missing shots the user reviewed and chose not to import.
    func skippedItems(_ card: CardModel) -> [CardItem] {
        card.report?.items(.missing).filter { isResolved($0, .skipped) } ?? []
    }

    /// Files outside this project's shoot days (older jobs on a reused card).
    func otherShootItems(_ card: CardModel) -> [CardItem] {
        card.report?.items(.ignored) ?? []
    }

    /// Clears verified shots and skipped shots, so the card goes back in camera empty.
    func deleteVerified(_ card: CardModel) {
        let verified = deletableItems(card)
        let skipped = skippedItems(card)
        let hash = settings.hashBeforeDelete
        Task {
            let done = await run(card, label: "Clearing card", items: verified + skipped) { op, item, id in
                item.verdict == .missing
                    ? try op.deleteUnmatchedFromCard(item, cardID: id)
                    : try op.deleteFromCard(item, cardID: id, hashVerify: hash)
            }
            card.lastResult = "Deleted \(done.count) of \(verified.count + skipped.count) shots from \(card.ref.name)"
            scan(card)
        }
    }

    func deleteOtherShoots(_ card: CardModel) {
        let items = otherShootItems(card)
        Task {
            let done = await run(card, label: "Deleting other shoots", items: items) { op, item, id in
                try op.deleteUnmatchedFromCard(item, cardID: id)
            }
            card.lastResult = "Deleted \(done.count) files from other shoots"
            scan(card)
        }
    }

    func eject(_ card: CardModel) {
        guard !card.isBusy else { return }
        card.phase = .ejecting
        let url = card.ref.volumeURL
        Task {
            let error = await Task.detached { () -> String? in
                do { try NSWorkspace.shared.unmountAndEjectDevice(at: url); return nil } catch { return error.localizedDescription }
            }.value
            if let error { card.phase = .failed(error) }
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
        panel.prompt = "Watch"
        panel.message = "Choose a Capture One session, or a folder containing several shoot-day sessions."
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
