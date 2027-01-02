import AppKit
import SwiftUI
import ParityCore

/// Dedicated resizable window showing an inspectable dry-run table of every operation in a `BackupSyncPlan`
/// before committing changes to a backup destination.
struct TrialSyncView: View {
    @Environment(AppModel.self) private var model
    var onClose: (() -> Void)?

    enum Filter: String, CaseIterable, Identifiable {
        case all = "All"
        case copies = "Copies"
        case overwrites = "Overwrites"
        case moves = "Moves"
        case archives = "Archives"
        case skipped = "Skipped"
        var id: String { rawValue }
    }

    struct OperationRow: Identifiable, Hashable {
        enum Kind: Hashable {
            case copy
            case overwrite
            case move(caseOnly: Bool)
            case archive(delete: Bool, backupOnly: Bool)
            case deferredForRegularBackup(BackupSyncPlan.DeferredClientChange.Kind)
            case skipped(BackupSyncPlan.SkipReason)
        }

        let id: String
        let kind: Kind
        let filter: Filter
        let displayPath: String
        let detail: String?
        let size: UInt64?
        let bytesRemaining: UInt64?
        let sourceURL: URL?
        let destinationURL: URL?

        var sortOrder: Int {
            switch kind {
            case .archive(_, let backupOnly): return backupOnly ? 0 : 1
            case .deferredForRegularBackup: return 2
            case .overwrite: return 3
            case .move: return 4
            case .copy: return 5
            case .skipped: return 6
            }
        }
    }

    @State private var selectedFilter: Filter = .all
    @State private var searchText = ""
    @State private var selectedRowID: String?
    @State private var confirmDestructivePlan: BackupSyncPlan?

    private var destinations: [BackupDestination] {
        model.activeSyncDestinations
    }

    private var selectedDestinationID: String? {
        if let id = model.trialSyncDestinationID,
           destinations.contains(where: { $0.id == id }) || model.pendingBackupPlans[id] != nil {
            return id
        }
        if let held = model.heldBackupPlans.first {
            return held.destination.id
        }
        return destinations.first?.id ?? model.pendingBackupPlans.keys.sorted().first
    }

    private var activePlan: BackupSyncPlan? {
        guard let id = selectedDestinationID else { return nil }
        return model.pendingBackupPlans[id]
    }

    private var allRows: [OperationRow] {
        guard let plan = activePlan else { return [] }
        return Self.buildRows(from: plan)
    }

