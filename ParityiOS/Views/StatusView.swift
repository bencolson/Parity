import ParityCompanionProtocol
import SwiftUI
import UIKit

/// The selected Mac at a glance: the same sections as the Mac's menu (card, backups, timeline),
/// laid out like the site.
struct StatusView: View {
    @Environment(CompanionStore.self) private var store
    @State private var showSettings = false
    @State private var showPairing = false

    var body: some View {
        Group {
            if let mac = store.selectedMac {
                MacStatusScroll(mac: mac, snapshot: store.snapshot(for: mac), connection: store.connection(for: mac))
            }
        }
        .screenBackground()
        .toolbar {
            ToolbarItem(placement: .topBarLeading) { MacSwitcher(showPairing: $showPairing) }
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    showSettings = true
                } label: {
                    Image(systemName: "gearshape").foregroundStyle(Theme.textDim)
                }
                .accessibilityLabel("Settings")
            }
        }
        .toolbarBackground(Theme.background, for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showSettings) { SettingsSheet() }
        .sheet(isPresented: $showPairing) { PairingView() }
        .overlay(alignment: .bottom) { ToastView() }
    }
}

/// The wordmark doubles as the Mac picker, like the site's "Parity for Capture One".
struct MacSwitcher: View {
    @Environment(CompanionStore.self) private var store
    @Binding var showPairing: Bool

    var body: some View {
        Menu {
            ForEach(store.macs) { mac in
                Button {
                    store.selectedMacID = mac.id
                } label: {
                    let tone = store.snapshot(for: mac)?.overallTone ?? .neutral
                    Label("\(mac.name) · \(mac.role.displayName)", systemImage: Theme.symbol(tone))
                }
            }
            Divider()
            Button {
                showPairing = true
            } label: {
                Label("Pair Another Mac…", systemImage: "qrcode.viewfinder")
            }
        } label: {
            HStack(spacing: 6) {
                Wordmark(subtitle: store.selectedMac?.name)
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Theme.textFaint)
            }
        }
        .accessibilityLabel("Mac: \(store.selectedMac?.name ?? "none")")
    }
}

private struct MacStatusScroll: View {
    @Environment(CompanionStore.self) private var store
    var mac: PairedMac
    var snapshot: CompanionSnapshot?
    var connection: MacConnection

    var body: some View {
        // One column that fills the width, on iPhone and iPad alike.
        ScrollView {
            VStack(alignment: .leading, spacing: 36) {
                if let snapshot {
                    primary(snapshot)
                    secondary(snapshot)
                } else {
                    WaitingView(mac: mac)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, horizontalPadding)
            .padding(.top, 8)
            .padding(.bottom, 80)
        }
        .refreshable { store.send(.refresh, to: mac) }
    }

    @Environment(\.horizontalSizeClass) private var sizeClass
    private var horizontalPadding: CGFloat { sizeClass == .regular ? 32 : Theme.gutter }

    /// The session, anything wrong, the controls and the card.
    @ViewBuilder
    private func primary(_ s: CompanionSnapshot) -> some View {
        header(s)
        if !s.notices.isEmpty { NoticesBlock(notices: s.notices) }
        ControlsBlock(mac: mac, snapshot: s)
        if !s.cards.isEmpty {
            SectionBlock(title: s.cards.count == 1 ? "Card" : "Cards") {
                ForEach(s.cards) { CardPanel(card: $0) }
            }
        }
    }

    /// Backups, timeline and wrap report.
    @ViewBuilder
    private func secondary(_ s: CompanionSnapshot) -> some View {
        SectionBlock(title: "Backups") {
            BackupsPanel(snapshot: s, macName: mac.name)
        }
        if !s.timeline.isEmpty {
            SectionBlock(title: "Timeline") {
                TimelinePanel(days: s.timeline)
            }
        }
        SectionBlock(title: "Wrap report") {
            NavigationLink {
                WrapReportView(mac: mac, snapshot: s)
            } label: {
                WrapReportTeaser(text: s.wrapReport)
            }
            .buttonStyle(.plain)
        }
    }

    private func header(_ s: CompanionSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(s.session?.name ?? "No session open")
                .font(.inter(23, .medium, relativeTo: .title2))
                .tracking(-0.6)
                .foregroundStyle(Theme.text)
                .lineLimit(2)
                .minimumScaleFactor(0.7)
            if let session = s.session {
                Text(subtitle(session))
                    .font(.inter(17))
                    .foregroundStyle(Theme.textDim)
            }
            Readout(parts: [connection.label, mac.role.displayName, "Updated " + Format.time(s.generatedAt)])
                .padding(.top, 4)
        }
    }

