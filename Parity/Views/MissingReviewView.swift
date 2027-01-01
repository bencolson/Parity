import SwiftUI
import ParityCore

/// Visual review of frames that did not transfer to any session, before recovering them to Capture/Recovered.
struct MissingReviewView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    var onClose: (() -> Void)?
    @State private var selected = Set<String>()
    @State private var initialized = false

    /// Strictly matches the card opened for review; never falls back to another mounted card on unmount.
    private var card: CardModel? {
        guard let id = model.reviewCardID else { return nil }
        return model.cards.first { $0.id == id }
    }
    private var items: [CardItem] {
        (card?.report?.items(.missing) ?? []).filter { !model.isResolved($0, .skipped, cardID: card?.id) }
            .sorted { ($0.realTime ?? .distantPast) < ($1.realTime ?? .distantPast) }
    }

    var body: some View {
        VStack(spacing: 0) {
            if let card, !items.isEmpty {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 200), spacing: 16)], spacing: 16) {
                        ForEach(items) { tile($0) }
                    }
                    .padding(20)
                }
                Divider()
                footer(card)
            } else {
                ContentUnavailableView(
                    "No Missing Frames",
                    systemImage: "checkmark.circle",
                    description: Text("All frames from this card are accounted for.")
                )
            }
        }
        .frame(minWidth: 580, minHeight: 420)
        .navigationTitle(card?.ref.name ?? "Missing Frames")
        .navigationSubtitle(subtitle)
        .toolbar {
            if !items.isEmpty {
                ToolbarItemGroup {
                    Button("Select All") { selected = Set(items.map(\.id)) }
                        .disabled(selected.count == items.count)
                    Button("Deselect All") { selected = [] }
                        .disabled(selected.isEmpty)
                }
            }
        }
        .onAppear(perform: selectAll)
        .onChange(of: model.reviewCardID) { initialized = false; selectAll() }
        .onChange(of: card?.id) {
            if card == nil {
                selected = []
                initialized = false
            } else {
                initialized = false
                selectAll()
            }
        }
    }

    private var subtitle: String {
        guard !items.isEmpty else { return "" }
        let dest = model.settings.recoverToNeighborFolder ? "Neighboring Capture folders" : "Capture/Recovered"
        return "\(Fmt.plural(items.count, "missing frame")) · \(dest)"
    }

    private func selectAll() {
        guard !initialized else { return }
        selected = Set(items.map(\.id))
        initialized = true
    }

    private func tile(_ item: CardItem) -> some View {
        let isOn = selected.contains(item.id)
        return VStack(alignment: .leading, spacing: 6) {
            Thumbnail(url: item.file.url)
                .frame(height: 144)
                .frame(maxWidth: .infinity)
                .background(Color.black.opacity(0.9))
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(isOn ? Color.accentColor : Color.secondary.opacity(0.25), lineWidth: isOn ? 2 : 0.5)
                )
                .overlay(alignment: .topTrailing) {
                    ZStack {
                        Circle()
                            .fill(isOn ? Color.accentColor : Color.black.opacity(0.45))
                            .frame(width: 22, height: 22)
                        Image(systemName: isOn ? "checkmark" : "circle")
                            .font(isOn ? .caption.weight(.bold) : .body)
                            .foregroundStyle(.white)
                    }
                    .padding(8)
                }

            VStack(alignment: .leading, spacing: 2) {
                Text(item.file.cameraName)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)

                if let meta = metadataLine(item) {
                    Text(meta)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .lineLimit(1)
                }

                if let context = contextLine(item) {
                    Text(context)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 2)
        }
        .contentShape(Rectangle())
        .onTapGesture {
            if isOn { selected.remove(item.id) } else { selected.insert(item.id) }
        }
    }

    private func metadataLine(_ item: CardItem) -> String? {
        var parts: [String] = []
        if let t = item.realTime {
            parts.append("\(Fmt.day.string(from: t)), \(Fmt.time.string(from: t))")
        }
        if let body = item.file.metadata?.bodyLabel, !body.isEmpty {
            parts.append(body)
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func contextLine(_ item: CardItem) -> String? {
        guard let plan = item.plan else { return nil }
        var parts: [String] = []
        if model.settings.recoverToNeighborFolder {
            parts.append(plan.targetRelativeLabel(preferNeighborFolder: true))
        }
        if let b = plan.before {
            parts.append("After \(b)")
        }
        if model.sessions.count > 1 {
            parts.append(plan.session.name)
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func footer(_ card: CardModel) -> some View {
        let chosen = items.filter { selected.contains($0.id) }
        let skipped = items.filter { !selected.contains($0.id) }

        return HStack(spacing: 10) {
            Text("\(chosen.count.formatted()) of \(items.count.formatted()) selected")
                .font(.callout)
                .foregroundStyle(.secondary)
                .monospacedDigit()

            Spacer()

            Button(skipped.isEmpty ? "Skip Unselected" : "Skip \(skipped.count.formatted()) Unselected") {
                model.skip(skipped, on: card)
            }
            .buttonStyle(.bordered)
            .disabled(skipped.isEmpty)
            .help("Mark unselected frames as reviewed so the card can be cleared for formatting.")

            Button(chosen.isEmpty ? "Recover" : "Recover \(Fmt.plural(chosen.count, "Frame"))") {
                model.recover(chosen, from: card)
                if skipped.isEmpty {
                    if let onClose { onClose() } else { dismiss() }
                }
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(chosen.isEmpty || card.isBusy)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.bar)
    }
}

struct Thumbnail: View {
    let url: URL
    @State private var image: NSImage?

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
            } else {
                ProgressView()
                    .controlSize(.small)
            }
        }
        .task(id: url) {
            let u = url
            let data = await Task.detached(priority: .utility) { try? CR3Inspector.previewJPEG(url: u) }.value
            if let data { image = NSImage(data: data) }
        }
    }
}

#if DEBUG
#Preview("Missing frames review") {
    MissingReviewView()
        .environment(AppModel.preview())
        .frame(width: 720, height: 520)
}
#endif