    private var filteredRows: [OperationRow] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return allRows.filter { row in
            if selectedFilter != .all && row.filter != selectedFilter { return false }
            if query.isEmpty { return true }
            if row.displayPath.lowercased().contains(query) { return true }
            if let detail = row.detail, detail.lowercased().contains(query) { return true }
            return false
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if model.isPlanningTrialSync && activePlan == nil {
                VStack(spacing: 12) {
                    ProgressView()
                    Text("Calculating Trial Sync plan…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let plan = activePlan {
                summaryHeader(plan)
                Divider()
                filterBar(plan)
                Divider()
                operationsTable(plan)
                Divider()
                footer(plan)
            } else {
                ContentUnavailableView(
                    "No Sync Plan Available",
                    systemImage: "externaldrive.badge.checkmark",
                    description: Text("Enable Sync mode on a connected backup destination and refresh to inspect pending operations.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(minWidth: 680, minHeight: 440)
        .navigationTitle("Trial Sync")
        .navigationSubtitle(activePlan.map { "\($0.destination.volumeName) · \($0.summaryLine)" } ?? "")
        .toolbar {
            ToolbarItemGroup {
                if destinations.count > 1 {
                    Picker("Destination", selection: Binding(
                        get: { selectedDestinationID ?? "" },
                        set: { model.trialSyncDestinationID = $0 }
                    )) {
                        ForEach(destinations) { dest in
                            Text(dest.volumeName).tag(dest.id)
                        }
                    }
                    .pickerStyle(.menu)
                    .frame(minWidth: 140)
                }
                Button {
                    Task { await model.refreshTrialSyncPlans() }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .disabled(model.isPlanningTrialSync || model.isSyncingBackups)
            }
        }
        .confirmationDialog(
            confirmDialogTitle(confirmDestructivePlan),
            isPresented: Binding(get: { confirmDestructivePlan != nil }, set: { if !$0 { confirmDestructivePlan = nil } }),
            presenting: confirmDestructivePlan
        ) { plan in
            Button(plan.policy.archiveRemovedFiles ? "Run Sync & Archive" : "Run Sync & Delete", role: .destructive) {
                executeReviewedPlan(plan)
            }
        } message: { plan in
            Text(confirmDialogMessage(plan))
        }
        .onAppear {
            if activePlan == nil && !model.isPlanningTrialSync {
                Task { await model.refreshTrialSyncPlans() }
            }
        }
        .onChange(of: selectedDestinationID) {
            selectedFilter = .all
            selectedRowID = nil
        }
    }

    // MARK: Summary Header

    private func summaryHeader(_ plan: BackupSyncPlan) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                if plan.destination.isClientDrive {
                    ClientDriveGiftIcon(active: true)
                } else {
                    Image(systemName: "externaldrive.fill")
                        .foregroundStyle(plan.preflightIssue != nil || plan.requiresBackupOnlyConfirmation ? Color.red : plan.requiresConfirmation ? Color.orange : Color.accentColor)
                }
                Text(plan.destination.volumeName)
                    .font(.headline)
                if plan.destination.isClientDrive {
                    Text("Client Drive")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Color.pink)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.pink.opacity(0.14), in: Capsule())
                }
                Text(plan.volumeProfile.filesystemType.uppercased())
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.quaternary, in: Capsule())
                Spacer()
                Text("Planned \(Fmt.time.string(from: plan.plannedAt))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                Button("Reveal Backup") {
                    NSWorkspace.shared.activateFileViewerSelecting([plan.backupRoot])
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            Text(plan.backupRoot.path)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)

            // Metric strip
            HStack(spacing: 14) {
                let newCopies = plan.copies.filter { !$0.isOverwrite }.count
                let overwrites = plan.copies.filter(\.isOverwrite).count
                let nonDBOverwrites = plan.nonDatabaseOverwrites.count
                metricLabel("Copy", value: newCopies.formatted(), detail: plan.totalBytesToCopy > 0 ? Fmt.bytes(plan.totalBytesToCopy) : nil)
                metricLabel("Overwrite", value: overwrites.formatted(), tint: nonDBOverwrites >= plan.policy.substantialOverwriteMinCount && plan.policy.substantialOverwriteMinCount > 0 ? .orange : .primary)
                metricLabel("Move", value: plan.moves.count.formatted(), tint: plan.moves.count >= plan.policy.substantialMoveMinCount && plan.policy.substantialMoveMinCount > 0 ? .orange : .primary)
                metricLabel(
                    plan.policy.archiveRemovedFiles ? "Archive" : "Delete",
                    value: plan.archives.count.formatted(),
                    detail: plan.totalBytesToArchive > 0 ? Fmt.bytes(plan.totalBytesToArchive) : nil,
                    tint: !plan.archives.isEmpty ? (plan.requiresBackupOnlyConfirmation ? .red : .orange) : .primary
                )
                if !plan.skipped.isEmpty {
                    metricLabel("Skipped", value: plan.skipped.count.formatted(), tint: .secondary)
                }
                Spacer()
                if let avail = plan.availableDestinationBytes {
                    VStack(alignment: .trailing, spacing: 1) {
                        Text("Free Space")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Text(Fmt.bytes(avail))
                            .font(.callout.weight(.medium))
                            .monospacedDigit()
                    }
                }
            }

            // Preflight error banner
            if let issue = plan.preflightIssue {
                calloutBanner(symbol: "xmark.octagon.fill", tint: .red, text: issue.message)
            }

            // Client-drive changes waiting on regular backup
            if !plan.deferredForRegularBackup.isEmpty {
                let waiting = plan.waitingOnRegularBackups.isEmpty
                    ? "the regular backup"
                    : plan.waitingOnRegularBackups.joined(separator: ", ")
                let count = plan.deferredForRegularBackup.count
                calloutBanner(
                    symbol: "clock.badge.exclamationmark",
                    tint: .orange,
                    text: "Waiting on \(waiting) to catch up before removing or replacing \(count.formatted()) \(count == 1 ? "file" : "files") on this client drive. New files will still copy."
                )
            }

            // Hold reasons (backup-only, bulk removal, substantial changes)
            if !plan.holdReasons.isEmpty {
                let isCritical = plan.requiresBackupOnlyConfirmation
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(plan.holdReasons.enumerated()), id: \.offset) { _, reason in
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: isCritical ? "exclamationmark.triangle.fill" : "exclamationmark.circle.fill")
                                .foregroundStyle(isCritical ? Color.red : Color.orange)
                            Text(reason.description(archiveRemovedFiles: plan.policy.archiveRemovedFiles))
                                .font(.callout)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 0)
                        }
                    }
                    if plan.requiresBackupOnlyConfirmation {
                        HStack(spacing: 8) {
                            Button(model.isRecoveringBackupCaptures ? "Copying to Master…" : "Copy Backup-Only to Master") {
                                model.recoverBackupOnlyCaptures(for: plan.destination.id)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(model.isRecoveringBackupCaptures || model.isSyncingBackups)

                            Button("Reveal Backup-Only Files") {
                                model.revealBackupOnlyCaptures(for: plan.destination.id)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                        .padding(.top, 2)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background((isCritical ? Color.red : Color.orange).opacity(0.10), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder((isCritical ? Color.red : Color.orange).opacity(0.30), lineWidth: 0.75)
                )
            }

            // Preflight warnings
            ForEach(plan.preflightWarnings, id: \.self) { warning in
                calloutBanner(symbol: "info.circle.fill", tint: .orange, text: warning)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func metricLabel(_ title: String, value: String, detail: String? = nil, tint: Color = .primary) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(value)
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(tint)
                    .monospacedDigit()
                if let detail {
                    Text("(\(detail))")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
        }
    }

    private func calloutBanner(symbol: String, tint: Color, text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: symbol)
                .foregroundStyle(tint)
            Text(text)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(0.09), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(tint.opacity(0.25), lineWidth: 0.5)
        )
    }

    // MARK: Filter Bar & Search

    private func filterBar(_ plan: BackupSyncPlan) -> some View {
        HStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(Filter.allCases) { filter in
                        let count = countFor(filter, in: plan)
                        let active = selectedFilter == filter
                        Button {
                            selectedFilter = filter
                        } label: {
                            HStack(spacing: 4) {
                                Text(labelFor(filter, archiveMode: plan.policy.archiveRemovedFiles))
                                Text(count.formatted())
                                    .font(.caption2)
                                    .foregroundStyle(active ? Color.white.opacity(0.85) : Color.secondary)
                                    .monospacedDigit()
                            }
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(
                                active ? Color.accentColor : Color.secondary.opacity(0.12),
                                in: Capsule()
                            )
                            .foregroundStyle(active ? Color.white : Color.primary)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            Spacer(minLength: 8)

            HStack(spacing: 5) {
                Image(systemName: "magnifyingglass")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("Filter paths…", text: $searchText)
                    .textFieldStyle(.plain)
                    .font(.callout)
                    .frame(width: 190)
                if !searchText.isEmpty {
                    Button {
                        searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    private func labelFor(_ filter: Filter, archiveMode: Bool) -> String {
        if filter == .archives { return archiveMode ? "Archives" : "Deletes" }
        return filter.rawValue
    }

    private func countFor(_ filter: Filter, in plan: BackupSyncPlan) -> Int {
        switch filter {
        case .all:
            return plan.copies.count + plan.moves.count + plan.archives.count + plan.skipped.count + plan.deferredForRegularBackup.count
        case .copies:
            return plan.copies.filter { !$0.isOverwrite }.count
        case .overwrites:
            return plan.copies.filter(\.isOverwrite).count
        case .moves:
            return plan.moves.count
        case .archives:
            return plan.archives.count
        case .skipped:
            return plan.skipped.count + plan.deferredForRegularBackup.count
        }
    }

    // MARK: Operations Table

    @ViewBuilder
    private func operationsTable(_ plan: BackupSyncPlan) -> some View {
        if allRows.isEmpty {
            ContentUnavailableView(
                plan.preflightIssue != nil ? "Unable to Plan Operations" : "Backup Is Up to Date",
                systemImage: plan.preflightIssue != nil ? "exclamationmark.triangle" : "checkmark.circle",
                description: Text(plan.preflightIssue?.message ?? "No files need to be copied, moved, or archived on \(plan.destination.volumeName).")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if filteredRows.isEmpty {
            ContentUnavailableView(
                "No Matching Operations",
                systemImage: "line.3.horizontal.decrease.circle",
                description: Text("Try clearing the search query or selecting a different action filter.")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            Table(filteredRows, selection: $selectedRowID) {
                TableColumn("Action") { row in
                    actionBadge(row.kind)
                }
                .width(min: 115, ideal: 135, max: 165)

                TableColumn("Path") { row in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(row.displayPath)
                            .font(.callout)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if let detail = row.detail {
                            Text(detail)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    .padding(.vertical, 2)
                }

                TableColumn("Size") { row in
                    sizeCell(row)
                }
                .width(min: 100, ideal: 145, max: 190)
            }
            .contextMenu(forSelectionType: String.self) { ids in
                if let id = ids.first, let row = filteredRows.first(where: { $0.id == id }) {
                    if let src = row.sourceURL, FileManager.default.fileExists(atPath: src.path) {
                        Button("Reveal Master File in Finder") {
                            NSWorkspace.shared.activateFileViewerSelecting([src])
                        }
                    }
                    if let dst = row.destinationURL, FileManager.default.fileExists(atPath: dst.path) {
                        Button("Reveal Backup File in Finder") {
                            NSWorkspace.shared.activateFileViewerSelecting([dst])
                        }
                    }
                }
            }
        }
    }

    private func actionBadge(_ kind: OperationRow.Kind) -> some View {
        let (label, symbol, color): (String, String, Color) = {
            switch kind {
            case .copy:
                return ("Copy", "plus.circle.fill", .blue)
            case .overwrite:
                return ("Overwrite", "arrow.triangle.2.circlepath.circle.fill", .orange)
            case .move(let caseOnly):
                return (caseOnly ? "Case Rename" : "Move / Rename", "arrow.right.circle.fill", .teal)
            case .archive(let delete, let backupOnly):
                if backupOnly {
                    return ("Backup-Only CR3", "exclamationmark.triangle.fill", .red)
                }
                return (delete ? "Delete" : "Archive", delete ? "trash.fill" : "archivebox.fill", .orange)
            case .deferredForRegularBackup(let kind):
                return (kind == .removal ? "Waiting (Delete)" : "Waiting (Replace)", "clock.fill", .orange)
            case .skipped:
                return ("Skipped", "minus.circle.fill", .secondary)
            }
        }()

        return HStack(spacing: 5) {
            Image(systemName: symbol)
                .font(.caption)
                .foregroundStyle(color)
            Text(label)
                .font(.caption.weight(.medium))
                .foregroundStyle(color)
                .lineLimit(1)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(color.opacity(0.12), in: Capsule())
    }

    @ViewBuilder
    private func sizeCell(_ row: OperationRow) -> some View {
        HStack {
            Spacer(minLength: 0)
            if let size = row.size {
                if let rem = row.bytesRemaining, rem < size {
                    VStack(alignment: .trailing, spacing: 1) {
                        Text(Fmt.bytes(size))
                            .font(.callout)
                            .monospacedDigit()
                        Text("\(Fmt.bytes(rem)) left")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                } else {
                    Text(Fmt.bytes(size))
                        .font(.callout)
                        .monospacedDigit()
                }
            } else {
                Text("—")
                    .font(.callout)
                    .foregroundStyle(.tertiary)
            }
        }
    }

    // MARK: Footer

    private func footer(_ plan: BackupSyncPlan) -> some View {
        HStack(spacing: 10) {
            if allRows.isEmpty {
                Text(plan.staleTempFiles.isEmpty ? "No pending changes." : "\(Fmt.plural(plan.staleTempFiles.count, "stale temp file")) to clean up.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if filteredRows.count == allRows.count {
                Text("\(Fmt.plural(allRows.count, "operation")) planned")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            } else {
                Text("Showing \(filteredRows.count.formatted()) of \(allRows.count.formatted()) operations")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }

            Spacer()

            Button("Cancel") {
                onClose?()
            }
            .keyboardShortcut(.cancelAction)

            let canRun = plan.preflightIssue == nil && plan.hasWork && !model.isSyncingBackups && !model.isVerifyingBackups && !model.isRecoveringBackupCaptures
            Button(runButtonTitle(plan)) {
                if requiresDestructiveConfirmation(plan) {
                    confirmDestructivePlan = plan
                } else {
                    executeReviewedPlan(plan)
                }
            }
            .buttonStyle(.borderedProminent)
            .tint(plan.requiresBackupOnlyConfirmation ? .red : .accentColor)
            .disabled(!canRun)
            .keyboardShortcut(.defaultAction)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private func requiresDestructiveConfirmation(_ plan: BackupSyncPlan) -> Bool {
        if plan.requiresBackupOnlyConfirmation || plan.requiresBulkRemovalConfirmation {
            return true
        }
        return plan.holdReasons.contains {
            if case .substantialArchives = $0 { return true }
            return false
        }
    }

    private func runButtonTitle(_ plan: BackupSyncPlan) -> String {
        if model.isSyncingBackups { return "Syncing…" }
        if plan.requiresConfirmation { return "Approve & Run Sync" }
        return "Run Sync"
    }

    private func executeReviewedPlan(_ plan: BackupSyncPlan) {
        let approval = BackupSyncApproval(plan: plan)
        model.syncReviewedPlan(plan, approval: approval)
        onClose?()
    }

    private func confirmDialogTitle(_ plan: BackupSyncPlan?) -> String {
        guard let plan else { return "Confirm Sync?" }
        if plan.requiresBackupOnlyConfirmation {
            let verb = plan.policy.archiveRemovedFiles ? "Archive" : "Delete"
            return "\(verb) Backup-Only Captures on \(plan.destination.volumeName)?"
        }
        if plan.requiresBulkRemovalConfirmation {
            return "Confirm Bulk Removal on \(plan.destination.volumeName)?"
        }
        return plan.policy.archiveRemovedFiles
            ? "Confirm Archiving on \(plan.destination.volumeName)?"
            : "Confirm Permanent Deletion on \(plan.destination.volumeName)?"
    }

    private func confirmDialogMessage(_ plan: BackupSyncPlan) -> String {
        let verb = plan.policy.archiveRemovedFiles ? "move into _Parity" : "permanently delete"
        if plan.requiresBackupOnlyConfirmation {
            let n = plan.backupOnlyCaptureArchives.count
            return "\(Fmt.plural(n, "camera capture")) on \(plan.destination.volumeName) \(n == 1 ? "has" : "have") no copy in the master session. Proceeding will \(verb) \(n == 1 ? "it" : "them") along with the rest of the reviewed sync plan."
        }
        return "Proceeding will \(verb) \(Fmt.plural(plan.archives.count, "file")) on \(plan.destination.volumeName) along with the rest of the reviewed sync plan."
    }

    // MARK: Plan -> Table Rows

    static func buildRows(from plan: BackupSyncPlan) -> [OperationRow] {
        var rows: [OperationRow] = []
        rows.reserveCapacity(plan.copies.count + plan.moves.count + plan.archives.count + plan.skipped.count)

        for item in plan.archives {
            rows.append(OperationRow(
                id: "archive|\(item.relativePath)",
                kind: .archive(delete: !plan.policy.archiveRemovedFiles, backupOnly: item.isBackupOnlyCapture),
                filter: .archives,
                displayPath: item.archiveRelativePath,
                detail: item.isBackupOnlyCapture
                    ? "Camera capture present only on backup (missing from master)"
                    : (plan.policy.archiveRemovedFiles ? "Moves to _Parity archive" : "Permanently deleted from backup"),
                size: item.size,
                bytesRemaining: nil,
                sourceURL: nil,
                destinationURL: item.destinationURL
            ))
        }

        for item in plan.copies {
            let detail: String? = {
                if item.bytesRemaining < item.sourceSize {
                    return "Resuming from existing checkpoint"
                }
                if item.isSQLiteSessionDB {
                    return "Capture One session database (verified with PRAGMA quick_check)"
                }
                if item.isOverwrite && plan.policy.archiveReplacedFiles {
                    return "Previous version archived to _Parity before replacing"
                }
                return nil
            }()
            rows.append(OperationRow(
                id: "copy|\(item.relativePath)",
                kind: item.isOverwrite ? .overwrite : .copy,
                filter: item.isOverwrite ? .overwrites : .copies,
                displayPath: item.relativePath,
                detail: detail,
                size: item.sourceSize,
                bytesRemaining: item.bytesRemaining,
                sourceURL: item.sourceURL,
                destinationURL: item.destinationURL
            ))
        }

        for item in plan.moves {
            rows.append(OperationRow(
                id: "move|\(item.fromRelativePath)|\(item.toRelativePath)",
                kind: .move(caseOnly: item.isCaseOnlyRename),
                filter: .moves,
                displayPath: "\(item.fromRelativePath) → \(item.toRelativePath)",
                detail: item.isCaseOnlyRename ? "Case-only rename on backup" : "Moved in place without re-copying",
                size: item.size,
                bytesRemaining: nil,
                sourceURL: item.sourceURL,
                destinationURL: item.fromDestinationURL
            ))
        }

        for item in plan.deferredForRegularBackup {
            let waiting = plan.waitingOnRegularBackups.isEmpty
                ? "regular backup"
                : plan.waitingOnRegularBackups.joined(separator: ", ")
            rows.append(OperationRow(
                id: "deferred|\(item.relativePath)|\(item.kind.rawValue)",
                kind: .deferredForRegularBackup(item.kind),
                filter: .skipped,
                displayPath: item.relativePath,
                detail: "Waiting for \(waiting) to record a verified copy before \(item.kind == .removal ? "removing" : "replacing")",
                size: item.size,
                bytesRemaining: nil,
                sourceURL: nil,
                destinationURL: plan.backupRoot.appendingPathComponent(item.relativePath)
            ))
        }

        for item in plan.skipped {
            rows.append(OperationRow(
                id: "skip|\(item.relativePath)|\(item.reason.rawValue)",
                kind: .skipped(item.reason),
                filter: .skipped,
                displayPath: item.relativePath,
                detail: skipReasonLabel(item.reason),
                size: nil,
                bytesRemaining: nil,
                sourceURL: plan.primaryRoot.appendingPathComponent(item.relativePath),
                destinationURL: nil
            ))
        }

        return rows.sorted { a, b in
            if a.sortOrder != b.sortOrder { return a.sortOrder < b.sortOrder }
            return a.displayPath.localizedStandardCompare(b.displayPath) == .orderedAscending
        }
    }

    private static func skipReasonLabel(_ reason: BackupSyncPlan.SkipReason) -> String {
        switch reason {
        case .proxyStub: return "Incomplete Capture One proxy stub"
        case .damagedCR3: return "Damaged or truncated CR3 file"
        case .offlinePlaceholder: return "Online-only cloud placeholder"
        case .settling: return "Recently modified (waiting to settle)"
        case .symlink: return "Symbolic link (not followed)"
        case .incompatiblePath: return "Filename or size not supported on backup drive"
        case .insufficientSpace: return "Didn't fit in available drive space"
        }
    }
}

#if DEBUG
#Preview("Trial Sync") {
    TrialSyncView()
        .environment(AppModel.preview())
        .frame(width: 720, height: 520)
}
#endif
