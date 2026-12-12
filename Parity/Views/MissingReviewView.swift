import SwiftUI
import ParityCore

/// Visual review of shots that never reached any session, before copying them into Capture/Recovered.
struct MissingReviewView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var selected = Set<String>()
    @State private var initialized = false

    private var card: CardModel? { model.cards.first { $0.id == model.reviewCardID } ?? model.cards.first }
    private var items: [CardItem] {
        (card?.report?.items(.missing) ?? []).filter { !model.isResolved($0, .skipped) }
            .sorted { ($0.realTime ?? .distantPast) < ($1.realTime ?? .distantPast) }
    }

    var body: some View {
        VStack(spacing: 0) {
            if let card, !items.isEmpty {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 220), spacing: 14)], spacing: 14) {
                        ForEach(items) { tile($0) }
                    }
                    .padding(16)
                }
                Divider()
                footer(card)
            } else {
                ContentUnavailableView("No missing shots", systemImage: "checkmark.circle",
                                       description: Text("Every shot on this card is accounted for."))
            }
        }
        .frame(minWidth: 560, minHeight: 400)
        .onAppear(perform: selectAll)
        .onChange(of: model.reviewCardID) { initialized = false; selectAll() }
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
                .frame(height: 150)
                .frame(maxWidth: .infinity)
                .background(Color.black.opacity(0.85))
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .overlay(alignment: .topTrailing) {
                    Image(systemName: isOn ? "checkmark.circle.fill" : "circle")
                        .font(.title2).foregroundStyle(isOn ? Color.accentColor : .white).padding(6)
                }
            Text(item.file.cameraName).font(.callout.weight(.medium))
            if let t = item.realTime {
                Text("\(Fmt.day.string(from: t)) \(Fmt.time.string(from: t)) · \(item.file.metadata?.bodyLabel ?? "")")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let plan = item.plan {
                Text("→ \(plan.session.name)/Capture/Recovered").font(.caption).foregroundStyle(.secondary)
                if let folder = plan.neighborFolder, let b = plan.before {
                    Text("Shot after \(b) in \(folder)").font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
                }
            }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 8).fill(isOn ? Color.accentColor.opacity(0.1) : .clear))
        .contentShape(Rectangle())
        .onTapGesture {
            if isOn { selected.remove(item.id) } else { selected.insert(item.id) }
        }
    }

    private func footer(_ card: CardModel) -> some View {
        let chosen = items.filter { selected.contains($0.id) }
        let skipped = items.filter { !selected.contains($0.id) }
        return HStack {
            Text("\(chosen.count) of \(items.count) selected").foregroundStyle(.secondary)
            Button("Select All") { selected = Set(items.map(\.id)) }.buttonStyle(.link)
            Button("None") { selected = [] }.buttonStyle(.link)
            Spacer()
            Button("Skip \(skipped.count) Unselected") { model.skip(skipped) }
                .disabled(skipped.isEmpty)
                .help("Marks them as reviewed (e.g. test shots) so the card can be cleared for format.")
            Button("Recover \(chosen.count) into Recovered") {
                model.recover(chosen, from: card)
                if skipped.isEmpty { dismiss() }
            }
            .keyboardShortcut(.defaultAction)
            .disabled(chosen.isEmpty || card.isBusy)
        }
        .padding(12)
    }
}

struct Thumbnail: View {
    let url: URL
    @State private var image: NSImage?

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image).resizable().scaledToFit()
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .task(id: url) {
            let u = url
            let data = await Task.detached(priority: .utility) { try? CR3Inspector.previewJPEG(url: u) }.value
            if let data { image = NSImage(data: data) }
        }
    }
}
