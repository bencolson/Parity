import SwiftUI
import AppKit
import ParityCore

/// Popover listing the files a backup couldn't copy and why.
struct BackupIssueList: View {
    @Environment(AppModel.self) private var model
    let issues: [BackupIssue]

    /// More than this is one underlying problem repeated; the log has the rest.
    private static let limit = 100

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(Fmt.plural(issues.count, "Backup Error"))
                .font(.headline)
                .padding(12)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(Array(issues.prefix(Self.limit).enumerated()), id: \.offset) { index, issue in
                        if index > 0 { Divider() }
                        BackupIssueRow(issue: issue)
                    }
                    if issues.count > Self.limit {
                        Text("And \((issues.count - Self.limit).formatted()) more in the log.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(12)
            }
            .frame(maxHeight: 360)
            .fixedSize(horizontal: false, vertical: true)
            Divider()
            HStack {
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(BackupIssue.text(issues), forType: .string)
                }
                Spacer()
                Button("Show Today's Log") { model.showTodaysLog() }
            }
            .controlSize(.small)
            .padding(12)
        }
        .frame(width: 380)
    }
}

struct BackupIssueRow: View {
    let issue: BackupIssue

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline) {
                if let file = issue.file {
                    Text(file)
                        .font(.callout.weight(.semibold))
                        .lineLimit(2)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 8)
                Label(issue.volumeName, systemImage: "externaldrive.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let folder = issue.folder {
                Text(folder)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Text(issue.reason)
                .font(.caption)
                .fixedSize(horizontal: false, vertical: true)
        }
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

#if DEBUG
#Preview("Backup errors") {
    BackupIssueList(issues: [
        BackupIssue(volumeName: "Cart_B", error: "Capture/Selects/A_0412.CR3: The drive was disconnected."),
        BackupIssue(volumeName: "Cart_B", error: "Capture/Selects/A_0413.CR3: The drive was disconnected."),
        BackupIssue(volumeName: "Shuttle", error: "Not enough space on the drive."),
    ])
    .environment(AppModel.preview())
    .frame(width: 360)
    .padding()
}
#endif
