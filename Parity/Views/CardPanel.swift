import SwiftUI
import ParityCore

struct CardPanel: View {
    @Environment(AppModel.self) private var model
    let card: CardModel
    @State private var pendingClearItems: [CardItem]?
    @State private var pendingOtherItems: [CardItem]?
    @State private var showAnomalies = false
    @State private var showOtherMedia = false
    @State private var showAllOtherMedia = false
    @State private var diagnosedRow: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header

            switch card.phase {
            case .scanning(let done, let total):
                progress(
                    total == 0
                        ? "Scanning card…"
                        : "Scanning card (\(done.formatted()) of \(total.formatted()))…",
                    done, total
                )
            case .working(let label, let done, let total):
                progress("\(label) (\(done.formatted()) of \(total.formatted()))…", done, total)
            case .ejecting:
                progress("Ejecting…", 0, 0)
            case .failed(let msg):
                Label(msg, systemImage: "exclamationmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
            case .ready:
                EmptyView()
            }

            if let ejectError = card.ejectError, !card.isBusy {
                Label(ejectError, systemImage: "exclamationmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let r = card.report {
                summary(r)
            }

            if let msg = card.lastResult, !card.isBusy {
                VStack(alignment: .leading, spacing: 5) {
                    Label(msg, systemImage: "checkmark.circle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if !card.lastRecoveredURLs.isEmpty {
                        Button("Reveal in Finder") {
                            model.revealRecovered(card)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }

            if !card.errors.isEmpty {
                DisclosureGroup(Fmt.plural(card.errors.count, "Error")) {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(card.errors, id: \.self) {
                            Text($0)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                    .padding(.top, 2)
                }
                .font(.caption)
                .foregroundStyle(.red)
            }

            if let r = card.report, case .ready = card.phase {
                actions(r)
            }

            if let gate = model.gate(for: card) {
                Divider()
                gateView(gate)
            }
        }
        .popoverGroup(padding: 10)
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "sdcard.fill")
                .font(.callout)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(card.ref.name)
                    .font(.subheadline.weight(.semibold))
                if let r = card.report, let subtitle = cardSubtitle(r) {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .lineLimit(1)
                }
            }
            Spacer()
            Button {
                model.eject(card)
            } label: {
                Image(systemName: "eject")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .disabled(card.isBusy)
            .help("Eject \(card.ref.name)")
        }
    }

    private func cardSubtitle(_ r: CardReport) -> String? {
        var parts: [String] = []
        if let span = r.span {
            parts.append("\(Fmt.day.string(from: span.lowerBound)), \(Fmt.range(span.lowerBound, span.upperBound))")
        }
        let bodies = Set(r.relevant.compactMap { $0.file.metadata?.bodyLabel }).sorted().joined(separator: ", ")
        if !bodies.isEmpty { parts.append(bodies) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func progress(_ label: String, _ done: Int, _ total: Int) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if total > 0 {
                ProgressView(value: Double(done), total: Double(total))
            } else {
                ProgressView().progressViewStyle(.linear)
            }
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
    }

    // MARK: Summary

    private struct CountRow: Identifiable {
        let id: String
        let title: String
        let count: Int
        let tint: Color
        let emphasized: Bool
        /// Frames behind the count; when present, clicking the count explains them.
        var items: [CardItem] = []
    }

    private func summaryRows(_ r: CardReport) -> [CountRow] {
        let anomalyCount = r.count(.anomaly) + r.count(.unreadable)
        let unackedMedia = model.settings.flagNonCR3Media
            ? r.otherMedia.filter { !model.isMediaAcknowledged($0, on: card) }.count
            : 0
        // Frames already dealt with (skipped in Missing review, anomalies marked reviewed) don't block
        // formatting, so don't show them as warnings.
        let missing = r.items(.missing)
        let skipped = missing.filter { model.isResolved($0, .skipped, cardID: card.id) }
        let skippedMissing = skipped.count
        let skippedIDs = Set(skipped.map(\.id))
        let unackedAnomalies = r.items.filter {
            ($0.verdict == .anomaly || $0.verdict == .unreadable) && !model.isResolved($0, .acknowledged, cardID: card.id)
        }.count
        let all: [CountRow] = [
            CountRow(id: "repair", title: "Incomplete", count: r.count(.repair), tint: .red, emphasized: true),
            CountRow(id: "missing", title: "Missing", count: missing.count - skippedMissing, tint: .orange, emphasized: true,
                     items: missing.filter { !skippedIDs.contains($0.id) }),
            CountRow(id: "anomaly", title: anomalyCount == 1 ? "Anomaly" : "Anomalies", count: anomalyCount,
                     tint: unackedAnomalies > 0 ? .orange : .secondary, emphasized: unackedAnomalies > 0),
            CountRow(id: "media", title: "Other Media", count: model.settings.flagNonCR3Media ? r.otherMedia.count : 0, tint: unackedMedia > 0 ? .orange : .secondary, emphasized: unackedMedia > 0),
            CountRow(id: "intact", title: "In Session", count: r.count(.intact), tint: .primary, emphasized: false),
            CountRow(id: "trashed", title: "In Trash", count: r.count(.trashed), tint: .secondary, emphasized: false),
            CountRow(id: "skipped", title: "Skipped (Not in Session)", count: skippedMissing, tint: .secondary, emphasized: false, items: skipped),
            CountRow(id: "ignored", title: "Other Shoots", count: r.count(.ignored), tint: .secondary, emphasized: false),
        ]
        return all.filter { $0.count > 0 }
    }

    private func countText(_ row: CountRow) -> some View {
        Text(row.count.formatted())
            .font(.callout.weight(row.emphasized ? .semibold : .regular))
            .foregroundStyle(row.tint)
            .monospacedDigit()
    }

    private func mediaExtensionSummary(_ media: [CardMediaFile]) -> String {
        let counts = Dictionary(grouping: media, by: \.ext).mapValues(\.count)
        return counts.keys.sorted().map { "\(counts[$0]!.formatted()) \($0)" }.joined(separator: ", ")
    }

    private func summary(_ r: CardReport) -> some View {
        let rows = summaryRows(r)
        let flagged = r.items.filter { $0.verdict == .anomaly || $0.verdict == .unreadable }

        return VStack(alignment: .leading, spacing: 6) {
            if rows.isEmpty {
                Text("No frames found on this card.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                VStack(spacing: 4) {
                    ForEach(rows) { row in
                        HStack {
                            Text(row.title)
                                .font(.callout)
                                .foregroundStyle(row.emphasized ? .primary : .secondary)
                            Spacer()
                            if row.items.isEmpty {
                                countText(row)
                            } else {
                                Button {
                                    diagnosedRow = row.id
                                } label: {
                                    HStack(spacing: 3) {
                                        countText(row)
                                        Image(systemName: "info.circle")
                                            .font(.caption)
                                            .foregroundStyle(row.tint)
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .help("Show details")
                                .popover(isPresented: Binding(
                                    get: { diagnosedRow == row.id },
                                    set: { if !$0 { diagnosedRow = nil } }
                                ), arrowEdge: .trailing) {
                                    FrameDiagnosisList(title: "\(row.title): \(Fmt.plural(row.count, "Frame"))", items: row.items)
                                        .environment(model)
                                }
                            }
                        }
                    }
                }
            }

            if !flagged.isEmpty {
                DisclosureGroup(isExpanded: $showAnomalies) {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(flagged) { i in
                            Text("\(i.file.cameraName): \(i.note ?? i.verdict.title)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                        Button("Mark Reviewed") { model.acknowledge(flagged, on: card) }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(!model.isStoreAvailable)
                            .padding(.top, 2)
                    }
                    .padding(.top, 2)
                } label: {
                    Text("Review Anomalies")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if model.settings.flagNonCR3Media && !r.otherMedia.isEmpty {
                let unacked = r.otherMedia.filter { !model.isMediaAcknowledged($0, on: card) }
                let visible = showAllOtherMedia ? r.otherMedia : Array(r.otherMedia.prefix(12))
                DisclosureGroup(isExpanded: $showOtherMedia) {
                    VStack(alignment: .leading, spacing: 4) {
                        if showAllOtherMedia && r.otherMedia.count > 12 {
                            ScrollView {
                                VStack(alignment: .leading, spacing: 4) {
                                    ForEach(visible) { m in
                                        Text("\(m.relativePath) (\(ByteCountFormatter.string(fromByteCount: Int64(m.size), countStyle: .file)))")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                            .textSelection(.enabled)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .frame(maxHeight: 180)
                        } else {
                            ForEach(visible) { m in
                                Text("\(m.relativePath) (\(ByteCountFormatter.string(fromByteCount: Int64(m.size), countStyle: .file)))")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .textSelection(.enabled)
                            }
                        }
                        if r.otherMedia.count > 12 {
                            Button(showAllOtherMedia ? "Show Fewer" : "Show All \(r.otherMedia.count.formatted()) Files") {
                                showAllOtherMedia.toggle()
                            }
                            .buttonStyle(.plain)
                            .font(.caption2)
                            .foregroundStyle(Color.accentColor)
                        }
                        HStack(spacing: 6) {
                            Button("Reveal in Finder") {
                                let urls: [URL]
                                if r.otherMedia.count <= 50 {
                                    urls = r.otherMedia.map(\.url)
                                } else {
                                    let folders = Array(Set(r.otherMedia.map { $0.url.deletingLastPathComponent() }))
                                        .sorted { $0.path < $1.path }
                                    urls = folders.isEmpty ? [card.ref.volumeURL] : folders
                                }
                                NSWorkspace.shared.activateFileViewerSelecting(urls)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            if !unacked.isEmpty {
                                let label = unacked.count == 1
                                    ? "Mark Reviewed"
                                    : "Mark All \(unacked.count.formatted()) Reviewed"
                                Button(label) { model.acknowledgeMedia(r.otherMedia, on: card) }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                    .disabled(!model.isStoreAvailable)
                            }
                        }
                        .padding(.top, 2)
                    }
                    .padding(.top, 2)
                } label: {
                    Text("Other Media · \(mediaExtensionSummary(r.otherMedia))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    // MARK: Actions

    @ViewBuilder private func actions(_ r: CardReport) -> some View {
        let repair = r.count(.repair)
        let missing = r.items(.missing).filter { !model.isResolved($0, .skipped, cardID: card.id) }
        let unverified = r.items.filter { $0.isHashVerifiable && !model.isResolved($0, .verified, cardID: card.id) }
        let deletable = model.deletableItems(card)
        let skipped = model.skippedItems(card)
        let others = model.otherShootItems(card)
        let clearable = deletable.count + skipped.count
        let needsOtherShootConfirm = r.sessionFrameCount > 0
            && !others.isEmpty
            && r.count(.intact) + r.count(.trashed) == 0
            && repair == 0
            && r.count(.missing) == 0
            && others.contains { !model.isResolved($0, .acknowledged, cardID: card.id) }

        let canRemoveOthers = r.sessionFrameCount > 0 && !others.isEmpty && clearable == 0
        let hasAnyAction = repair > 0
            || !missing.isEmpty
            || needsOtherShootConfirm
            || (model.settings.hashVerifyAll && !unverified.isEmpty)
            || (model.settings.allowCardDeletion && (clearable > 0 || canRemoveOthers))

        if hasAnyAction {
            VStack(alignment: .leading, spacing: 6) {
                if needsOtherShootConfirm {
                    Button {
                        model.acknowledge(others, on: card)
                    } label: {
                        Text("Confirm Other Shoot")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .help("Confirm these frames belong to another shoot so this card can be marked Safe to Format.")
                }

                if repair > 0 {
                    Button {
                        model.repairAll(card)
                    } label: {
                        Text("Repair \(Fmt.plural(repair, "Incomplete File"))")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)

                    if model.captureOne.isRunning {
                        Text("Edits and ratings are preserved. Previews refresh when Capture One quits.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                if !missing.isEmpty {
                    Button {
                        model.showMissingReview(for: card)
                    } label: {
                        Text("Review \(Fmt.plural(missing.count, "Missing Frame"))…")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                }

                if model.settings.hashVerifyAll && !unverified.isEmpty {
                    Button {
                        model.verifyAll(card)
                    } label: {
                        Text("Verify \(Fmt.plural(unverified.count, "Frame"))")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                }

                if model.settings.allowCardDeletion && clearable > 0 {
                    Button(role: .destructive) {
                        // Snapshot the exact items shown in the confirmation dialog so live report
                        // updates while the dialog is open can never delete unconfirmed files.
                        pendingClearItems = deletable + skipped
                    } label: {
                        Text("Clear \(Fmt.plural(clearable, "Frame")) from Card…")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .confirmationDialog(
                        "Clear \(Fmt.plural(pendingClearItems?.count ?? clearable, "Frame")) from \(card.ref.name)?",
                        isPresented: Binding(get: { pendingClearItems != nil }, set: { if !$0 { pendingClearItems = nil } }),
                        presenting: pendingClearItems
                    ) { items in
                        Button("Clear Card", role: .destructive) {
                            model.deleteVerified(card, items: items)
                        }
                    } message: { items in
                        let vCount = items.filter { $0.verdict != .missing }.count
                        let sCount = items.filter { $0.verdict == .missing }.count
                        Text(deleteMessage(verified: vCount, skipped: sCount))
                    }
                }

                if model.settings.allowCardDeletion && canRemoveOthers {
                    Button(role: .destructive) {
                        pendingOtherItems = others
                    } label: {
                        Text("Remove \(Fmt.plural(others.count, "File")) from Other Shoots…")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .confirmationDialog(
                        "Remove \(Fmt.plural(pendingOtherItems?.count ?? others.count, "File")) from Other Shoots?",
                        isPresented: Binding(get: { pendingOtherItems != nil }, set: { if !$0 { pendingOtherItems = nil } }),
                        presenting: pendingOtherItems
                    ) { items in
                        Button("Remove Permanently", role: .destructive) {
                            model.deleteOtherShoots(card, items: items)
                        }
                    } message: { _ in
                        Text("These files are outside this project's shoot days and cannot be verified. Make sure they are backed up elsewhere before continuing.")
                    }
                }
            }
            .disabled(!model.isStoreAvailable)
        }
    }

    private func deleteMessage(verified: Int, skipped: Int) -> String {
        var message = model.settings.hashBeforeDelete
            ? "Each session copy is verified byte-for-byte before its card file is removed. Any file that does not match stays on the card."
            : "Each session copy is rechecked before its card file is removed. Any unverified file stays on the card."
        if skipped > 0 {
            let verb = skipped == 1 ? "exists" : "exist"
            message += "\n\n\(Fmt.plural(skipped, "skipped frame")) \(verb) only on this card and will be permanently deleted."
        }
        return message
    }

    // MARK: Format Gate

    private func gateView(_ gate: FormatGate) -> some View {
        Group {
            if gate.isSafe {
                Label("Safe to Format", systemImage: "checkmark.circle.fill")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.green)
            } else {
                VStack(alignment: .leading, spacing: 3) {
                    Label("Not Ready to Format", systemImage: "exclamationmark.circle.fill")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.orange)
                    ForEach(gate.blockers, id: \.self) { blocker in
                        Text(blocker)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.leading, 22)
                    }
                }
            }
        }
    }
}
