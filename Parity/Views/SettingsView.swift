import SwiftUI
import ParityCore

struct GeneralSettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var launchAtLogin = LaunchAtLogin.isEnabled

    var body: some View {
        @Bindable var settings = model.settings
        Form {
            Section {
                Toggle("Open at login", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { _, on in LaunchAtLogin.set(on) }
                Toggle("Show notifications", isOn: $settings.notify)
                Toggle("Play sound for critical alerts", isOn: $settings.playAlertSounds)
            } footer: {
                Text("Notify when incomplete transfers are found or a card finishes scanning. Critical alerts (wrong session open, backup-only captures, checksum mismatches, slow or full drives) play a sound even when Focus hides notifications.")
            }

            Section {
                Toggle("Follow active Capture One session", isOn: $settings.followCaptureOne)
                    .onChange(of: settings.followCaptureOne) { _, _ in
                        Task { await model.rescanProject() }
                    }
                if let s = model.c1Session {
                    LabeledContent("Active Session", value: s.name)
                }
                ForEach(settings.projectRoots, id: \.self) { url in
                    HStack(spacing: 8) {
                        Image(systemName: "folder")
                            .foregroundStyle(.secondary)
                        Text(url.path)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        Button {
                            model.removeProjectRoot(url)
                        } label: {
                            Image(systemName: "minus.circle")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.borderless)
                        .help("Remove Folder")
                    }
                }
                Button("Add Folder…") { model.addProjectRoot() }
            } header: {
                Text("Sessions")
            } footer: {
                Text("Parity matches cards across all sessions in these folders and ignores files from other shoot days.")
            }

            Section {
                Picker("Recovery destination", selection: $settings.recoverToNeighborFolder) {
                    Text("Capture/Recovered").tag(false)
                    Text("Neighboring Capture folder").tag(true)
                }
            } header: {
                Text("Recovery")
            } footer: {
                Text("Neighboring folder places recovered frames alongside nearby frames from the same camera, falling back to Capture/Recovered.")
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear { launchAtLogin = LaunchAtLogin.isEnabled }
    }
}

struct BackupSettingsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var settings = model.settings
        Form {
            Section {
                if settings.backupDestinations.isEmpty {
                    Text("No backup destinations configured.")
                        .foregroundStyle(.secondary)
                }
                ForEach(settings.backupDestinations) { dest in
                    let eligibility = model.clientDriveEligibility(for: dest)
                    let removeCheck = model.canModifyRegularBackup(dest, actionDescription: "remove")
                    let convertCheck = model.canModifyRegularBackup(dest, actionDescription: "convert to a client drive")
                    let toggleDisabled = !dest.isClientDrive && (!eligibility.isEligible || !convertCheck.allowed)
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 8) {
                            if dest.isClientDrive {
                                ClientDriveGiftIcon(active: true)
                            } else {
                                Image(systemName: "externaldrive")
                                    .foregroundStyle(.secondary)
                            }
                            VStack(alignment: .leading, spacing: 1) {
                                HStack(spacing: 6) {
                                    Text(dest.volumeName)
                                    if dest.isClientDrive {
                                        Text("Client Drive")
                                            .font(.caption2.weight(.medium))
                                            .foregroundStyle(Color.pink)
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .background(Color.pink.opacity(0.14), in: Capsule())
                                    }
                                }
                                Text(dest.backupURL.path)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                if model.backupStatuses.first(where: { $0.id == dest.id })?.isWholeDrive == true {
                                    Text("This is the whole drive. Remove it and add the drive again to use a folder for this session.")
                                        .font(.caption)
                                        .foregroundStyle(.orange)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                if model.backupStatuses.first(where: { $0.id == dest.id })?.isOnSessionDrive == true {
                                    Text("On the same drive as the session. It won’t protect against that drive failing or being lost.")
                                        .font(.caption)
                                        .foregroundStyle(.orange)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            Spacer(minLength: 8)
                            Picker("", selection: Binding(
                                get: { dest.syncMode },
                                set: { model.setBackupSyncMode(dest, mode: $0) }
                            )) {
                                Text("Verify Only").tag(BackupSyncMode.verifyOnly)
                                Text("Sync").tag(BackupSyncMode.sync)
                            }
                            .labelsHidden()
                            .pickerStyle(.menu)
                            .frame(width: 108)
                            .disabled(dest.isClientDrive)
                            if model.hasBackupArchive(for: dest) {
                                Button {
                                    model.revealBackupArchive(for: dest)
                                } label: {
                                    Image(systemName: "archivebox")
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.borderless)
                                .help("Reveal _Parity Archive in Finder")
                            }
                            Button {
                                model.removeBackupDestination(dest)
                            } label: {
                                Image(systemName: "minus.circle")
                                    .foregroundStyle(removeCheck.allowed ? Color.secondary : Color.secondary.opacity(0.35))
                            }
                            .buttonStyle(.borderless)
                            .disabled(!removeCheck.allowed)
                            .help(removeCheck.reason ?? "Remove Backup")
                        }
                        HStack(spacing: 8) {
                            Toggle("Client Drive", isOn: Binding(
                                get: { dest.isClientDrive },
                                set: { model.setBackupRole(dest, role: $0 ? .client : .regular) }
                            ))
                            .toggleStyle(.checkbox)
                            .font(.caption)
                            .disabled(toggleDisabled)
                            if dest.isClientDrive {
                                Text("Clean deliverable copy — no _Parity archive, previews included, Trash excluded.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            } else if let reason = eligibility.reason ?? convertCheck.reason {
                                Text(reason)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .padding(.leading, 22)
                    }
                }
                if let session = model.activeSession {
                    Button("Add Backup for \(session.name)…") {
                        model.addBackupDestination(for: session)
                    }
                }
                Picker("New backups", selection: $settings.newBackupMode) {
                    Text("Ask Each Time").tag("")
                    Text("Sync").tag(BackupSyncMode.sync.rawValue)
                    Text("Verify Only").tag(BackupSyncMode.verifyOnly.rawValue)
                }
            } header: {
                Text("Destinations")
            } footer: {
                Text("Verify Only checks existing copies without modifying the drive. Sync performs a strict one-way sync from the primary session, moving renamed files in place without re-copying. New backups uses this choice for each backup you add, instead of asking.")
            }

            Section {
                Toggle("Continue backups when shooting pauses", isOn: $settings.autoSyncBackups)
                    .onChange(of: settings.autoSyncBackups) { _, _ in
                        model.invalidateBackupPreviews()
                        model.scheduleIdleBackupTimer()
                    }
                Picker("Start backups after shooting pauses for", selection: $settings.autoBackupIdleDelay) {
                    ForEach(BackupIdleDelay.presets, id: \.self) { seconds in
                        Text(BackupIdleDelay.formatted(seconds)).tag(seconds)
                    }
                }
                .disabled(!settings.autoSyncBackups && !settings.hashVerifyBackups)
                .onChange(of: settings.autoBackupIdleDelay) { _, _ in model.scheduleIdleBackupTimer() }
                Toggle("Include Capture One preview caches", isOn: $settings.includeCaptureOneCaches)
                    .onChange(of: settings.includeCaptureOneCaches) { _, _ in
                        model.invalidateBackupPreviews()
                        Task { await model.refreshBackups(verifyHash: false) }
                    }
            } header: {
                Text("Automatic Backups")
            } footer: {
                Text("By default, Parity skips Capture One preview caches (.cop, .cot, .cof) because they regenerate automatically and slow down backups. Turn on Include Capture One preview caches to copy them too. Incomplete wireless transfers are always skipped, large files resume if interrupted, and backups start after \(BackupIdleDelay.formatted(model.autoVerifyIdleDelay)) without activity and pause immediately when shooting resumes.")
            }

            Section {
                Toggle("Archive removed files to _Parity", isOn: $settings.archiveRemovedBackupFiles)
                    .onChange(of: settings.archiveRemovedBackupFiles) { _, _ in model.invalidateBackupPreviews() }
                Toggle("Keep previous versions of replaced files", isOn: $settings.archiveReplacedBackupFiles)
                    .onChange(of: settings.archiveReplacedBackupFiles) { _, _ in model.invalidateBackupPreviews() }
            } header: {
                Text("Removed & Replaced Files")
            } footer: {
                Text("Moves removed or overwritten files into _Parity/<timestamp>/ inside the backup session instead of deleting them permanently. Archived files are never removed automatically.")
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxHeight: .infinity, alignment: .top)
    }
}

struct VerificationSettingsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var settings = model.settings
        Form {
            Section {
                Toggle("Warn about dropped frames", isOn: $settings.detectDroppedFrames)
                    .onChange(of: settings.detectDroppedFrames) { _, _ in model.refreshDerived() }
                Toggle("Verify checksums for all card frames", isOn: $settings.hashVerifyAll)
                Toggle("Check backup checksums when shooting pauses", isOn: $settings.hashVerifyBackups)
                    .onChange(of: settings.hashVerifyBackups) { _, _ in model.scheduleIdleBackupTimer() }
                Toggle("Flag non-CR3 media on cards", isOn: $settings.flagNonCR3Media)
            } header: {
                Text("Checks")
            } footer: {
                Text("Checks each camera’s shot counter for frames that never arrived, verifies copies byte-for-byte with xxHash64, and scans the entire card (including video folders such as CRM) for non-CR3 media before marking it safe to format. Repaired, recovered, and Parity-copied files are always verified.")
            }

            Section {
                Toggle("Allow clearing verified frames from cards", isOn: $settings.allowCardDeletion)
            } header: {
                Text("Card Clearing")
            } footer: {
                Text("When card clearing is off, memory cards are read-only. Clearing always checks the session copy from disk and requires at least one connected, verified backup.")
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxHeight: .infinity, alignment: .top)
    }
}

struct UpdateSettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var autoCheck = true
    @State private var autoInstall = true

    private var version: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—"
    }

    var body: some View {
        @Bindable var settings = model.settings
        let updater = model.updater
        Form {
            Section {
                Toggle("Check for updates automatically", isOn: $autoCheck)
                    .onChange(of: autoCheck) { _, v in updater.automaticallyChecks = v }
                Toggle("Install updates automatically", isOn: $autoInstall)
                    .onChange(of: autoInstall) { _, v in updater.automaticallyDownloads = v }
                    .disabled(!autoCheck)
                Toggle("Receive beta updates", isOn: $settings.receiveBetaUpdates)
                LabeledContent("Version", value: version)
                HStack {
                    Spacer()
                    Button("Check for Updates…") { updater.checkForUpdates() }
                }
            } footer: {
                if !updater.isAvailable {
                    Text("Automatic updates are unavailable in development builds.")
                } else {
                    Text("Beta updates include pre-release builds for testing. Turn off to return to stable releases on the next update.")
                }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
        .disabled(!updater.isAvailable)
        .onAppear {
            autoCheck = updater.automaticallyChecks
            autoInstall = updater.automaticallyDownloads
        }
    }
}

struct AdvancedSettingsView: View {
    private enum SectionTab: Hashable {
        case options
        case transferSpeed
    }

    var onSectionChange: (() -> Void)? = nil

    @Environment(AppModel.self) private var model
    @State private var section: SectionTab = .options

    var body: some View {
        @Bindable var settings = model.settings
        VStack(spacing: 0) {
            Picker("", selection: $section) {
                Text("Options").tag(SectionTab.options)
                Text("Transfer Speed").tag(SectionTab.transferSpeed)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 20)
            .padding(.top, 14)
            .padding(.bottom, 2)
            .onChange(of: section) { _, _ in
                onSectionChange?()
            }

            Form {
                if section == .options {
                    Section {
                        Toggle("Sync multiple drives simultaneously", isOn: $settings.syncBackupsSimultaneously)
                        Toggle("Suggest folders for new sessions on known drives", isOn: $settings.suggestPatternBackups)
                            .onChange(of: settings.suggestPatternBackups) { _, _ in
                                Task { await model.refreshBackups(verifyHash: false) }
                            }
                        Toggle("Offer newly formatted drives as backups", isOn: $settings.offerFreshDrives)
                            .onChange(of: settings.offerFreshDrives) { _, _ in
                                Task { await model.refreshBackups(verifyHash: false) }
                            }
                        Picker("Drives of at least", selection: $settings.freshDriveMinimumGB) {
                            Text("250 GB").tag(250)
                            Text("500 GB").tag(500)
                            Text("1 TB").tag(1000)
                            Text("2 TB").tag(2000)
                            Text("4 TB").tag(4000)
                        }
                        .disabled(!settings.offerFreshDrives)
                        Toggle("Keep transfer logs on backup drives", isOn: $settings.keepTransferLogsOnBackups)
                    } header: {
                        Text("Backup Automation")
                    } footer: {
                        Text("Transfer logs on backup drives go in _Parity/Logs so the record of what was copied travels with the drive. Newly formatted drives erased in Disk Utility are offered as backups for the active session.")
                    }

                    Section {
                        Picker("Transfer grace period", selection: $settings.proxyGracePeriod) {
                            Text("30 seconds").tag(30.0)
                            Text("90 seconds").tag(90.0)
                            Text("2 minutes").tag(120.0)
                            Text("3 minutes").tag(180.0)
                            Text("5 minutes").tag(300.0)
                        }
                        .onChange(of: settings.proxyGracePeriod) { _, _ in model.refreshDerived() }
                        Toggle("Refresh previews for repaired files", isOn: $settings.regeneratePreviews)
                        LabeledContent("Skipped cards") {
                            Button("Reset Skipped Cards") { model.restoreSkippedVerification() }
                                .disabled(!model.hasWaivedFrames)
                        }
                        LabeledContent("Camera clock notices") {
                            Button(model.hiddenClockNoteCount > 0 ? "Show \(model.hiddenClockNoteCount) Hidden" : "Show Clock Notices") {
                                model.restoreClockNotes()
                            }
                            .disabled(model.hiddenClockNoteCount == 0)
                        }
                    } header: {
                        Text("Fine-Tuning & Resets")
                    } footer: {
                        Text("Waits for the grace period before flagging unreplaced proxies, and clears cached Capture One previews for repaired files after Capture One quits without modifying adjustments or ratings.")
                    }

                    Section {
                        Toggle("Share crash reports and diagnostics", isOn: $settings.sendDiagnostics)
                            .onChange(of: settings.sendDiagnostics) { _, on in
                                if on { Diagnostics.start(enabled: true) } else { Diagnostics.stop() }
                            }
                        LabeledContent("Transfer Logs") {
                            HStack {
                                Button("Show Today’s Log") { model.showTodaysLog() }
                                Button("Show All") { model.revealTransferLogs() }
                            }
                        }
                    } header: {
                        Text("Diagnostics & Logs")
                    } footer: {
                        Text("Includes anonymous release-health session counts; file paths and known media or session filenames are stripped before crash reports are sent. Local transfer logs are kept for \(AppModel.transferLogRetentionDays) days and are never sent anywhere.")
                    }
                } else {
                    Section {
                        Picker("Treat as small", selection: $settings.smallFileLimitKB) {
                            Text("Automatic").tag(0)
                            Divider()
                            Text("Under 512 KB").tag(512)
                            Text("Under 1 MB").tag(1024)
                            Text("Under 2 MB").tag(2048)
                            Text("Under 4 MB").tag(4096)
                        }
                        Picker("Files copied at once", selection: $settings.smallFileWorkers) {
                            Text("Automatic").tag(0)
                            Divider()
                            ForEach([1, 2, 4, 6, 8, 12], id: \.self) { Text("\($0)").tag($0) }
                        }
                        Picker("Files per batch", selection: $settings.smallFileBatch) {
                            Text("Automatic").tag(0)
                            Divider()
                            ForEach([16, 32, 64, 128, 256], id: \.self) { Text("\($0)").tag($0) }
                        }
                    } header: {
                        Text("Small Files")
                    } footer: {
                        Text("Adjustments, sidecars and thumbnails. Automatic treats files under 2 MB as small, in batches of 64, and copies 6 at once to an SSD, 3 to a network drive and 1 to a hard disk. More at once can slow a hard disk down.")
                    }

                    Section {
                        Picker("Block size", selection: $settings.largeFileBlockMB) {
                            Text("Automatic").tag(0)
                            Divider()
                            ForEach([2, 4, 8, 16, 32], id: \.self) { Text("\($0) MB").tag($0) }
                        }
                        Picker("Check each copy", selection: $settings.largeFileVerifyOrder) {
                            Text("Automatic").tag(0)
                            Divider()
                            Text("While the next file copies").tag(1)
                            Text("Before the next file starts").tag(2)
                        }
                    } header: {
                        Text("Large Files")
                    } footer: {
                        Text("Raw files and video. Automatic uses 8 MB blocks for an SSD, 16 MB for a hard disk and 4 MB for a network drive. Blocks over 4 MB are used only when a backup includes a file of 32 MB or more. Checking before the next file starts is gentler on hard disks.")
                    }

                    Section {
                        HStack {
                            Spacer()
                            Button("Reset to Automatic") { settings.resetSyncTuning() }
                                .disabled(settings.syncTuning == IoTuningOverrides())
                        }
                    } footer: {
                        Text("These apply to every backup drive from the next backup, and only affect speed. Every copy is still verified.")
                    }
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
        }
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxHeight: .infinity, alignment: .top)
    }
}

struct AboutSettingsView: View {
    private static let repository = "https://github.com/bencolson/Parity"

    private func info(_ key: String) -> String { Bundle.main.infoDictionary?[key] as? String ?? "—" }

    var body: some View {
        Form {
            Section {
                HStack(spacing: 14) {
                    Image(nsImage: NSApp.applicationIconImage)
                        .resizable()
                        .frame(width: 64, height: 64)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Parity")
                            .font(.title2.weight(.semibold))
                        Text("Version \(info("CFBundleShortVersionString")) (\(info("CFBundleVersion")))")
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                        Text(info("NSHumanReadableCopyright"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 4)
            } footer: {
                Text("Checks that every frame on your camera cards reached the Capture One session intact, and keeps backup drives verified and in sync.")
            }

            Section {
                link("Website", "GitHub", "")
                link("What’s new", "Release Notes", "/releases")
                link("Problems and ideas", "Open an Issue", "/issues/new")
                link("License", "GPL-3.0", "/blob/main/LICENSE")
            } footer: {
                Text("Parity is open source. It uses Sparkle for updates and Sentry for crash reports.")
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private func link(_ label: String, _ title: String, _ path: String) -> some View {
        if let url = URL(string: Self.repository + path) {
            LabeledContent(label) { Link(title, destination: url) }
        }
    }
}

#if DEBUG
#Preview("General") { GeneralSettingsView().environment(AppModel.preview()) }
#Preview("Backups") { BackupSettingsView().environment(AppModel.preview()) }
#Preview("Verification") { VerificationSettingsView().environment(AppModel.preview()) }
#Preview("Updates") { UpdateSettingsView().environment(AppModel.preview()) }
#Preview("Advanced") { AdvancedSettingsView().environment(AppModel.preview()) }
#Preview("About") { AboutSettingsView().environment(AppModel.preview()) }
#endif