    private func subtitle(_ session: CompanionSnapshot.Session) -> String {
        var parts = [Format.plural(session.frameCount, "frame")]
        if session.cameras.count > 1 { parts.append(Format.plural(session.cameras.count, "camera")) }
        if session.sessionCount > 1 { parts.append(Format.plural(session.sessionCount, "session")) }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Notices

private struct NoticesBlock: View {
    var notices: [CompanionSnapshot.Notice]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(notices) { notice in
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: Theme.symbol(notice.tone))
                        .foregroundStyle(Theme.color(notice.tone))
                        .font(.system(size: 15))
                        .frame(width: 20)
                    Text(notice.text)
                        .font(.inter(15))
                        .foregroundStyle(Theme.text)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Theme.color(notice.tone).opacity(0.08), in: RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous)
                    .strokeBorder(Theme.color(notice.tone).opacity(0.35)))
            }
        }
    }
}

// MARK: - Controls

/// Back Up Now / Pause / Verify. Viewers see them greyed out, with the reason.
private struct ControlsBlock: View {
    @Environment(CompanionStore.self) private var store
    var mac: PairedMac
    var snapshot: CompanionSnapshot

    var body: some View {
        let canControl = mac.role == .controller
        let sync = snapshot.sync
        VStack(alignment: .leading, spacing: 12) {
            if let sync { SyncProgressPanel(sync: sync) }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    if let sync {
                        Button {
                            store.send(sync.isPaused ? .resumeBackups : .pauseBackups, to: mac)
                        } label: {
                            Label(sync.isPaused ? "Resume" : "Pause", systemImage: sync.isPaused ? "play.fill" : "pause.fill")
                        }
                        .buttonStyle(.primaryPill)
                    } else {
                        Button {
                            store.send(.syncNow, to: mac)
                        } label: {
                            Label("Back Up Now", systemImage: "arrow.triangle.2.circlepath")
                        }
                        .buttonStyle(.primaryPill)
                    }
                    Button {
                        store.send(.verifyChecksums, to: mac)
                    } label: {
                        Label("Verify Checksums", systemImage: "checkmark.shield")
                    }
                    .buttonStyle(.pill)
                    .disabled(sync != nil)
                }
            }
            .disabled(!canControl)
            if !canControl {
                Text("Paired as a Viewer: status, the wrap report and alerts only.")
                    .font(.inter(13))
                    .foregroundStyle(Theme.textFaint)
            }
        }
    }
}

private struct SyncProgressPanel: View {
    var sync: CompanionSnapshot.SyncProgress

