import ParityCompanionProtocol
import SwiftUI

/// Why a backup stopped, and how to sort it out on the Mac. Decisions like a Safety Hold can't be
/// made from the phone, so this says exactly where to go.
struct BackupIssueSheet: View {
    var backup: CompanionSnapshot.Backup
    var issue: CompanionSnapshot.Issue
    var macName: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    VStack(alignment: .leading, spacing: 10) {
                        Label(issue.title, systemImage: Theme.symbol(backup.health.tone))
                            .font(.inter(15, .medium))
                            .foregroundStyle(Theme.color(backup.health.tone))
                        Text(backup.volumeName)
                            .font(.inter(23, .medium, relativeTo: .title2)).tracking(-0.6)
                            .foregroundStyle(Theme.text)
                        Text(issue.explanation)
                            .font(.inter(16)).foregroundStyle(Theme.textDim)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    if let consequence = issue.consequence {
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: "exclamationmark.circle").foregroundStyle(Theme.warning)
                            Text(consequence).font(.inter(15)).foregroundStyle(Theme.text)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Theme.warning.opacity(0.08), in: RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous)
                            .strokeBorder(Theme.warning.opacity(0.35)))
                    }

                    SectionBlock(title: "Sort it out on \(macName)") {
                        Panel {
                            VStack(alignment: .leading, spacing: 14) {
                                ForEach(Array(issue.stepsOnMac.enumerated()), id: \.offset) { index, step in
                                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                                        Text(String(format: "%02d", index + 1))
                                            .font(.readout(12)).foregroundStyle(Theme.textFaint)
                                        Text(step).font(.inter(15)).foregroundStyle(Theme.text)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                }
                            }
                        }
                        Text("This can only be done on the Mac, so nothing on the backup changes until someone there has looked.")
                            .font(.inter(13)).foregroundStyle(Theme.textFaint)
                    }

                    if !issue.examples.isEmpty {
                        SectionBlock(title: "Files involved", trailing: "\(issue.examples.count) shown") {
                            Panel {
                                VStack(alignment: .leading, spacing: 8) {
                                    ForEach(issue.examples, id: \.self) { path in
                                        Text(path).font(.readout(12)).foregroundStyle(Theme.textDim)
                                            .lineLimit(1).truncationMode(.middle)
                                    }
                                }
                            }
                        }
                    }
                }
                .readableWidth()
                .padding(.horizontal, Theme.gutter)
                .padding(.vertical, 12)
            }
            .screenBackground()
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .presentationBackground(Theme.background)
        .presentationDetents([.medium, .large])
    }
}

#if DEBUG
#Preview("Held for review") {
    let backup = PreviewData.heldBackup
    return BackupIssueSheet(backup: backup, issue: backup.issue!, macName: "Cart A")
        .preferredColorScheme(.dark)
}
#endif
