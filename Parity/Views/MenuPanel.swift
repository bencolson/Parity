import SwiftUI
import ParityCore

private struct ContentHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

struct MenuPanel: View {
    @Environment(AppModel.self) private var model
    /// Render without the scroll container (offscreen snapshots).
    var expanded = false

    /// The whole panel may grow to 60% of the screen before its content scrolls; header and footer
    /// take roughly `chromeHeight` of that.
    private static let maxPanelFraction: CGFloat = 0.6
    private static let chromeHeight: CGFloat = 160
    private var maxContentHeight: CGFloat {
        let screen = NSScreen.main?.visibleFrame.height ?? 900
        return max(screen * Self.maxPanelFraction - Self.chromeHeight, 300)
    }
    @State private var contentHeight: CGFloat = 0
    @State private var skipRequest: CardRequest?
    @State private var showBackupIssues = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if expanded {
                content
            } else if contentHeight > maxContentHeight {
                ScrollView {
                    measuredContent
                }
                .frame(height: maxContentHeight)
            } else {
                measuredContent
            }
            Divider()
            footer
        }
        .frame(width: 360)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var measuredContent: some View {
        content
            .background(
                GeometryReader { proxy in
                    Color.clear.preference(key: ContentHeightKey.self, value: proxy.size.height)
                }
            )
            .onPreferenceChange(ContentHeightKey.self) { height in
                if abs(height - contentHeight) > 1 {
                    contentHeight = height
                }
            }
    }

    // MARK: Header & Footer

    private var header: some View {
        HStack(spacing: 6) {
            VStack(alignment: .leading, spacing: 1) {
                Text("Parity")
                    .font(.headline)
                if let session = model.activeSession {
                    Text(session.name)
                        .font(.callout)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(model.sessions.map(\.name).joined(separator: "\n"))
                }
                Text(statusLine)
                    .font(.caption)
                    .foregroundStyle(model.storeError != nil ? .red : .secondary)
                    .monospacedDigit()
                    .lineLimit(1)
            }
            Spacer()
            if model.activeSession != nil {
                Button {
                    model.revealActiveSession()
                } label: {
                    Image(systemName: "folder")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .help("Reveal Session in Finder")
            }
            if model.isScanningProject {
                ProgressView()
                    .controlSize(.small)
                    .frame(width: 22, height: 22)
            } else {
                Button {
                    Task { await model.rescanProject() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .help("Rescan Sessions")
                .keyboardShortcut("r", modifiers: .command)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var statusLine: String {
        if let e = model.storeError { return e }
        guard let p = model.project, !p.sessions.isEmpty else { return "No active session" }
        var parts = [Fmt.plural(p.sessions.count, "session"), Fmt.plural(p.identifiedCount, "frame")]
        let settled = model.settledStubs.count
        let transferring = model.transferringStubs.count
        if settled > 0 {
            parts.insert(Fmt.plural(settled, "incomplete file"), at: 0)
        } else if transferring > 0 {
            parts.append("\(transferring.formatted()) transferring")
        }
        return parts.joined(separator: " · ")
    }

    /// What Copy Wrap Report is waiting for: the checksum comparison when one is running.
    private var wrapNotesProgress: some View {
        VStack(alignment: .leading, spacing: 3) {
            if let p = model.backupVerifyProgress, p.total > 0 {
                ProgressView(value: Double(p.done), total: Double(p.total))
                    .controlSize(.small)
                Text("Comparing checksums on \(p.volumeName) (\(p.done.formatted()) of \(p.total.formatted()))")
            } else {
                Text("Checking backups before copying…")
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .monospacedDigit()
        .padding(.horizontal, 10)
        .padding(.bottom, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .transition(.opacity)
    }

    private var footer: some View {
        VStack(spacing: 1) {
            if let session = model.activeSession {
                MenuFooterRow(title: "Add Backup Destination…") {
                    model.addBackupDestination(for: session)
                }
            }

            MenuFooterRow(
                title: model.isPreparingWrapNotes ? "Preparing Wrap Report…"
                    : model.wrapNotesCopied ? "Wrap Report Copied" : "Copy Wrap Report",
                shortcut: "⇧⌘C",
                isWorking: model.isPreparingWrapNotes,
                isDone: model.wrapNotesCopied
            ) {
                model.copyWrapNotes()
            }
            .keyboardShortcut("c", modifiers: [.command, .shift])
            .disabled(!model.canCopyWrapNotes)
            if model.isPreparingWrapNotes {
                wrapNotesProgress
            }

            MenuFooterRow(
                title: model.wrapReportExported ? "Wrap Report Saved" : "Export Wrap Report…",
                shortcut: "⇧⌘E",
                isDone: model.wrapReportExported
            ) {
                model.exportWrapReport()
            }
            .keyboardShortcut("e", modifiers: [.command, .shift])
            .disabled(!model.canCopyWrapNotes || model.isPreparingWrapNotes)

            Divider()
                .padding(.vertical, 3)

            MenuFooterRow(title: "Settings…", shortcut: "⌘,") {
                model.showSettings()
            }
            .keyboardShortcut(",", modifiers: .command)

            MenuFooterRow(title: "Reset Parity…") {
                model.confirmAndReset()
            }
            .help("Forget all backup destinations and followed sessions. Nothing on disk is deleted.")

            MenuFooterRow(title: "Quit Parity", shortcut: "⌘Q") {
                NSApp.terminate(nil)
            }
            .keyboardShortcut("q", modifiers: .command)
        }
        .padding(5)
    }

    // MARK: Content

    private var content: some View {
        VStack(alignment: .leading, spacing: 14) {
            if model.sessions.isEmpty { emptyState }
            notices
            if !model.settledStubs.isEmpty { ProxyList(stubs: model.settledStubs) }
            if model.settings.detectDroppedFrames && !model.gaps.isEmpty { droppedFramesSection }
            if !model.cards.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    SectionHeader(title: model.cards.count == 1 ? "Card" : "Cards")
                    ForEach(model.cards) { CardPanel(card: $0) }
                }
            }
            if !model.backupStatuses.isEmpty { backupsSection }
            if !model.requests.isEmpty && !model.sessions.isEmpty { requestList }
            if !model.days.isEmpty { timelineSection }
        }
        .padding(14)
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("No Session Open")
                .font(.subheadline.weight(.semibold))
            Text("Open a session in Capture One, or add a project folder.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button("Add Folder…") { model.addProjectRoot() }
                .buttonStyle(.bordered)
                .controlSize(.small)
        }
        .popoverGroup(padding: 12)
    }

    @ViewBuilder private var notices: some View {
        if let err = model.storeError {
            NoticeRow(
                symbol: "exclamationmark.octagon.fill",
                tint: .red,
                text: "Parity’s local index database couldn’t be opened (\(err)). Card repair, recovery, and backup actions are disabled until this is resolved."
            ) {
                HStack(spacing: 6) {
                    Button("Retry") {
                        model.retryOpenStore()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    Button("Reveal Support Folder") {
                        model.revealSupportFolder()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
        }
        if let wrong = model.wrongSessionAlert {
            NoticeRow(
                symbol: "exclamationmark.octagon.fill",
                tint: .red,
                text: wrongSessionText(wrong)
            ) {
                HStack(spacing: 6) {
                    if let master = wrong.expectedMaster {
                        Button("Open Master") {
                            model.openMasterSession(master)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        Button("Reveal Master") {
                            let target = BackupSessionGuard.sessionDatabaseURL(in: master.url) ?? master.url
                            NSWorkspace.shared.activateFileViewerSelecting([target])
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    } else {
                        Button("Reveal Opened") {
                            NSWorkspace.shared.activateFileViewerSelecting([wrong.openedSession.url])
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    if wrong.reason == .externalCopyOfMaster {
                        Button("Use as Master") {
                            model.dismissWrongSessionAlert()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }
        }
        ForEach(model.backupOnlyWarnings) { warning in
            let count = warning.captures.count
            NoticeRow(
                symbol: "exclamationmark.triangle.fill",
                tint: .red,
                text: "\(Fmt.plural(count, "frame")) \(count == 1 ? "exists" : "exist") only on \(warning.destination.volumeName) and not in the master session.\(warning.heldPlan != nil ? " Sync is paused until recovered or acknowledged." : "")"
            ) {
                HStack(spacing: 6) {
                    Button(model.isRecoveringBackupCaptures ? "Copying…" : "Copy to Master") {
                        model.recoverBackupOnlyCaptures(for: warning.id)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(model.isRecoveringBackupCaptures || model.isSyncingBackups)
                    Button("Reveal Files") {
                        model.revealBackupOnlyCaptures(for: warning.id)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    if let heldPlan = warning.heldPlan {
                        Button("Trial Sync…") {
                            model.showTrialSync(for: heldPlan.destination.id)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }
        }
        if let primary = model.primarySpaceWarning {
            NoticeRow(
                symbol: "internaldrive.trianglebadge.exclamationmark",
                tint: primary.status.severity == .critical ? .red : .orange,
                text: "\(primary.status.warningText ?? "Low space") on \(primary.volumeName) (active session volume)."
            ) {
                Button("Reveal Session") {
                    model.revealActiveSession()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        if model.settings.followCaptureOne && model.captureOne.automationDenied {
            NoticeRow(
                symbol: "lock.shield",
                tint: .orange,
                text: "Allow Parity to access Capture One in System Settings › Privacy & Security › Automation to follow open sessions automatically."
            ) {
                Button("Open Privacy Settings") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation") {
                        NSWorkspace.shared.open(url)
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        if !model.pendingPurges.isEmpty {
            NoticeRow(
                symbol: "photo.badge.arrow.down",
                tint: .accentColor,
                text: "Previews for \(Fmt.plural(model.pendingPurges.count, "repaired file")) will refresh when Capture One quits."
            ) {
                Button("Copy Filenames") { model.copyPendingFilenames() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
        if model.backupPermissionDenied {
            NoticeRow(
                symbol: "lock.shield",
                tint: .orange,
                text: "Allow Parity to access removable or network volumes in System Settings › Privacy & Security › Files & Folders to continue backups."
            ) {
                Button("Open Privacy Settings") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders") {
                        NSWorkspace.shared.open(url)
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        ForEach(model.confirmationHeldPlans, id: \.destination.id) { plan in
            let summary = plan.holdReasons.first?.description(archiveRemovedFiles: plan.policy.archiveRemovedFiles)
                ?? "Substantial changes require confirmation."
            NoticeRow(
                symbol: "exclamationmark.triangle",
                tint: .orange,
                text: "Sync paused for \(plan.destination.volumeName): \(summary)"
            ) {
                HStack(spacing: 6) {
                    Button("Trial Sync…") {
                        model.showTrialSync(for: plan.destination.id)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    Button("Reveal Backup") {
                        NSWorkspace.shared.activateFileViewerSelecting([plan.destination.backupURL])
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    Button("Dismiss") {
                        model.dismissBulkRemovalHold(for: plan.destination.id)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
        }
        ForEach(model.backupSuggestions) { s in
            NoticeRow(
                symbol: "externaldrive.badge.plus",
                tint: .accentColor,
                text: suggestionText(s)
            ) {
                HStack(spacing: 6) {
                    Button(s.isFreshDrive ? (s.replacesDestinationID != nil ? "Copy Again…" : "Use as Backup…")
                           : s.isNewFolderSuggestion ? "Create Backup" : "Add Backup") { model.acceptBackupSuggestion(s) }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    Button("Dismiss") { model.dismissBackupSuggestion(s) }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
            }
        }
        ForEach(model.clockNotes, id: \.body) { c in
            NoticeRow(
                symbol: "clock.badge.exclamationmark",
                tint: .orange,
                text: "\(c.label) clock is \(Fmt.clockOffset(c.offset)). Adjusted automatically."
            ) {
                Button("Dismiss") { model.dismissClockNote(c) }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("Hide for this session. Shows again if this camera's clock changes.")
            }
        }
        if let offline = model.project?.offline, !offline.isEmpty {
            NoticeRow(
                symbol: "icloud.and.arrow.down",
                tint: .secondary,
                text: "\(Fmt.plural(offline.count, "file")) \(offline.count == 1 ? "is" : "are") stored online only and could not be checked."
            )
        }
    }

    private var droppedFramesSection: some View {
        let totalMissing = model.gaps.reduce(0) { $0 + $1.missingCount }
        let visible = Array(model.gaps.prefix(5))
        return VStack(alignment: .leading, spacing: 6) {
            SectionHeader(title: "Dropped Frames", trailing: Fmt.plural(totalMissing, "frame"))
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(visible.enumerated()), id: \.element.id) { index, g in
                    if index > 0 { Divider().padding(.leading, 32) }
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.circle.fill")
                            .font(.callout)
                            .foregroundStyle(.orange)
                            .symbolRenderingMode(.hierarchical)
                            .frame(width: 16)
                            .padding(.top, 1)
                        VStack(alignment: .leading, spacing: 1) {
                            Text("\(g.label) · \(Fmt.range(g.startTime, g.endTime))")
                                .font(.callout)
                                .monospacedDigit()
                            Text("\(Fmt.plural(g.missingCount, "frame")) missing between \(g.afterName) and \(g.beforeName)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                }
                if model.gaps.count > 5 {
                    Divider().padding(.leading, 32)
                    Text("\(model.gaps.count - 5) more gaps")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 34)
                        .padding(.vertical, 6)
                }
            }
            .popoverGroup(padding: 0)
        }
    }

    /// "Verify Checksums", or "Verify 12 New Frames" once earlier frames are already checksummed.
    private var verifyButtonTitle: String {
        let connected = model.backupStatuses.filter(\.isConnected)
        let pending = connected.reduce(0) { $0 + $1.checksumPendingCount }
        let done = connected.reduce(0) { $0 + $1.checksumCheckedCount }
        return done > 0 && pending > 0 ? "Verify \(Fmt.plural(pending, "New File"))" : "Verify Checksums"
    }

    private var backupsSection: some View {
        let connected = model.backupStatuses.filter(\.isConnected)
        let hasConnected = !connected.isEmpty
        let hasSyncDest = model.activeSyncDestinations.contains { dest in
            connected.contains { $0.destination.id == dest.id }
        }
        // Frames all verified isn't enough: videos and sidecars can still be waiting for a checksum.
        let checked = connected.filter { !$0.isChecking }
        let allHashVerified = !checked.isEmpty && checked.allSatisfy { $0.isHashVerified && $0.checksumPendingCount == 0 }
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text("Backups")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                if let lastBackup = model.lastCompletedBackupAt, hasSyncDest, !model.isSyncingBackups {
                    Text("· \(Fmt.relative(lastBackup))")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
                Spacer()
                if model.isSyncingBackups {
                    Button("Pause") { model.pauseBackupSync() }
                        .buttonStyle(.borderless)
                        .font(.caption)
                        .foregroundStyle(Color.accentColor)
                } else if !model.isVerifyingBackups && model.isStoreAvailable {
                    if hasSyncDest {
                        if model.hasInspectableBackupPlan {
                            Button("Trial Sync…") { model.showTrialSync() }
                                .buttonStyle(.borderless)
                                .font(.caption)
                                .foregroundStyle(Color.accentColor)
                        }
                        Button("Refresh") { Task { await model.previewBackupSync() } }
                            .buttonStyle(.borderless)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Button("Back Up Now") { model.syncBackupsNow() }
                            .buttonStyle(.borderless)
                            .font(.caption)
                            .foregroundStyle(Color.accentColor)
                    } else if !checked.isEmpty && !allHashVerified {
                        Button(verifyButtonTitle) { model.verifyBackupsWithHash() }
                            .buttonStyle(.borderless)
                            .font(.caption)
                            .foregroundStyle(Color.accentColor)
                    }
                }
            }
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(model.backupStatuses.enumerated()), id: \.element.id) { index, status in
                    if index > 0 { Divider().padding(.leading, 32) }
                    let plan = model.pendingBackupPlans[status.destination.id]
                    let working = model.isDestinationWorking(status.destination.id)
                    let liveDest = model.settings.backupDestinations.first(where: { $0.id == status.destination.id }) ?? status.destination
                    let isClient = liveDest.isClientDrive
                    let eligibility = model.clientDriveEligibility(for: liveDest)
                    let convertCheck = model.canModifyRegularBackup(liveDest, actionDescription: "convert to a client drive")
                    let clientToggleDisabled = !isClient && (status.isWholeDrive || !eligibility.isEligible || !convertCheck.allowed)
                    HStack(alignment: .center, spacing: 8) {
                        Image(systemName: backupSymbol(status, plan: plan, isWorking: working))
                            .font(.callout)
                            .foregroundStyle(backupTint(status, plan: plan, isWorking: working))
                            .symbolRenderingMode(.hierarchical)
                            .frame(width: 16)
                        VStack(alignment: .leading, spacing: 1) {
                            HStack(spacing: 6) {
                                Text(status.destination.volumeName)
                                    .font(.callout)
                                    .lineLimit(1)
                                if isClient {
                                    Text("Client Drive")
                                        .font(.caption2.weight(.medium))
                                        .foregroundStyle(Color.pink)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(Color.pink.opacity(0.14), in: Capsule())
                                } else if status.liveSyncMode(in: model.settings.backupDestinations) == .sync {
                                    Text("Sync")
                                        .font(.caption2.weight(.medium))
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(.quaternary, in: Capsule())
                                }
                            }
                            if !status.isConnected, let reason = status.unavailableReason, reason != .driveNotConnected {
                                Button {
                                    let kind: AppModel.BackupWarningKind = switch reason {
                                    case .folderMissing: .folderMissing
                                    case .volumeUUIDMismatch: .volumeUUIDMismatch
                                    case .driveNotConnected: .preflight(.driveNotConnected)
                                    }
                                    model.resolveBackupWarning(kind, for: status)
                                } label: {
                                    HStack(spacing: 3) {
                                        Text(reason.shortLabel)
                                        Image(systemName: "chevron.right")
                                            .font(.caption2.weight(.semibold))
                                    }
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                                }
                                .buttonStyle(.plain)
                                .help("Click for options to fix this backup")
                            } else if status.isConnected && !status.isChecking && !status.isComplete && !model.isSyncingBackups {
                                Button {
                                    model.resolveBackupWarning(.incomplete, for: status)
                                } label: {
                                    HStack(spacing: 3) {
                                        Text(backupDetail(status))
                                            .monospacedDigit()
                                        Image(systemName: "chevron.right")
                                            .font(.caption2.weight(.semibold))
                                    }
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                                }
                                .buttonStyle(.plain)
                                .help("Click for options to repair or sync this backup")
                            } else {
                                Text(model.isSyncingBackups && working ? "Backing up now" : backupDetail(status))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                            }
                            if status.isOnSessionDrive && status.isConnected {
                                Button {
                                    model.resolveBackupWarning(.sameDrive, for: status)
                                } label: {
                                    HStack(spacing: 3) {
                                        Text("Same drive as the session")
                                        Image(systemName: "chevron.right")
                                            .font(.caption2.weight(.semibold))
                                    }
                                    .font(.caption2)
                                    .foregroundStyle(.orange)
                                }
                                .buttonStyle(.plain)
                                .help("Click to move this backup to a separate drive or remove it")
                            }
                            if status.isConnected, let space = status.spaceStatus, let spaceText = space.warningText {
                                Button {
                                    model.resolveBackupWarning(.lowSpace(space), for: status)
                                } label: {
                                    HStack(spacing: 3) {
                                        Text(spaceText)
                                        Image(systemName: "chevron.right")
                                            .font(.caption2.weight(.semibold))
                                    }
                                    .font(.caption2)
                                    .foregroundStyle(status.isCriticalSpace ? .red : .orange)
                                }
                                .buttonStyle(.plain)
                                .help("Click for options to free space or reveal the drive")
                            }
                            let preflightIssue: BackupPreflightIssue? = {
                                if status.isWholeDrive { return .destinationIsWholeDrive }
                                guard let issue = plan?.preflightIssue else { return nil }
                                // Avoid duplicating the clickable row-level orange reason already shown above.
                                if !status.isConnected {
                                    switch (status.unavailableReason, issue) {
                                    case (.folderMissing, .destinationFolderMissing),
                                         (.volumeUUIDMismatch, .volumeUUIDMismatch),
                                         (.driveNotConnected, .driveNotConnected):
                                        return nil
                                    default:
                                        break
                                    }
                                }
                                return issue
                            }()
                            if let issue = preflightIssue {
                                Button {
                                    let kind: AppModel.BackupWarningKind = status.isWholeDrive ? .wholeDrive : .preflight(issue)
                                    model.resolveBackupWarning(kind, for: status)
                                } label: {
                                    HStack(alignment: .firstTextBaseline, spacing: 3) {
                                        Text(issue.message)
                                            .fixedSize(horizontal: false, vertical: true)
                                            .multilineTextAlignment(.leading)
                                        Image(systemName: "chevron.right")
                                            .font(.caption2.weight(.semibold))
                                    }
                                    .font(.caption2)
                                    .foregroundStyle(.orange)
                                }
                                .buttonStyle(.plain)
                                .help("Click for options to resolve this issue")
                            } else if let plan, !plan.isEmpty || plan.requiresConfirmation {
                                Button {
                                    model.showTrialSync(for: status.destination.id)
                                } label: {
                                    HStack(spacing: 4) {
                                        Text("Preview: \(plan.summaryLine)")
                                            .monospacedDigit()
                                        Text("· Trial Sync…")
                                            .fontWeight(.medium)
                                    }
                                    .font(.caption2)
                                    .foregroundStyle(plan.requiresConfirmation ? Color.orange : Color.accentColor)
                                }
                                .buttonStyle(.plain)
                                .help("Inspect every planned operation in Trial Sync")
                            } else if let plan {
                                Text("Preview: \(plan.summaryLine)")
                                    .font(.caption2)
                                    .foregroundStyle(Color.secondary)
                                    .monospacedDigit()
                            }
                            if isClient, status.isConnected {
                                if let handover = model.clientHandoverStatuses[status.destination.id] {
                                    Button {
                                        model.confirmClientDriveHandover(for: liveDest)
                                    } label: {
                                        HStack(spacing: 4) {
                                            Image(systemName: handover.isReady ? "checkmark.seal.fill" : "exclamationmark.circle.fill")
                                                .font(.caption2)
                                            Text(handover.isReady
                                                 ? "Ready to hand over · \(Fmt.time.string(from: handover.checkedAt))"
                                                 : "Not ready to hand over (\(handover.blockers.count))")
                                                .monospacedDigit()
                                        }
                                        .font(.caption2)
                                        .foregroundStyle(handover.isReady ? Color.green : Color.orange)
                                    }
                                    .buttonStyle(.plain)
                                    .disabled(model.isCheckingClientHandover || model.isSyncingBackups)
                                    .help("Re-run final wrap handover check for \(status.destination.volumeName)")
                                } else {
                                    Button {
                                        model.confirmClientDriveHandover(for: liveDest)
                                    } label: {
                                        Text(model.isCheckingClientHandover ? "Checking handover…" : "Confirm handover readiness…")
                                            .font(.caption2)
                                            .foregroundStyle(Color.accentColor)
                                    }
                                    .buttonStyle(.plain)
                                    .disabled(model.isCheckingClientHandover || model.isSyncingBackups)
                                    .help("Check checksums, previews, cleanliness, and regular backup before handing over")
                                }
                            }
                        }
                        Spacer(minLength: 4)
                        Button {
                            model.setBackupRole(liveDest, role: isClient ? .regular : .client)
                        } label: {
                            ClientDriveGiftIcon(active: isClient, disabled: clientToggleDisabled)
                                .font(.callout)
                        }
                        .buttonStyle(.borderless)
                        .disabled(clientToggleDisabled)
                        .help(
                            isClient
                                ? "Client Drive active — click to switch back to a regular backup"
                                : (status.isWholeDrive
                                   ? "Select a session folder instead of the whole drive before nominating as a Client Drive."
                                   : (eligibility.reason ?? convertCheck.reason ?? "Nominate as Client Drive (clean copy, no _Parity archive, previews included)"))
                        )
                        if status.isConnected {
                            if model.hasBackupArchive(for: status.destination) {
                                Button {
                                    model.revealBackupArchive(for: status.destination)
                                } label: {
                                    Image(systemName: "archivebox")
                                        .font(.callout)
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.borderless)
                                .help("Reveal _Parity Archive in Finder")
                            }
                            Button {
                                NSWorkspace.shared.activateFileViewerSelecting([status.destination.backupURL])
                            } label: {
                                Image(systemName: "folder")
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.borderless)
                            .help("Reveal Backup in Finder")
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                }
                if !model.isSyncingBackups, let syncNotice = model.backupSyncNotice {
                    Divider()
                    syncNoticeRow(syncNotice)
                }
                if !model.isVerifyingBackups, !model.isSyncingBackups, let result = model.backupVerifyResult {
                    Divider()
                    verifyResultRow(result)
                }
                if model.isSyncingBackups {
                    Divider()
                    syncProgressRow
                } else if model.isVerifyingBackups {
                    Divider()
                    verifyProgressRow
                }
            }
            .popoverGroup(padding: 0)
        }
    }

    private var hasMultipleBackups: Bool {
        model.backupStatuses.count > 1
    }

    private var verifyProgressRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let p = model.backupVerifyProgress {
                if hasMultipleBackups {
                    HStack(spacing: 5) {
                        Image(systemName: "externaldrive.fill")
                            .font(.caption2)
                            .foregroundStyle(Color.accentColor)
                        Text(p.volumeName)
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                        Spacer(minLength: 0)
                    }
                }
                if p.total > 0 {
                    ProgressView(value: Double(p.done), total: Double(p.total))
                    Text("\(model.isAutoVerifying ? "Checking checksums while shooting is paused" : "Comparing checksums") (\(p.done.formatted()) of \(p.total.formatted()))…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                } else {
                    ProgressView().progressViewStyle(.linear)
                    Text("Comparing checksums…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else {
                ProgressView().progressViewStyle(.linear)
                Text("Comparing checksums…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(10)
    }

    private var syncProgressRow: some View {
        let active = model.activeBackupSyncProgresses
        let showVolumeHeader = hasMultipleBackups || active.count > 1
        return VStack(alignment: .leading, spacing: 8) {
            if model.isBackgroundBackupRunning {
                HStack(spacing: 5) {
                    Image(systemName: "tortoise.fill")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    if let lastAt = model.lastCompletedBackupAt {
                        Text("Background backup while shooting · last completed \(Fmt.relative(lastAt))")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Background backup while shooting (throttled)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            if !active.isEmpty {
                ForEach(active, id: \.destinationID) { p in
                    syncProgressItem(p, showVolumeHeader: showVolumeHeader)
                }
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    ProgressView().progressViewStyle(.linear)
                    Text(
                        model.isBackgroundBackupRunning
                            ? "Starting throttled background backup…"
                            : (model.isAutoSyncing ? "Continuing backup while shooting is paused…" : "Planning backup…")
                    )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(10)
    }

    @ViewBuilder
    private func syncProgressItem(_ p: BackupSyncProgress, showVolumeHeader: Bool) -> some View {
        let rateSummary: String = {
            var extras: [String] = []
            if let bps = p.bytesPerSecond, bps > 1024 { extras.append(Fmt.speed(bps)) }
            if let eta = p.estimatedSecondsRemaining, eta >= 1 { extras.append(Fmt.eta(eta)) }
            return extras.joined(separator: " · ")
        }()
        VStack(alignment: .leading, spacing: 4) {
            if showVolumeHeader {
                HStack(spacing: 5) {
                    Image(systemName: "externaldrive.fill")
                        .font(.caption2)
                        .foregroundStyle(Color.accentColor)
                    Text(p.volumeName)
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if !rateSummary.isEmpty {
                        Text(rateSummary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }
            }
            if p.bytesTotal > 0 {
                ProgressView(value: Double(min(p.bytesDone, p.bytesTotal)), total: Double(p.bytesTotal))
                let doneSize = Fmt.bytes(p.bytesDone)
                let totalSize = Fmt.bytes(p.bytesTotal)
                let inlineRate = (!showVolumeHeader && !rateSummary.isEmpty) ? " · \(rateSummary)" : ""
                Text("\(p.phase) (\(p.filesDone.formatted()) of \(p.filesTotal.formatted()) · \(doneSize) of \(totalSize)\(inlineRate))…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(2)
            } else if p.filesTotal > 0 {
                ProgressView(value: Double(p.filesDone), total: Double(p.filesTotal))
                Text("\(p.phase) (\(p.filesDone.formatted()) of \(p.filesTotal.formatted()))…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            } else {
                ProgressView().progressViewStyle(.linear)
                Text("\(p.phase)…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let slow = p.slowDrive {
                Label(slow.summary, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder
    private func syncNoticeRow(_ text: String) -> some View {
        if model.backupSyncIssues.isEmpty {
            syncNoticeLabel(text, hasDetails: false)
        } else {
            Button { showBackupIssues = true } label: {
                syncNoticeLabel(text, hasDetails: true)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Show what went wrong")
            .popover(isPresented: $showBackupIssues, arrowEdge: .trailing) {
                BackupIssueList(issues: model.backupSyncIssues)
                    .environment(model)
            }
        }
    }

    private func syncNoticeLabel(_ text: String, hasDetails: Bool) -> some View {
        let warn = model.backupSyncNoticeIsWarning
        let paused = !warn && model.backupSyncPaused
        return HStack(spacing: 6) {
            Image(systemName: paused ? "pause.circle.fill" : warn ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .foregroundStyle(paused ? Color.secondary : warn ? Color.orange : Color.green)
            Text(text)
                .foregroundStyle(warn ? Color.orange : Color.primary)
            Spacer(minLength: 0)
            if let at = model.backupSyncNoticeAt {
                Text(Fmt.time.string(from: at))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            if hasDetails {
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
        }
        .font(.caption)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }

    private func wrongSessionText(_ match: BackupSessionGuard.WrongSessionMatch) -> String {
        if let master = match.expectedMaster {
            return "Capture One opened backup session \"\(match.openedSession.name)\" on \(match.volumeName) instead of master session \"\(master.name)\". Sync is paused until closed."
        }
        return "Capture One opened backup session \"\(match.openedSession.name)\" on \(match.volumeName). Switch back to the master session on internal storage."
    }

    private func suggestionText(_ s: BackupSuggestion) -> String {
        if let capacity = s.freshDriveCapacity {
            return s.replacesDestinationID != nil
                ? "\(s.volumeName) was just erased. Copy \(s.primarySession.name) to it again?"
                : "New \(Fmt.bytes(UInt64(capacity))) drive “\(s.volumeName)” was just formatted. Use it to back up \(s.primarySession.name)?"
        }
        return s.isNewFolderSuggestion
            ? "Start backing up \(s.primarySession.name) on \(s.volumeName) alongside your other sessions?"
            : "Backup copy of \(s.primarySession.name) found on \(s.volumeName)."
    }

    private func backupSymbol(_ s: BackupStatus, plan: BackupSyncPlan?, isWorking: Bool = false) -> String {
        if isWorking { return "arrow.triangle.2.circlepath" }
        if s.isChecking { return "externaldrive" }
        if !s.isConnected {
            switch s.unavailableReason ?? .driveNotConnected {
            case .driveNotConnected: return "externaldrive.badge.xmark"
            case .folderMissing, .volumeUUIDMismatch: return "externaldrive.badge.exclamationmark"
            }
        }
        if s.driveFailing || s.hasBackupOnlyCaptures || plan?.requiresBackupOnlyConfirmation == true {
            return "externaldrive.badge.exclamationmark"
        }
        if plan?.preflightIssue != nil || plan?.requiresConfirmation == true {
            return "externaldrive.badge.exclamationmark"
        }
        if s.isComplete { return "externaldrive.badge.checkmark" }
        return "externaldrive.badge.exclamationmark"
    }

    private func backupTint(_ s: BackupStatus, plan: BackupSyncPlan?, isWorking: Bool = false) -> Color {
        if isWorking { return .accentColor }
        if s.isChecking { return .secondary }
        if !s.isConnected {
            switch s.unavailableReason ?? .driveNotConnected {
            case .driveNotConnected: return .secondary
            case .folderMissing, .volumeUUIDMismatch: return .orange
            }
        }
        if s.driveFailing || s.hasBackupOnlyCaptures || plan?.requiresBackupOnlyConfirmation == true {
            return .red
        }
        if plan?.preflightIssue != nil || plan?.requiresConfirmation == true {
            return .orange
        }
        if s.isComplete { return .green }
        return .orange
    }

    private func backupDetail(_ s: BackupStatus) -> String {
        if s.isChecking { return "Checking backup…" }
        guard s.isConnected else { return (s.unavailableReason ?? .driveNotConnected).shortLabel }
        var issues: [String] = []
        if s.driveFailing { issues.append("repeated I/O errors — drive may be failing") }
        if s.backupOnlyCount > 0 { issues.append("\(s.backupOnlyCount.formatted()) backup-only") }
        if s.missingCount > 0 { issues.append("\(s.missingCount.formatted()) not copied yet") }
        if s.fileMissingCount > 0 { issues.append("\(s.fileMissingCount.formatted()) other \(s.fileMissingCount == 1 ? "file" : "files") missing") }
        if s.fileOutOfDateCount > 0 { issues.append("\(s.fileOutOfDateCount.formatted()) other \(s.fileOutOfDateCount == 1 ? "file" : "files") out of date") }
        if s.damagedCount > 0 { issues.append("\(s.damagedCount.formatted()) damaged") }
        if s.hashReadErrorCount > 0 { issues.append("\(s.hashReadErrorCount.formatted()) unreadable") }
        if s.hashMismatchCount > 0 { issues.append("\(s.hashMismatchCount.formatted()) checksum \(s.hashMismatchCount == 1 ? "mismatch" : "mismatches")") }
        if s.fileMismatchCount > 0 { issues.append("\(s.fileMismatchCount.formatted()) other \(s.fileMismatchCount == 1 ? "file differs" : "files differ")") }
        if s.isHashVerified && !s.hasBackupOnlyCaptures {
            var line = "\(s.primaryCR3Count.formatted()) CR3 · checksums match"
            if let at = s.lastHashVerifiedAt { line += " · \(Fmt.relative(at))" }
            return line
        }
        var line = "\(s.matchedCount.formatted()) of \(s.primaryCR3Count.formatted()) CR3 copied"
        if !issues.isEmpty { line += " · " + issues.joined(separator: ", ") }
        let verified = s.hashCheckedCount - s.hashMismatchCount
        if verified > 0 { line += " · \(verified.formatted()) checksummed" }
        return line
    }

    private func verifyResultRow(_ result: BackupChecksumSummary) -> some View {
        let ok = !result.isProblem
        let paused = result.kind == .paused
        return HStack(spacing: 6) {
            Image(systemName: paused ? "pause.circle.fill" : ok ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(paused ? Color.secondary : ok ? Color.green : Color.orange)
            Text(result.text)
                .foregroundStyle(ok ? Color.primary : Color.orange)
            Spacer(minLength: 0)
            if let at = model.backupVerifyResultAt {
                Text(Fmt.time.string(from: at))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
        .font(.caption)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }

    private var requestList: some View {
        let visible = Array(model.requests.prefix(6))
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                SectionHeader(title: "Cards Needed")
                if hasSkippableRequests { skipCardChecksButton }
            }
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(visible.enumerated()), id: \.element.id) { index, r in
                    if index > 0 { Divider().padding(.leading, 32) }
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "sdcard")
                            .font(.callout)
                            .foregroundStyle(r.proxies > 0 ? .red : .secondary)
                            .frame(width: 16)
                            .padding(.top, 1)
                        VStack(alignment: .leading, spacing: 1) {
                            Text("\(r.label) · \(Fmt.day.string(from: r.start)), \(Fmt.range(r.start, r.end))")
                                .font(.callout)
                                .monospacedDigit()
                            Text(requestDetail(r))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                        Spacer(minLength: 0)
                        if r.unchecked > 0 {
                            Button("Skip…") { skipRequest = r }
                                .buttonStyle(.borderless)
                                .font(.caption)
                                .help("The card was wiped before Parity checked it")
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                }
                if model.requests.count > 6 {
                    Divider().padding(.leading, 32)
                    Text("\(model.requests.count - 6) more")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 34)
                        .padding(.vertical, 6)
                }
            }
            .popoverGroup(padding: 0)
            .confirmationDialog(
                "Skip Verification for \(skipRequest.map { Fmt.plural($0.unchecked, "Frame") } ?? "Frames")?",
                isPresented: Binding(get: { skipRequest != nil }, set: { if !$0 { skipRequest = nil } }),
                presenting: skipRequest
            ) { r in
                Button("Skip Verification") { model.skipVerification(r) }
            } message: { r in
                Text(skipMessage(r))
            }
        }
    }

    private var hasSkippableRequests: Bool { model.requests.contains { $0.unchecked > 0 } }

    private var skipCardChecksButton: some View {
        Button("Skip for This Session") { model.setCardChecksSkipped(true) }
            .buttonStyle(.borderless)
            .font(.caption)
            .help("Skip card verification for this session. Parity stops asking for cards, and the timeline and wrap report no longer list unverified frames. Incomplete files are still flagged.")
    }

    private func skipMessage(_ r: CardRequest) -> String {
        var m = "Use this when the \(r.label) card for \(Fmt.range(r.start, r.end)) was formatted before Parity checked it. "
            + "These frames will no longer be requested and are marked as not verified in the timeline and wrap report."
        if r.proxies > 0 {
            m += "\n\n\(Fmt.plural(r.proxies, "incomplete file")) in this range stay flagged."
        }
        return m
    }

    private func requestDetail(_ r: CardRequest) -> String {
        let unchecked = r.frames - r.proxies
        var parts: [String] = []
        if r.proxies > 0 { parts.append("\(r.proxies.formatted()) incomplete") }
        if unchecked > 0 { parts.append("\(unchecked.formatted()) unchecked") }
        return parts.joined(separator: ", ")
    }

    private var timelineSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                SectionHeader(title: "Timeline")
                if model.cardChecksSkipped {
                    Text("Card verification skipped")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                    Button("Turn On") { model.setCardChecksSkipped(false) }
                        .buttonStyle(.borderless)
                        .font(.caption)
                        .help("Check this session's frames against memory cards again")
                } else if model.waivedFrameCount > 0 && !hasSkippableRequests {
                    skipCardChecksButton
                }
            }
            VStack(alignment: .leading, spacing: 10) {
                ForEach(Array(model.days.enumerated()), id: \.element.id) { index, day in
                    if index > 0 { Divider() }
                    DayTimelineView(day: day)
                }
                Divider()
                legend
            }
            .popoverGroup(padding: 10)
        }
    }

    private var legendItems: [(Coverage, String)] {
        var items: [(Coverage, String)] = [(.verified, "Verified"), (.unseen, model.cardChecksSkipped ? "Not checked" : "Unchecked"), (.proxy, "Incomplete")]
        if model.waivedFrameCount > 0 { items.insert((.waived, "Skipped"), at: 1) }
        return items
    }

    /// One row per bar in a lane: the thick bar is the session's own files, the thin one its backup.
    private var legend: some View {
        Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 6) {
            sessionLegend
            if model.days.contains(where: \.hasBackups) { backupLegend }
        }
        .font(.system(size: 10))
        .foregroundStyle(.secondary)
    }

    private var backupLegendItems: [(BackupFrameState, String)] {
        let shown = Set(model.days.flatMap(\.lanes).flatMap(\.backupCounts.keys))
        var items: [(BackupFrameState, String)] = [(.checksumVerified, "Checksum OK"), (.copied, "Copied")]
        if shown.contains(.notOnEveryDrive) { items.append((.notOnEveryDrive, "Some drives")) }
        // Listed by default; drops out only when "Some drives" covers every frame still to copy.
        if shown.contains(.notCopied) || !shown.contains(.notOnEveryDrive) { items.append((.notCopied, "Not copied")) }
        if shown.contains(.problem) { items.append((.problem, "Problem")) }
        return items
    }

    private var backupLegend: some View {
        let items = backupLegendItems
        // Three fit on one line at the menu's width.
        let rows = stride(from: 0, to: items.count, by: 3).map { Array(items[$0..<min($0 + 3, items.count)]) }
        return GridRow(alignment: .top) {
            Text("Backup:").fixedSize()
            VStack(alignment: .leading, spacing: 4) {
                ForEach(rows, id: \.first!.1) { row in
                    HStack(spacing: 8) {
                        ForEach(row, id: \.1) { st, t in
                            HStack(spacing: 4) {
                                Capsule().fill(st.color).frame(width: 7, height: 3)
                                Text(t).lineLimit(1).fixedSize(horizontal: true, vertical: false)
                            }
                        }
                    }
                }
            }
        }
    }

    private var sessionLegend: some View {
        GridRow {
            Text("Session:").fixedSize()
            HStack(spacing: 8) {
                ForEach(legendItems, id: \.1) { c, t in
                    HStack(spacing: 4) {
                        RoundedRectangle(cornerRadius: 2, style: .continuous)
                            .fill(c.color)
                            .frame(width: 7, height: 7)
                        Text(t).lineLimit(1).fixedSize(horizontal: true, vertical: false)
                    }
                }
            }
        }
    }
}

struct NoticeRow<Accessory: View>: View {
    let symbol: String
    let tint: Color
    let text: String
    @ViewBuilder var accessory: () -> Accessory

    init(symbol: String, tint: Color, text: String, @ViewBuilder accessory: @escaping () -> Accessory = { EmptyView() }) {
        self.symbol = symbol
        self.tint = tint
        self.text = text
        self.accessory = accessory
    }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: symbol)
                .font(.callout)
                .foregroundStyle(tint)
                .symbolRenderingMode(.hierarchical)
                .frame(width: 16)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 6) {
                Text(text)
                    .font(.caption)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                accessory()
            }
            Spacer(minLength: 0)
        }
        .popoverGroup(padding: 10)
    }
}

/// Incomplete transfers grouped by session folder.
struct ProxyList: View {
    let stubs: [SessionFile]

    private struct Group: Identifiable {
        var id: String
        var title: String
        var files: [SessionFile]
    }

    private var groups: [Group] {
        Dictionary(grouping: stubs) { "\($0.session.name)/\($0.relativeFolder)" }
            .map { Group(id: $0.key, title: $0.key, files: $0.value.sorted { $0.url.lastPathComponent < $1.url.lastPathComponent }) }
            .sorted { $0.id < $1.id }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionHeader(title: "Incomplete Transfers", trailing: Fmt.plural(stubs.count, "file"))
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(groups.enumerated()), id: \.element.id) { index, g in
                    if index > 0 { Divider().padding(.leading, 32) }
                    let bodies = Set(g.files.compactMap { $0.metadata?.bodyLabel }).sorted().joined(separator: ", ")
                    HStack(alignment: .center, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.callout)
                            .foregroundStyle(.red)
                            .symbolRenderingMode(.hierarchical)
                            .frame(width: 16)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(g.title)
                                .font(.callout)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Text(detailText(count: g.files.count, bodies: bodies))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                        Spacer(minLength: 4)
                        Button {
                            NSWorkspace.shared.activateFileViewerSelecting(g.files.map(\.url))
                        } label: {
                            Image(systemName: "folder")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.borderless)
                        .help("Reveal in Finder")
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                }
            }
            .popoverGroup(padding: 0)
        }
    }

    private func detailText(count: Int, bodies: String) -> String {
        var parts = [Fmt.plural(count, "file")]
        if !bodies.isEmpty { parts.append(bodies) }
        return parts.joined(separator: " · ")
    }
}

#if DEBUG
#Preview("Menu: session with backups") {
    MenuPanel(expanded: true)
        .environment(AppModel.preview())
        .frame(width: 360)
}

#Preview("Menu: no backups yet") {
    MenuPanel(expanded: true)
        .environment(AppModel.preview(backups: false))
        .frame(width: 360)
}

#Preview("Menu: no session") {
    MenuPanel(expanded: true)
        .environment(AppModel())
        .frame(width: 360)
}
#endif