    var body: some View {
        Panel {
            HStack(alignment: .firstTextBaseline) {
                Image(systemName: sync.isPaused ? "pause.circle.fill" : "externaldrive.fill.badge.timemachine")
                    .foregroundStyle(sync.isPaused ? Theme.warning : Theme.info)
                Text(sync.volumeName).font(.inter(16, .medium)).foregroundStyle(Theme.text)
                Text(sync.isPaused ? "Paused" : sync.phase).font(.inter(15)).foregroundStyle(Theme.textDim)
                Spacer()
                Text(sync.fraction.formatted(.percent.precision(.fractionLength(0))))
                    .font(.readout(12)).foregroundStyle(Theme.textDim).monospacedDigit()
            }
            ProgressView(value: sync.fraction)
                .tint(sync.isPaused ? Theme.warning : Theme.text)
                .padding(.vertical, 12)
                .animation(.easeOut(duration: 0.4), value: sync.fraction)
            Readout(parts: [
                "\(sync.filesDone.formatted()) / \(sync.filesTotal.formatted()) files",
                sync.bytesPerSecond.map(Format.speed),
                sync.isPaused ? nil : sync.secondsRemaining.map(Format.remaining),
            ].compactMap { $0 })
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Card

private struct CardPanel: View {
    var card: CompanionSnapshot.Card

    var body: some View {
        Panel {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "sdcard.fill").foregroundStyle(Theme.textDim).frame(width: 20)
                VStack(alignment: .leading, spacing: 2) {
                    Text(card.volumeName).font(.inter(16, .medium)).foregroundStyle(Theme.text)
                    Text(card.detail).font(.inter(13)).foregroundStyle(Theme.textDim)
                }
            }
            HStack {
                Text("In Session").font(.inter(15)).foregroundStyle(Theme.textDim)
                Spacer()
                Text(card.framesInSession.formatted()).font(.inter(17, .semibold)).foregroundStyle(Theme.text).monospacedDigit()
            }
            .padding(.vertical, 14)
            Hairline()
            HStack(spacing: 8) {
                Image(systemName: Theme.symbol(card.state.tone))
                Text(stateText).font(.inter(16, .medium))
            }
            .foregroundStyle(Theme.color(card.state.tone))
            .padding(.top, 14)
        }
    }

    private var stateText: String {
        switch card.state {
        case .safeToFormat: "Safe to Format"
        case .needsReview(let text): text
        case .checking(let fraction): fraction.map { "Checking… \($0.formatted(.percent.precision(.fractionLength(0))))" } ?? "Checking…"
        }
    }
}

// MARK: - Backups

private struct BackupsPanel: View {
    var snapshot: CompanionSnapshot
    var macName: String
    @State private var explaining: CompanionSnapshot.Backup?

    var body: some View {
        Panel(padding: 0) {
            ForEach(Array(snapshot.backups.enumerated()), id: \.element.id) { index, backup in
                if index > 0 { Hairline().padding(.leading, 46) }
                if backup.issue != nil {
                    // A held or failing backup opens the why, and what to do about it on the Mac.
                    Button { explaining = backup } label: { BackupRow(backup: backup, showsDisclosure: true) }
                        .buttonStyle(.plain)
                        .accessibilityHint("Shows why it stopped and how to sort it out on the Mac")
                } else {
                    BackupRow(backup: backup)
                }
            }
            if let summary = snapshot.checksumSummary {
                Hairline()
                HStack(spacing: 8) {
                    Image(systemName: Theme.symbol(summary.tone)).foregroundStyle(Theme.color(summary.tone))
                    Text(summary.text).font(.inter(14, .medium)).foregroundStyle(Theme.text)
                    Spacer()
                }
                .padding(14)
            }
            if snapshot.backups.isEmpty {
                Text("No backups for this session yet. Add one in Parity on the Mac.")
                    .font(.inter(14)).foregroundStyle(Theme.textDim).padding(14)
            }
        }
        .sheet(item: $explaining) { backup in
            if let issue = backup.issue {
                BackupIssueSheet(backup: backup, issue: issue, macName: macName)
            }
        }
    }
}

private struct BackupRow: View {
    var backup: CompanionSnapshot.Backup
    var showsDisclosure = false

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            if backup.isClientDrive && (backup.health == .verified || backup.health == .working || backup.health == .behind) {
                Image(systemName: "gift.fill")
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(
                        LinearGradient(
                            colors: [Color(red: 1.0, green: 0.62, blue: 0.84), Color(red: 1.0, green: 0.28, blue: 0.62)],
                            startPoint: .topLeading, endPoint: .bottomTrailing
                        ),
                        LinearGradient(
                            colors: [Color(red: 0.98, green: 0.24, blue: 0.58), Color(red: 0.78, green: 0.14, blue: 0.52)],
                            startPoint: .topLeading, endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: 20)
                    .padding(.top, 2)
            } else {
                Image(systemName: backup.health == .notConnected ? "externaldrive.badge.xmark" : "externaldrive.fill")
                    .foregroundStyle(Theme.color(backup.health.tone))
                    .frame(width: 20)
                    .padding(.top, 2)
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(backup.volumeName).font(.inter(16, .medium)).foregroundStyle(Theme.text)
                    Text(backup.isClientDrive ? "Client Drive" : (backup.mode == .sync ? "Sync" : "Verify Only"))
                        .font(.inter(11, .medium))
                        .foregroundStyle(backup.isClientDrive ? Color.pink : Theme.textDim)
                        .padding(.horizontal, 7).padding(.vertical, 2)
                        .background(backup.isClientDrive ? Color.pink.opacity(0.16) : Theme.surface2, in: Capsule())
                }
                Text(backup.detail)
                    .font(.inter(13))
                    .foregroundStyle(backup.health == .held || backup.health == .problem ? Theme.color(backup.health.tone) : Theme.textDim)
                    .fixedSize(horizontal: false, vertical: true)
                if let ready = backup.clientHandoverReady {
                    Text(ready ? "Ready to hand over" : "Not ready to hand over")
                        .font(.inter(12, .medium))
                        .foregroundStyle(ready ? Theme.ok : Theme.warning)
                }
                if backup.isOnSessionDrive {
                    Text("Same drive as the session").font(.inter(12, .medium)).foregroundStyle(Theme.warning)
                }
                if let used = backup.usedFraction, let free = backup.freeBytes {
                    HStack(spacing: 8) {
                        ProgressView(value: used)
                            .tint(used > 0.9 ? Theme.warning : Theme.textFaint)
                            .frame(maxWidth: 120)
                        Text("\(Format.bytes(free)) free").font(.readout()).foregroundStyle(Theme.textFaint)
                    }
                    .padding(.top, 4)
                }
                if showsDisclosure {
                    Text("What to do on the Mac")
                        .font(.inter(13, .medium))
                        .foregroundStyle(Theme.text)
                        .padding(.top, 6)
                }
            }
            Spacer(minLength: 0)
            if showsDisclosure {
                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.textFaint)
                    .padding(.top, 4)
            }
        }
        .padding(14)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Timeline

