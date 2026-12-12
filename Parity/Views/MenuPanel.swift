import SwiftUI
import ParityCore

struct MenuPanel: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openSettings) private var openSettings
    /// Render without the scroll container (offscreen snapshots).
    var expanded = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if expanded {
                content
            } else {
                ViewThatFits(in: .vertical) {
                    content
                    ScrollView { content }.frame(height: 560)
                }
            }
            Divider()
            footer
        }
        .frame(width: 440)
    }

    // MARK: Header / footer

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: model.statusSymbol)
                .font(.title2)
                .foregroundStyle(model.stubs.isEmpty ? Color.accentColor : .red)
            VStack(alignment: .leading, spacing: 1) {
                Text("Parity").font(.headline)
                Text(statusLine).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            if model.isScanningProject { ProgressView().controlSize(.small) }
        }
        .padding(12)
    }

    private var statusLine: String {
        if let e = model.storeError { return e }
        guard let p = model.project, !p.sessions.isEmpty else { return "No session yet" }
        var parts = [Fmt.plural(p.sessions.count, "session"), Fmt.plural(p.identifiedCount, "frame")]
        if !p.stubs.isEmpty { parts.insert(Fmt.plural(p.stubs.count, "proxy", "proxies"), at: 0) }
        return parts.joined(separator: " · ")
    }

    private var footer: some View {
        HStack {
            Button { Task { await model.rescanProject() } } label: { Label("Rescan", systemImage: "arrow.clockwise") }
            Spacer()
            Button {
                NSApp.activate(ignoringOtherApps: true)
                openSettings()
            } label: { Label("Settings", systemImage: "gearshape") }
            Button { NSApp.terminate(nil) } label: { Label("Quit", systemImage: "power") }
        }
        .buttonStyle(.borderless)
        .labelStyle(.iconOnly)
        .padding(.horizontal, 12).padding(.vertical, 8)
    }

    // MARK: Content

    private var content: some View {
        VStack(alignment: .leading, spacing: 16) {
            if model.sessions.isEmpty { emptyState }
            banners
            if !model.stubs.isEmpty { ProxyList(stubs: model.stubs) }
            ForEach(model.cards) { CardPanel(card: $0) }
            if !model.requests.isEmpty && !model.sessions.isEmpty { requestList }
            if !model.days.isEmpty {
                VStack(alignment: .leading, spacing: 12) {
                    SectionHeader(title: "Timeline")
                    ForEach(model.days) { DayTimelineView(day: $0) }
                    legend
                }
            }
        }
        .padding(12)
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Watch a Capture One session").font(.subheadline.weight(.semibold))
            Text("Parity follows the session open in Capture One automatically. You can also add a project folder that holds several shoot-day sessions.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Button("Choose Folder…") { model.addProjectRoot() }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(.quaternary.opacity(0.4)))
    }

    @ViewBuilder private var banners: some View {
        if !model.pendingPurges.isEmpty {
            Banner(symbol: "photo.badge.arrow.down", tint: .blue,
                   text: "\(Fmt.plural(model.pendingPurges.count, "rebuilt file")) will refresh their previews when Capture One quits. Or select them and use Image › Regenerate Previews.") {
                Button("Copy Filenames") { model.copyPendingFilenames() }.controlSize(.small)
            }
        }
        ForEach(model.clockNotes, id: \.body) { c in
            Banner(symbol: "clock.badge.exclamationmark", tint: .orange,
                   text: "\(c.label) clock is \(Fmt.clockOffset(c.offset)). Parity compensates automatically.")
        }
        if let offline = model.project?.offline, !offline.isEmpty {
            Banner(symbol: "icloud.and.arrow.down", tint: .secondary,
                   text: "\(Fmt.plural(offline.count, "file")) are online-only in your sync folder and weren't checked.")
        }
    }

    private var requestList: some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionHeader(title: "Cards to insert")
            ForEach(model.requests.prefix(6)) { r in
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "sdcard").foregroundStyle(r.proxies > 0 ? .red : .secondary)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("\(r.label) · \(Fmt.day.string(from: r.start)) \(Fmt.range(r.start, r.end))")
                            .font(.callout)
                        Text(requestDetail(r))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            if model.requests.count > 6 {
                Text("+ \(model.requests.count - 6) more ranges").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func requestDetail(_ r: CardRequest) -> String {
        let unchecked = r.frames - r.proxies
        var parts: [String] = []
        if r.proxies > 0 { parts.append("\(Fmt.plural(r.proxies, "proxy", "proxies")) to rebuild") }
        if unchecked > 0 { parts.append("\(Fmt.plural(unchecked, "frame")) not yet checked against a card") }
        return parts.joined(separator: " · ")
    }

    private var legend: some View {
        HStack(spacing: 12) {
            ForEach([(Coverage.verified, "Card checked"), (.unseen, "No card seen"), (.proxy, "Proxy only")], id: \.1) { c, t in
                HStack(spacing: 4) {
                    RoundedRectangle(cornerRadius: 2).fill(c.color).frame(width: 10, height: 8)
                    Text(t)
                }
            }
        }
        .font(.caption2).foregroundStyle(.secondary)
    }
}

struct Banner<Accessory: View>: View {
    let symbol: String
    let tint: Color
    let text: String
    @ViewBuilder var accessory: () -> Accessory

    init(symbol: String, tint: Color, text: String, @ViewBuilder accessory: @escaping () -> Accessory = { EmptyView() }) {
        self.symbol = symbol; self.tint = tint; self.text = text; self.accessory = accessory
    }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: symbol).foregroundStyle(tint)
            VStack(alignment: .leading, spacing: 6) {
                Text(text).font(.caption).fixedSize(horizontal: false, vertical: true)
                accessory()
            }
            Spacer(minLength: 0)
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 8).fill(tint.opacity(0.08)))
    }
}

/// crxp stubs grouped by session folder, with the body and time range to find the right card.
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
            SectionHeader(title: "Proxy files", trailing: "only a preview arrived")
            ForEach(groups) { g in
                let bodies = Set(g.files.compactMap { $0.metadata?.bodyLabel }).sorted().joined(separator: ", ")
                let arriving = g.files.filter { Date().timeIntervalSince($0.modified) < 90 }.count
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(g.title).font(.callout).lineLimit(1).truncationMode(.middle)
                        Text("\(Fmt.plural(g.files.count, "proxy", "proxies")) · \(bodies)\(arriving > 0 ? " · \(arriving) still arriving" : "")")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {
                        NSWorkspace.shared.activateFileViewerSelecting(g.files.map(\.url))
                    } label: { Image(systemName: "magnifyingglass") }
                        .buttonStyle(.borderless).help("Show in Finder")
                }
            }
        }
    }
}
