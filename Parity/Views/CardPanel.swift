import SwiftUI
import ParityCore

struct CardPanel: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    let card: CardModel
    @State private var confirmDelete = false
    @State private var confirmOther = false
    @State private var showDetails = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            switch card.phase {
            case .scanning(let done, let total):
                progress(total == 0 ? "Reading card…" : "Reading card · \(done.formatted()) of \(total.formatted())", done, total)
            case .working(let label, let done, let total):
                progress("\(label) · \(done) of \(total)", done, total)
            case .ejecting:
                progress("Ejecting…", 0, 0)
            case .failed(let msg):
                Label(msg, systemImage: "xmark.octagon").font(.caption).foregroundStyle(.red)
            case .ready:
                EmptyView()
            }
            if let r = card.report { summary(r) }
            if let msg = card.lastResult, !card.isBusy {
                Label(msg, systemImage: "checkmark.circle").font(.caption).foregroundStyle(.secondary)
            }
            if !card.errors.isEmpty {
                DisclosureGroup("\(Fmt.plural(card.errors.count, "problem"))") {
                    ForEach(card.errors, id: \.self) { Text($0).font(.caption2).textSelection(.enabled) }
                }
                .font(.caption).foregroundStyle(.red)
            }
            if let r = card.report, case .ready = card.phase { actions(r) }
            if let gate = model.gate(for: card) { gateView(gate) }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).strokeBorder(.quaternary))
    }

    private var header: some View {
        HStack {
            Image(systemName: "sdcard.fill")
            VStack(alignment: .leading, spacing: 0) {
                Text(card.ref.name).font(.subheadline.weight(.semibold))
                if let r = card.report, let span = r.span {
                    Text("\(Fmt.day.string(from: span.lowerBound)) \(Fmt.range(span.lowerBound, span.upperBound)) · \(bodyLabels(r))")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer()
            Button { model.eject(card) } label: { Image(systemName: "eject") }
                .buttonStyle(.borderless).disabled(card.isBusy).help("Eject")
        }
    }

    private func bodyLabels(_ r: CardReport) -> String {
        Set(r.relevant.compactMap { $0.file.metadata?.bodyLabel }).sorted().joined(separator: ", ")
    }

    private func progress(_ label: String, _ done: Int, _ total: Int) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            if total > 0 { ProgressView(value: Double(done), total: Double(total)) } else { ProgressView().progressViewStyle(.linear) }
            Text(label).font(.caption).foregroundStyle(.secondary)
        }
    }

    private func summary(_ r: CardReport) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 3), spacing: 6) {
                ForEach([Verdict.intact, .trashed, .repair, .missing, .anomaly, .ignored], id: \.self) { v in
                    Chip(count: v == .anomaly ? r.count(.anomaly) + r.count(.unreadable) : r.count(v), title: v.title, color: v.color)
                }
            }
            let flagged = r.items.filter { $0.verdict == .anomaly || $0.verdict == .unreadable }
            if !flagged.isEmpty {
                DisclosureGroup(isExpanded: $showDetails) {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(flagged) { i in
                            Text("\(i.file.cameraName): \(i.note ?? i.verdict.title)").font(.caption2).textSelection(.enabled)
                        }
                        Button("Mark Reviewed") { model.acknowledge(flagged) }.controlSize(.small)
                    }
                } label: { Text("Anomalies").font(.caption) }
            }
        }
    }

    @ViewBuilder private func actions(_ r: CardReport) -> some View {
        let repair = r.count(.repair)
        let missing = r.items(.missing).filter { !model.isResolved($0, .skipped) }
        let unverified = r.items.filter { ($0.verdict == .intact || $0.verdict == .trashed) && !model.isResolved($0, .verified) }
        let deletable = model.deletableItems(card)
        let skipped = model.skippedItems(card)
        let others = model.otherShootItems(card)
        let clearable = deletable.count + skipped.count

        VStack(alignment: .leading, spacing: 6) {
            if repair > 0 {
                Button {
                    model.repairAll(card)
                } label: {
                    Label("Rebuild \(Fmt.plural(repair, "proxy file"))", systemImage: "wrench.and.screwdriver")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent).tint(.red)
                if model.captureOne.isRunning {
                    Text("Files are replaced atomically under their Capture One names, so edits and ratings stay. Previews refresh when Capture One quits.")
                        .font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            if !missing.isEmpty {
                Button {
                    model.reviewCardID = card.id
                    NSApp.activate(ignoringOtherApps: true)
                    openWindow(id: "missing")
                } label: {
                    Label("Review \(Fmt.plural(missing.count, "missing shot"))…", systemImage: "photo.stack").frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }
            if model.settings.hashVerifyAll && !unverified.isEmpty {
                Button {
                    model.verifyAll(card)
                } label: {
                    Label("Verify \(Fmt.plural(unverified.count, "shot")) with xxHash64", systemImage: "checkmark.shield").frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }
            if model.settings.allowCardDeletion && clearable > 0 {
                Button(role: .destructive) {
                    confirmDelete = true
                } label: {
                    Label("Clear \(Fmt.plural(clearable, "shot")) from Card", systemImage: "trash").frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .confirmationDialog("Delete \(clearable) shots from \(card.ref.name)?", isPresented: $confirmDelete) {
                    Button("Delete from Card", role: .destructive) { model.deleteVerified(card) }
                } message: {
                    Text(deleteMessage(verified: deletable.count, skipped: skipped.count))
                }
            }
            if model.settings.allowCardDeletion && !others.isEmpty && clearable == 0 {
                Button(role: .destructive) {
                    confirmOther = true
                } label: {
                    Label("Delete \(Fmt.plural(others.count, "file")) from Other Shoots", systemImage: "trash.slash").frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .confirmationDialog("Delete \(others.count) files from other shoots?", isPresented: $confirmOther) {
                    Button("Delete Permanently", role: .destructive) { model.deleteOtherShoots(card) }
                } message: {
                    Text("These are from days outside this project, so Parity can't confirm they're backed up anywhere. Only continue if you know that job is safe.")
                }
            }
        }
    }

    private func deleteMessage(verified: Int, skipped: Int) -> String {
        var m = model.settings.hashBeforeDelete
            ? "\(verified) shots are compared byte-for-byte (xxHash64) with their intact session copies first; anything that doesn't match stays on the card."
            : "\(verified) shots have their session copies re-checked as intact CR3s first; anything that isn't stays on the card."
        if skipped > 0 {
            m += "\n\n\(skipped) shot\(skipped == 1 ? " you skipped in review is" : "s you skipped in review are") not in any session — this card holds the only copy."
        }
        return m
    }

    private func gateView(_ gate: FormatGate) -> some View {
        Group {
            if gate.isSafe {
                Label("Safe to format", systemImage: "checkmark.seal.fill")
                    .font(.callout.weight(.semibold)).foregroundStyle(.green)
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    Label("Not safe to format yet", systemImage: "hand.raised.fill")
                        .font(.callout.weight(.semibold)).foregroundStyle(.orange)
                    ForEach(gate.blockers, id: \.self) { Text("• \($0)").font(.caption).foregroundStyle(.secondary) }
                }
            }
        }
    }
}
