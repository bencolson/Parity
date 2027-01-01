import ParityCompanionProtocol
import SwiftUI
import UIKit

/// The Mac's wrap report, with Copy and Share.
struct WrapReportView: View {
    @Environment(CompanionStore.self) private var store
    var mac: PairedMac
    var snapshot: CompanionSnapshot
    @State private var copied = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Wrap report")
                        .font(.inter(23, .medium, relativeTo: .title2)).tracking(-0.6).foregroundStyle(Theme.text)
                    Readout(parts: [mac.name, "Updated " + Format.time(snapshot.generatedAt)])
                }

                HStack(spacing: 10) {
                    Button {
                        UIPasteboard.general.string = snapshot.wrapReport
                        withAnimation { copied = true }
                    } label: {
                        Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                    }
                    .buttonStyle(.primaryPill)
                    .disabled(snapshot.wrapReport == nil)

                    if let notes = snapshot.wrapReport {
                        ShareLink(item: notes, subject: Text(snapshot.session?.name ?? "Wrap report")) {
                            Label("Share", systemImage: "square.and.arrow.up")
                        }
                        .buttonStyle(.pill)
                    }
                }

                Panel {
                    Text(snapshot.wrapReport ?? "No wrap report yet.")
                        .font(.readout(12))
                        .foregroundStyle(Theme.text)
                        .lineSpacing(3)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .readableWidth(720)
            .padding(.horizontal, Theme.gutter)
            .padding(.vertical, 8)
        }
        .screenBackground()
        .navigationBarTitleDisplayMode(.inline)
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(2))
            withAnimation { copied = false }
        }
    }
}

#if DEBUG
#Preview("Wrap report") {
    NavigationStack { WrapReportView(mac: PreviewData.cartAMac, snapshot: PreviewData.cartA) }
        .environment(CompanionStore.preview())
        .preferredColorScheme(.dark)
}
#endif