private struct TimelinePanel: View {
    var days: [CompanionSnapshot.TimelineDay]

    var body: some View {
        Panel {
            ForEach(Array(days.enumerated()), id: \.element.id) { index, day in
                if index > 0 { Hairline().padding(.vertical, 14) }
                VStack(alignment: .leading, spacing: 12) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(day.label).font(.inter(16, .semibold)).foregroundStyle(Theme.text)
                        Text(Format.plural(day.frames, "frame")).font(.inter(14)).foregroundStyle(Theme.textDim)
                        Spacer()
                        Label(day.status.text, systemImage: Theme.symbol(day.status.tone))
                            .font(.inter(14, .medium))
                            .foregroundStyle(Theme.color(day.status.tone))
                    }
                    ForEach(day.cameras) { camera in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(camera.name).font(.inter(13)).foregroundStyle(Theme.textDim)
                            SegmentBar(segments: [
                                (camera.verified, Theme.ok), (camera.unchecked, Theme.textFaint), (camera.incomplete, Theme.problem),
                            ], height: 8)
                            SegmentBar(segments: [
                                (camera.checksumOK, Theme.ok), (camera.copied, Theme.textFaint), (camera.notCopied, Theme.warning),
                            ], height: 3)
                        }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("\(camera.name): \(camera.verified) verified, \(camera.unchecked) unchecked, \(camera.incomplete) incomplete")
                    }
                    if let first = day.firstCapture, let last = day.lastCapture {
                        HStack {
                            Text(Format.time(first))
                            Spacer()
                            Text(Format.time(last))
                        }
                        .font(.readout()).foregroundStyle(Theme.textFaint)
                    }
                }
            }
            Hairline().padding(.vertical, 14)
            VStack(alignment: .leading, spacing: 6) {
                legend("Session", [("Verified", Theme.ok), ("Unchecked", Theme.textFaint), ("Incomplete", Theme.problem)])
                legend("Backup", [("Checksum OK", Theme.ok), ("Copied", Theme.textFaint), ("Not copied", Theme.warning)])
            }
        }
    }

    private func legend(_ title: String, _ items: [(String, Color)]) -> some View {
        HStack(spacing: 10) {
            Text(title).foregroundStyle(Theme.textFaint).frame(width: 58, alignment: .leading)
            ForEach(items, id: \.0) { item in
                HStack(spacing: 4) {
                    Circle().fill(item.1).frame(width: 6, height: 6)
                    Text(item.0).foregroundStyle(Theme.textDim)
                }
            }
        }
        .font(.inter(11))
    }
}

