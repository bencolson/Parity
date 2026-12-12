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

    private let maxContentHeight: CGFloat = 500
    @State private var contentHeight: CGFloat = 0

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
        HStack(spacing: 8) {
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
            if model.isScanningProject {
                ProgressView()
                    .controlSize(.small)
            } else {
                Button {
                    Task { await model.rescanProject() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.callout)
                        .foregroundStyle(.secondary)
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
        if !p.stubs.isEmpty {
            parts.insert(Fmt.plural(p.stubs.count, "incomplete file"), at: 0)
        }
        return parts.joined(separator: " · ")
    }

    private var footer: some View {
        VStack(spacing: 1) {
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
            if !model.stubs.isEmpty { ProxyList(stubs: model.stubs) }
            if !model.cards.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    SectionHeader(title: model.cards.count == 1 ? "Card" : "Cards")
                    ForEach(model.cards) { CardPanel(card: $0) }
                }
            }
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
        }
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

    private var legend: some View {
        HStack(spacing: 12) {
            ForEach([(Coverage.verified, "Verified"), (.unseen, "Unchecked"), (.proxy, "Incomplete")], id: \.1) { c, t in
                HStack(spacing: 5) {
                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                        .fill(c.color)
                        .frame(width: 8, height: 8)
                    Text(t)
                }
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
                    let arriving = g.files.filter { Date().timeIntervalSince($0.modified) < 90 }.count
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
                            Text(detailText(count: g.files.count, bodies: bodies, arriving: arriving))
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

    private func detailText(count: Int, bodies: String, arriving: Int) -> String {
        var parts = [Fmt.plural(count, "file")]
        if !bodies.isEmpty { parts.append(bodies) }
        if arriving > 0 { parts.append("\(arriving.formatted()) transferring") }
        return parts.joined(separator: " · ")
    }
}
