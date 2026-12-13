import SwiftUI
import ParityCore

private struct ContentHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

struct MenuPanel: View {
    @Environment(AppModel.self) private var model
    /// Render without the scroll container (offscreen snapshots).
    var expanded = false

    /// The whole panel may grow to 60% of the screen before its content scrolls; header and footer
    /// take roughly `chromeHeight` of that.
    private static let maxPanelFraction: CGFloat = 0.6
    private static let chromeHeight: CGFloat = 160
    private var maxContentHeight: CGFloat {
        let screen = NSScreen.main?.visibleFrame.height ?? 900
        return max(screen * Self.maxPanelFraction - Self.chromeHeight, 300)
    }
    @State private var contentHeight: CGFloat = 0
    @State private var skipRequest: CardRequest?

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if expanded {
                content
            } else if contentHeight > maxContentHeight {
                ScrollView {
                    measuredContent
                }
                .frame(height: maxContentHeight)
            } else {
                measuredContent
            }
            Divider()
            footer
        }
        .frame(width: 360)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var measuredContent: some View {
        content
            .background(
                GeometryReader { proxy in
                    Color.clear.preference(key: ContentHeightKey.self, value: proxy.size.height)
                }
            )
            .onPreferenceChange(ContentHeightKey.self) { height in
                if abs(height - contentHeight) > 1 {
                    contentHeight = height
                }
            }
    }

    // MARK: Header & Footer

    private var header: some View {
        HStack(spacing: 6) {
            VStack(alignment: .leading, spacing: 1) {
                Text("Parity")
                    .font(.headline)
                Text(statusLine)
                    .font(.caption)
                    .foregroundStyle(model.storeError != nil ? .red : .secondary)
                    .monospacedDigit()
                    .lineLimit(1)
            }
            Spacer()
            if model.activeSession != nil {
                Button {
                    model.revealActiveSession()
                } label: {
                    Image(systemName: "folder")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .help("Reveal Session in Finder")
            }
            if model.isScanningProject {
                ProgressView()
                    .controlSize(.small)
                    .frame(width: 22, height: 22)
            } else {
                Button {
                    Task { await model.rescanProject() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .help("Rescan Sessions")
                .keyboardShortcut("r", modifiers: .command)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var statusLine: String {
        if let e = model.storeError { return e }
        guard let p = model.project, !p.sessions.isEmpty else { return "No active session" }
        var parts = [Fmt.plural(p.sessions.count, "session"), Fmt.plural(p.identifiedCount, "frame")]
        let settled = model.settledStubs.count
        let transferring = model.transferringStubs.count
        if settled > 0 {
            parts.insert(Fmt.plural(settled, "incomplete file"), at: 0)
        } else if transferring > 0 {
            parts.append("\(transferring.formatted()) transferring")
        }
        return parts.joined(separator: " · ")
    }

    private var footer: some View {
        VStack(spacing: 1) {
            if !model.sessions.isEmpty {
                MenuFooterRow(
                    title: model.wrapNotesCopied ? "Wrap Notes Copied" : "Copy Wrap Notes",
                    shortcut: "⇧⌘C"
                ) {
                    model.copyWrapNotes()
                }
                .keyboardShortcut("c", modifiers: [.command, .shift])

                Divider()
                    .padding(.vertical, 3)
            }

            MenuFooterRow(title: "Settings…", shortcut: "⌘,") {
                model.showSettings()
            }
            .keyboardShortcut(",", modifiers: .command)

            MenuFooterRow(title: "Quit Parity", shortcut: "⌘Q") {
                NSApp.terminate(nil)
            }
            .keyboardShortcut("q", modifiers: .command)
        }
        .padding(5)
    }

    // MARK: Content

    private var content: some View {
        VStack(alignment: .leading, spacing: 14) {
            if model.sessions.isEmpty { emptyState }
            notices
            if !model.settledStubs.isEmpty { ProxyList(stubs: model.settledStubs) }
            if model.settings.detectDroppedFrames && !model.gaps.isEmpty { droppedFramesSection }
            if !model.cards.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    SectionHeader(title: model.cards.count == 1 ? "Card" : "Cards")
                    ForEach(model.cards) { CardPanel(card: $0) }
                }
            }
            if !model.backupStatuses.isEmpty { backupsSection }
            if !model.requests.isEmpty && !model.sessions.isEmpty { requestList }
            if !model.days.isEmpty { timelineSection }
        }
        .padding(14)
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("No Session Open")
                .font(.subheadline.weight(.semibold))
            Text("Open a session in Capture One, or add a project folder.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button("Add Folder…") { model.addProjectRoot() }
                .buttonStyle(.bordered)
                .controlSize(.small)
        }
        .popoverGroup(padding: 12)
    }

    @ViewBuilder private var notices: some View {
        if model.settings.followCaptureOne && model.captureOne.automationDenied {
            NoticeRow(
                symbol: "lock.shield",
                tint: .orange,
                text: "Allow Parity to access Capture One in System Settings › Privacy & Security › Automation to follow open sessions automatically."
            ) {
                Button("Open Privacy Settings") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation") {
                        NSWorkspace.shared.open(url)
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        if !model.pendingPurges.isEmpty {
            NoticeRow(
                symbol: "photo.badge.arrow.down",
                tint: .accentColor,
                text: "Previews for \(Fmt.plural(model.pendingPurges.count, "repaired file")) will refresh when Capture One quits."
            ) {
                Button("Copy Filenames") { model.copyPendingFilenames() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
        ForEach(model.backupSuggestions) { s in
            NoticeRow(
                symbol: "externaldrive.badge.plus",
                tint: .accentColor,
                text: "Backup copy of \(s.primarySession.name) found on \(s.volumeName)."
            ) {
                HStack(spacing: 6) {
                    Button("Add Backup") { model.acceptBackupSuggestion(s) }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    Button("Dismiss") { model.dismissBackupSuggestion(s) }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
            }
        }
        ForEach(model.clockNotes, id: \.body) { c in
            NoticeRow(
                symbol: "clock.badge.exclamationmark",
                tint: .orange,
                text: "\(c.label) clock is \(Fmt.clockOffset(c.offset)). Adjusted automatically."
            )
        }
        if let offline = model.project?.offline, !offline.isEmpty {
            NoticeRow(
                symbol: "icloud.and.arrow.down",
                tint: .secondary,
                text: "\(Fmt.plural(offline.count, "file")) \(offline.count == 1 ? "is" : "are") stored online only and could not be checked."
            )
        }
    }

    private var droppedFramesSection: some View {
        let totalMissing = model.gaps.reduce(0) { $0 + $1.missingCount }
        let visible = Array(model.gaps.prefix(5))
        return VStack(alignment: .leading, spacing: 6) {
            SectionHeader(title: "Dropped Frames", trailing: Fmt.plural(totalMissing, "frame"))
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(visible.enumerated()), id: \.element.id) { index, g in
                    if index > 0 { Divider().padding(.leading, 32) }
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.circle.fill")
                            .font(.callout)
                            .foregroundStyle(.orange)
                            .symbolRenderingMode(.hierarchical)
                            .frame(width: 16)
                            .padding(.top, 1)
                        VStack(alignment: .leading, spacing: 1) {
                            Text("\(g.label) · \(Fmt.range(g.startTime, g.endTime))")
                                .font(.callout)
                                .monospacedDigit()
                            Text("\(Fmt.plural(g.missingCount, "frame")) missing between \(g.afterName) and \(g.beforeName)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                }
                if model.gaps.count > 5 {
                    Divider().padding(.leading, 32)
                    Text("\(model.gaps.count - 5) more gaps")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 34)
                        .padding(.vertical, 6)
                }
            }
            .popoverGroup(padding: 0)
        }
    }

    /// "Verify Checksums", or "Verify 12 New Frames" once earlier frames are already checksummed.
    private var verifyButtonTitle: String {
        let connected = model.backupStatuses.filter(\.isConnected)
        let pending = connected.reduce(0) { $0 + $1.hashPendingCount }
        let done = connected.reduce(0) { $0 + $1.hashCheckedCount }
        return done > 0 && pending > 0 ? "Verify \(Fmt.plural(pending, "New Frame"))" : "Verify Checksums"
    }

    private var backupsSection: some View {
        let hasConnected = model.backupStatuses.contains(where: \.isConnected)
        let allHashVerified = model.backupStatuses.filter(\.isConnected).allSatisfy(\.isHashVerified)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text("Backups")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if hasConnected && !model.isVerifyingBackups && !allHashVerified {
                    Button(verifyButtonTitle) { model.verifyBackupsWithHash() }
                        .buttonStyle(.borderless)
                        .font(.caption)
                        .foregroundStyle(Color.accentColor)
                }
            }
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(model.backupStatuses.enumerated()), id: \.element.id) { index, status in
                    if index > 0 { Divider().padding(.leading, 32) }
                    HStack(alignment: .center, spacing: 8) {
                        Image(systemName: backupSymbol(status))
                            .font(.callout)
                            .foregroundStyle(backupTint(status))
                            .symbolRenderingMode(.hierarchical)
                            .frame(width: 16)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(status.destination.volumeName)
                                .font(.callout)
                                .lineLimit(1)
                            Text(backupDetail(status))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                        Spacer(minLength: 4)
                        if status.isConnected {
                            Button {
                                NSWorkspace.shared.activateFileViewerSelecting([status.destination.backupURL])
                            } label: {
                                Image(systemName: "folder")
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.borderless)
                            .help("Reveal Backup in Finder")
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                }
                if !model.isVerifyingBackups, model.backupVerifyResult != nil {
                    Divider()
                    verifyResultRow
                }
                if model.isVerifyingBackups {
                    Divider()
                    VStack(alignment: .leading, spacing: 4) {
                        if let p = model.backupVerifyProgress, p.total > 0 {
                            ProgressView(value: Double(p.done), total: Double(p.total))
                            Text("\(model.isAutoVerifying ? "Checking checksums while shooting is paused" : "Comparing checksums") (\(p.done.formatted()) of \(p.total.formatted()))…")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        } else {
                            ProgressView().progressViewStyle(.linear)
                            Text("Comparing checksums…")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(10)
                }
            }
            .popoverGroup(padding: 0)
        }
    }

    private func backupSymbol(_ s: BackupStatus) -> String {
        if !s.isConnected { return "externaldrive.badge.xmark" }
        if s.isComplete { return "externaldrive.badge.checkmark" }
        return "externaldrive.badge.exclamationmark"
    }

    private func backupTint(_ s: BackupStatus) -> Color {
        if !s.isConnected { return .secondary }
        if s.isComplete { return .green }
        return .orange
    }

    private func backupDetail(_ s: BackupStatus) -> String {
        guard s.isConnected else { return "Not connected" }
        var issues: [String] = []
        if s.missingCount > 0 { issues.append("\(s.missingCount.formatted()) missing") }
        if s.damagedCount > 0 { issues.append("\(s.damagedCount.formatted()) damaged") }
        if s.hashReadErrorCount > 0 { issues.append("\(s.hashReadErrorCount.formatted()) unreadable") }
        if s.hashMismatchCount > 0 { issues.append("\(s.hashMismatchCount.formatted()) checksum \(s.hashMismatchCount == 1 ? "mismatch" : "mismatches")") }
        if s.isHashVerified {
            var line = "\(s.primaryCR3Count.formatted()) CR3 · checksums match"
            if let at = s.lastHashVerifiedAt { line += " · \(Fmt.relative(at))" }
            return line
        }
        var line = "\(s.matchedCount.formatted()) of \(s.primaryCR3Count.formatted()) CR3 copied"
        if !issues.isEmpty { line += " · " + issues.joined(separator: ", ") }
        let verified = s.hashCheckedCount - s.hashMismatchCount
        if verified > 0 { line += " · \(verified.formatted()) checksummed" }
        return line
    }

    private var verifyResultRow: some View {
        let ok = model.backupStatuses.filter(\.isConnected).allSatisfy { $0.hashMismatchCount == 0 && $0.hashReadErrorCount == 0 && $0.missingCount == 0 && $0.damagedCount == 0 }
        let paused = ok && model.backupVerifyPaused
        return HStack(spacing: 6) {
            Image(systemName: paused ? "pause.circle.fill" : ok ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(paused ? Color.secondary : ok ? Color.green : Color.orange)
            Text(model.backupVerifyResult ?? "")
                .foregroundStyle(ok ? Color.primary : Color.orange)
            Spacer(minLength: 0)
            if let at = model.backupVerifyResultAt {
                Text(Fmt.time.string(from: at))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
        .font(.caption)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }

    private var requestList: some View {
        let visible = Array(model.requests.prefix(6))
        return VStack(alignment: .leading, spacing: 6) {
            SectionHeader(title: "Cards Needed")
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(visible.enumerated()), id: \.element.id) { index, r in
                    if index > 0 { Divider().padding(.leading, 32) }
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "sdcard")
                            .font(.callout)
                            .foregroundStyle(r.proxies > 0 ? .red : .secondary)
                            .frame(width: 16)
                            .padding(.top, 1)
                        VStack(alignment: .leading, spacing: 1) {
                            Text("\(r.label) · \(Fmt.day.string(from: r.start)), \(Fmt.range(r.start, r.end))")
                                .font(.callout)
                                .monospacedDigit()
                            Text(requestDetail(r))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                        Spacer(minLength: 0)
                        if r.unchecked > 0 {
                            Button("Skip…") { skipRequest = r }
                                .buttonStyle(.borderless)
                                .font(.caption)
                                .help("The card was wiped before Parity checked it")
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                }
                if model.requests.count > 6 {
                    Divider().padding(.leading, 32)
                    Text("\(model.requests.count - 6) more")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 34)
                        .padding(.vertical, 6)
                }
            }
            .popoverGroup(padding: 0)
            .confirmationDialog(
                "Skip Verification for \(skipRequest.map { Fmt.plural($0.unchecked, "Frame") } ?? "Frames")?",
                isPresented: Binding(get: { skipRequest != nil }, set: { if !$0 { skipRequest = nil } }),
                presenting: skipRequest
            ) { r in
                Button("Skip Verification") { model.skipVerification(r) }
            } message: { r in
                Text(skipMessage(r))
            }
        }
    }

    private func skipMessage(_ r: CardRequest) -> String {
        var m = "Use this when the \(r.label) card for \(Fmt.range(r.start, r.end)) was formatted before Parity checked it. "
            + "These frames will no longer be requested and are marked as not verified in the timeline and wrap notes."
        if r.proxies > 0 {
            m += "\n\n\(Fmt.plural(r.proxies, "incomplete file")) in this range stay flagged."
        }
        return m
    }

    private func requestDetail(_ r: CardRequest) -> String {
        let unchecked = r.frames - r.proxies
        var parts: [String] = []
        if r.proxies > 0 { parts.append("\(r.proxies.formatted()) incomplete") }
        if unchecked > 0 { parts.append("\(unchecked.formatted()) unchecked") }
        return parts.joined(separator: ", ")
    }

    private var timelineSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionHeader(title: "Timeline")
            VStack(alignment: .leading, spacing: 10) {
                ForEach(Array(model.days.enumerated()), id: \.element.id) { index, day in
                    if index > 0 { Divider() }
                    DayTimelineView(day: day)
                }
                Divider()
                legend
            }
            .popoverGroup(padding: 10)
        }
    }

    private var legendItems: [(Coverage, String)] {
        var items: [(Coverage, String)] = [(.verified, "Verified"), (.unseen, "Unchecked"), (.proxy, "Incomplete")]
        if model.waivedFrameCount > 0 { items.insert((.waived, "Skipped"), at: 1) }
        return items
    }

    private var legend: some View {
        VStack(alignment: .leading, spacing: 6) {
            cardLegend
            if model.days.contains(where: \.hasBackups) { backupLegend }
        }
    }

    private var backupLegend: some View {
        HStack(spacing: 12) {
            Text("Backup:")
            ForEach([(BackupFrameState.checksumVerified, "Checksum OK"), (.copied, "Copied"), (.problem, "Missing")], id: \.1) { st, t in
                HStack(spacing: 5) {
                    Capsule().fill(st.color).frame(width: 8, height: 3)
                    Text(t)
                }
            }
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
    }

    private var cardLegend: some View {
        HStack(spacing: 12) {
            ForEach(legendItems, id: \.1) { c, t in
                HStack(spacing: 5) {
                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                        .fill(c.color)
                        .frame(width: 8, height: 8)
                    Text(t)
                }
            }
            if model.waivedFrameCount > 0 {
                Spacer(minLength: 0)
                Button("Request Skipped") { model.restoreSkippedVerification() }
                    .buttonStyle(.link)
                    .help("Ask for the cards you skipped again")
            }
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
    }
}

struct NoticeRow<Accessory: View>: View {
    let symbol: String
    let tint: Color
    let text: String
    @ViewBuilder var accessory: () -> Accessory

    init(symbol: String, tint: Color, text: String, @ViewBuilder accessory: @escaping () -> Accessory = { EmptyView() }) {
        self.symbol = symbol
        self.tint = tint
        self.text = text
        self.accessory = accessory
    }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: symbol)
                .font(.callout)
                .foregroundStyle(tint)
                .symbolRenderingMode(.hierarchical)
                .frame(width: 16)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 6) {
                Text(text)
                    .font(.caption)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                accessory()
            }
            Spacer(minLength: 0)
        }
        .popoverGroup(padding: 10)
    }
}

/// Incomplete transfers grouped by session folder.
struct ProxyList: View {
    let stubs: [SessionFile]

    private struct Group: Identifiable {
        var id: String
        var title: String
        var files: [SessionFile]
    }

    private var groups: [Group] {
        Dictionary(grouping: stubs) { "\($0.session.name)/\($0.relativeFolder)" }
            .map { Group(id: $0.key, title: $0.key, files: $0.value.sorted { $0.url.lastPathComponent < $1.url.lastPathComponent }) }
            .sorted { $0.id < $1.id }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionHeader(title: "Incomplete Transfers", trailing: Fmt.plural(stubs.count, "file"))
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(groups.enumerated()), id: \.element.id) { index, g in
                    if index > 0 { Divider().padding(.leading, 32) }
                    let bodies = Set(g.files.compactMap { $0.metadata?.bodyLabel }).sorted().joined(separator: ", ")
                    HStack(alignment: .center, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.callout)
                            .foregroundStyle(.red)
                            .symbolRenderingMode(.hierarchical)
                            .frame(width: 16)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(g.title)
                                .font(.callout)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Text(detailText(count: g.files.count, bodies: bodies))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                        Spacer(minLength: 4)
                        Button {
                            NSWorkspace.shared.activateFileViewerSelecting(g.files.map(\.url))
                        } label: {
                            Image(systemName: "folder")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.borderless)
                        .help("Reveal in Finder")
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                }
            }
            .popoverGroup(padding: 0)
        }
    }

    private func detailText(count: Int, bodies: String) -> String {
        var parts = [Fmt.plural(count, "file")]
        if !bodies.isEmpty { parts.append(bodies) }
        return parts.joined(separator: " · ")
    }
}