// MARK: - Wrap report teaser

private struct WrapReportTeaser: View {
    var text: String?

    var body: some View {
        Panel {
            HStack(alignment: .top) {
                Text(text.map { $0.split(separator: "\n").prefix(4).joined(separator: "\n") } ?? "No wrap report yet.")
                    .font(.readout(12))
                    .foregroundStyle(Theme.textDim)
                    .lineLimit(4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.right").foregroundStyle(Theme.textFaint).font(.system(size: 13, weight: .semibold))
            }
        }
    }
}

// MARK: - Waiting

private struct WaitingView: View {
    @Environment(CompanionStore.self) private var store
    @Environment(\.openURL) private var openURL
    var mac: PairedMac

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Waiting for \(mac.name).")
                .font(.inter(23, .medium, relativeTo: .title2)).tracking(-0.6).foregroundStyle(Theme.text)
            if store.localNetworkDenied {
                Text("Squawk isn't allowed to look for your Mac on this network. Turn on Local Network for Parity Squawk in Settings, then come back.")
                    .font(.inter(16)).foregroundStyle(Theme.color(.problem))
                    .frame(maxWidth: Layout.readableWidth, alignment: .leading)
                Button("Open Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                }
                .font(.inter(16, .medium))
            } else {
                Text("Parity needs to be open on the Mac, with Squawk turned on. On the same Wi-Fi this \(Format.device) connects directly; anywhere else it goes through the encrypted relay.")
                    .font(.inter(16)).foregroundStyle(Theme.textDim)
                    // A paragraph is hard to read across a whole iPad, so it keeps a line length.
                    .frame(maxWidth: Layout.readableWidth, alignment: .leading)
            }
            Readout(parts: ["Paired " + mac.pairedAt.formatted(date: .abbreviated, time: .omitted), mac.role.displayName])
        }
        .padding(.top, 24)
    }
}

// MARK: - Toast

private struct ToastView: View {
    @Environment(CompanionStore.self) private var store

    var body: some View {
        Group {
            if let toast = store.toast {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: Theme.symbol(toast.tone)).foregroundStyle(Theme.color(toast.tone))
                    Text(toast.text).font(.inter(14)).foregroundStyle(Theme.text).fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 16).padding(.vertical, 12)
                .background(Theme.surface2, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(Theme.line))
                .frame(maxWidth: Layout.readableWidth)
                .padding(.horizontal, Theme.gutter)
                .padding(.bottom, 12)
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .id(toast.id)
                .task(id: toast.id) {
                    try? await Task.sleep(for: .seconds(4))
                    if store.toast?.id == toast.id { store.toast = nil }
                }
                .onTapGesture { store.toast = nil }
            }
        }
        .animation(.spring(duration: 0.35), value: store.toast)
    }
}

#if DEBUG
#Preview("Cart A · Controller") {
    NavigationStack { StatusView() }
        .environment(CompanionStore.preview())
        .preferredColorScheme(.dark)
}

#Preview("Cart B · Viewer, mid-backup") {
    NavigationStack { StatusView() }
        .environment(CompanionStore.preview(selecting: DemoMacs.cartB))
        .preferredColorScheme(.dark)
}

#Preview("iPad mini, landscape", traits: .fixedLayout(width: 1133, height: 744)) {
    NavigationStack { StatusView() }
        .environment(CompanionStore.preview())
        .preferredColorScheme(.dark)
}
#endif
