import SwiftUI
import ParityCore

struct SettingsView: View {
    var body: some View {
        TabView {
            GeneralSettingsView()
                .tabItem { Label("General", systemImage: "gearshape") }
            BackupSettingsView()
                .tabItem { Label("Backups", systemImage: "externaldrive") }
            VerificationSettingsView()
                .tabItem { Label("Verification", systemImage: "checkmark.shield") }
            UpdateSettingsView()
                .tabItem { Label("Updates", systemImage: "arrow.down.circle") }
        }
        .frame(width: 480)
    }
}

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
            } footer: {
                Text("Notify when incomplete transfers are found or a card finishes scanning.")
            }

            Section {
                Toggle("Follow active Capture One session", isOn: $settings.followCaptureOne)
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
                    HStack(spacing: 8) {
                        Image(systemName: "externaldrive")
                            .foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(dest.volumeName)
                            Text(dest.backupURL.path)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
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
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.borderless)
                        .help("Remove Backup")
                    }
                }
                if let session = model.activeSession {
                    Button("Add Backup for \(session.name)…") {
                        model.addBackupDestination(for: session)
                    }
                }
            } header: {
                Text("Destinations")
            } footer: {
                Text("Verify Only checks existing copies without modifying the drive. Sync performs a strict one-way sync from the primary session, moving renamed files in place without re-copying.")
            }

            Section {
                Toggle("Continue backups when shooting pauses", isOn: $settings.autoSyncBackups)
                    .onChange(of: settings.autoSyncBackups) { _, _ in model.invalidateBackupPreviews() }
                Toggle("Sync multiple drives simultaneously", isOn: $settings.syncBackupsSimultaneously)
                Toggle("Suggest folders for new sessions on known drives", isOn: $settings.suggestPatternBackups)
                Toggle("Keep transfer logs on backup drives", isOn: $settings.keepTransferLogsOnBackups)
            } header: {
                Text("Continuing Backups")
            } footer: {
                Text("Copies the full session except Capture One preview caches, skips incomplete wireless transfers, and resumes large files if interrupted. Starts after \(Int(AppModel.autoVerifyIdleDelay / 60)) minutes without activity and pauses immediately when shooting resumes. Transfer logs on backup drives go in _Parity/Logs, so the record of what was copied travels with the drive.")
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

            Section {
                Toggle("Check backup checksums when shooting pauses", isOn: $settings.hashVerifyBackups)
            } header: {
                Text("Verification")
            } footer: {
                Text("Compares CR3 copies byte-for-byte with xxHash64 while idle. Files copied by Parity are verified automatically during transfer.")
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
    }
}

struct VerificationSettingsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var settings = model.settings
        Form {
            Section {
                Picker("Transfer grace period", selection: $settings.proxyGracePeriod) {
                    Text("30 seconds").tag(30.0)
                    Text("90 seconds").tag(90.0)
                    Text("2 minutes").tag(120.0)
                    Text("3 minutes").tag(180.0)
                    Text("5 minutes").tag(300.0)
                }
                .onChange(of: settings.proxyGracePeriod) { _, _ in model.refreshDerived() }

                Toggle("Warn about dropped frames", isOn: $settings.detectDroppedFrames)
                    .onChange(of: settings.detectDroppedFrames) { _, _ in model.refreshDerived() }
            } header: {
                Text("Wireless Transfers")
            } footer: {
                Text("Waits for the grace period before flagging unreplaced proxies, and checks Canon frame numbers per camera for frames that never arrived.")
            }

            Section {
                Toggle("Verify checksums for all card frames", isOn: $settings.hashVerifyAll)
            } header: {
                Text("Integrity")
            } footer: {
                Text("Compares CR3 files byte-for-byte against card copies during card scans. Repaired and recovered files are always verified.")
            }

            Section {
                Toggle("Refresh previews for repaired files", isOn: $settings.regeneratePreviews)
            } header: {
                Text("Capture One")
            } footer: {
                Text("Clears cached previews for repaired files after Capture One quits. Adjustments and ratings are never modified.")
            }

            Section {
                Toggle("Flag non-CR3 media on cards", isOn: $settings.flagNonCR3Media)
                Toggle("Allow clearing verified frames from cards", isOn: $settings.allowCardDeletion)
                Toggle("Verify checksums before deleting", isOn: $settings.hashBeforeDelete)
                    .disabled(!settings.allowCardDeletion)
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
                Text("Memory Cards")
            } footer: {
                Text("Scans the entire card (including video folders such as CRM) for non-CR3 media before marking it safe to format. When card clearing is off, cards are read-only. Resetting skipped cards asks for previously skipped cards again. Dismissed camera clock notices stay hidden for the current session unless that camera's clock changes.")
            }

            Section {
                Toggle("Share crash reports and diagnostics", isOn: $settings.sendDiagnostics)
                    .onChange(of: settings.sendDiagnostics) { _, on in
                        if on { Diagnostics.start(enabled: true) } else { Diagnostics.stop() }
                    }
                LabeledContent("Transfer Logs") {
                    HStack {
                        Button("Show Today's Log") { model.showTodaysLog() }
                        Button("Show All") { model.revealTransferLogs() }
                    }
                }
            } header: {
                Text("Diagnostics")
            } footer: {
                Text("File and folder names are removed before crash reports are sent. Transfer logs record every file Parity writes, one folder per day; they stay on this Mac (kept for \(AppModel.transferLogRetentionDays) days) and on your backup drives, and are never sent anywhere.")
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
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
        let updater = model.updater
        Form {
            Section {
                Toggle("Check for updates automatically", isOn: $autoCheck)
                    .onChange(of: autoCheck) { _, v in updater.automaticallyChecks = v }
                Toggle("Install updates automatically", isOn: $autoInstall)
                    .onChange(of: autoInstall) { _, v in updater.automaticallyDownloads = v }
                    .disabled(!autoCheck)
                LabeledContent("Version", value: version)
                HStack {
                    Spacer()
                    Button("Check for Updates…") { updater.checkForUpdates() }
                }
            } footer: {
                if !updater.isAvailable {
                    Text("Automatic updates are unavailable in development builds.")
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
