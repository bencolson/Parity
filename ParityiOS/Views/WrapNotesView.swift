import ParityCompanionProtocol
import SwiftUI
import UIKit

/// The same text as Copy Wrap Notes on the Mac, with Copy and Share.
struct WrapNotesView: View {
    @Environment(CompanionStore.self) private var store
    var mac: PairedMac
    var snapshot: CompanionSnapshot
    @State private var copied = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Wrap notes")
                        .font(.inter(30, .medium)).tracking(-0.9).foregroundStyle(Theme.text)
                    Readout(parts: [mac.name, "Updated " + Format.time(snapshot.generatedAt)])
                }

                HStack(spacing: 10) {
                    Button {
                        UIPasteboard.general.string = snapshot.wrapNotes
                        withAnimation { copied = true }
                    } label: {
                        Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                    }
                    .buttonStyle(.primaryPill)
                    .disabled(snapshot.wrapNotes == nil)

                    if let notes = snapshot.wrapNotes {
                        ShareLink(item: notes, subject: Text(snapshot.session?.name ?? "Wrap notes")) {
                            Label("Share", systemImage: "square.and.arrow.up")
                        }
                        .buttonStyle(.pill)
                    }
                }

                Panel {
                    Text(snapshot.wrapNotes ?? "No wrap notes yet.")
                        .font(.readout(12))
                        .foregroundStyle(Theme.text)
                        .lineSpacing(3)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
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
