import SwiftUI
import AppKit
import ParityCore

/// Popover explaining why card frames aren't in the session: file names, locations, neighbours, likely cause.
struct FrameDiagnosisList: View {
    @Environment(AppModel.self) private var model
    let title: String
    let items: [CardItem]

    var body: some View {
        let diagnoses = diagnose()
        VStack(alignment: .leading, spacing: 0) {
            Text(title)
                .font(.headline)
                .padding(12)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(Array(diagnoses.enumerated()), id: \.offset) { index, d in
                        if index > 0 { Divider() }
                        FrameDiagnosisRow(diagnosis: d)
                    }
                }
                .padding(12)
            }
            .frame(maxHeight: 460)
        }
        .frame(width: 400)
    }

    private func diagnose() -> [FrameDiagnosis] {
        guard let project = model.project else { return [] }
        return items
            .sorted { ($0.realTime ?? .distantPast) < ($1.realTime ?? .distantPast) }
            .map { FrameDiagnostics.diagnose($0, project: project, preferNeighborFolder: model.settings.recoverToNeighborFolder) }
    }
}

private struct FrameDiagnosisRow: View {
    let diagnosis: FrameDiagnosis

    var body: some View {
        let d = diagnosis
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(d.cardFile.lastPathComponent)
                    .font(.callout.weight(.semibold))
                    .textSelection(.enabled)
                Spacer()
                Button("Show on Card") { reveal([d.cardFile]) }
                    .buttonStyle(.link)
                    .font(.caption)
            }

            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 3) {
                fact("Card path", d.cardPath)
                fact("Camera", d.bodyLabel + (d.fileNumber.map { " · file no. \($0)" } ?? ""))
                if let t = d.realTime {
                    fact("Captured", "\(Fmt.day.string(from: t)), \(Fmt.seconds.string(from: t))")
                }
                if let cam = d.cameraClock {
                    fact("Camera clock", "\(cam) (\(Fmt.clockOffset(d.clockOffset)), corrected)")
                }
                fact("Size", ByteCountFormatter.string(fromByteCount: Int64(d.size), countStyle: .file))
                if let to = d.recoverTo { fact("Recover to", to) }
            }
            .font(.caption)

            if !d.findings.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(d.findings, id: \.self) { f in
                        Label {
                            Text(f).fixedSize(horizontal: false, vertical: true)
                        } icon: {
                            Image(systemName: "info.circle").foregroundStyle(.secondary)
                        }
                    }
                }
                .font(.caption)
            }

            if d.before != nil || d.after != nil || !d.sameName.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("In the session")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    if let b = d.before { neighbour("Before", b) }
                    if let a = d.after { neighbour("After", a) }
                    ForEach(d.sameName, id: \.url) { neighbour("Same name", $0) }
                }
            }
        }
    }

    @ViewBuilder
    private func fact(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary).gridColumnAlignment(.trailing)
            Text(value).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func neighbour(_ label: String, _ f: FrameDiagnosis.SessionFrame) -> some View {
        Button {
            reveal([f.url])
        } label: {
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    Text(label).foregroundStyle(.secondary)
                    if let t = f.realTime { Text(Fmt.seconds.string(from: t)).foregroundStyle(.secondary).monospacedDigit() }
                    if f.inTrash { Text("· in Trash").foregroundStyle(.secondary) }
                    Image(systemName: "arrow.right.circle").foregroundStyle(.tint)
                }
                Text(f.location)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .multilineTextAlignment(.leading)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .font(.caption)
        .help("Show in Finder")
    }
}

@MainActor
func reveal(_ urls: [URL]) {
    let existing = urls.filter { FileManager.default.fileExists(atPath: $0.path) }
    if existing.isEmpty, let folder = urls.first?.deletingLastPathComponent() {
        NSWorkspace.shared.open(folder)
    } else {
        NSWorkspace.shared.activateFileViewerSelecting(existing)
    }
}
