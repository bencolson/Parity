import SwiftUI
import ParityCore

struct SettingsView: View {
    var body: some View {
        TabView {
            GeneralSettingsView()
                .tabItem { Label("General", systemImage: "gearshape") }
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
                Toggle("Verify checksums for all frames", isOn: $settings.hashVerifyAll)
            } header: {
                Text("Integrity")
            } footer: {
                Text("Compares every frame byte-for-byte with its card copy before marking a card safe to format. Repaired and recovered files are always verified.")
            }

            Section {
                Toggle("Refresh previews for repaired files", isOn: $settings.regeneratePreviews)
            } header: {
                Text("Capture One")
            } footer: {
                Text("Clears cached previews for repaired files after Capture One quits. Adjustments and ratings are never modified.")
            }

            Section {
                Toggle("Allow clearing verified frames from cards", isOn: $settings.allowCardDeletion)
                Toggle("Verify checksums before deleting", isOn: $settings.hashBeforeDelete)
                    .disabled(!settings.allowCardDeletion)
            } header: {
                Text("Memory Cards")
            } footer: {
                Text("When disabled, Parity treats memory cards as read-only.")
            }

            Section {
                Toggle("Share crash reports and diagnostics", isOn: $settings.sendDiagnostics)
                    .onChange(of: settings.sendDiagnostics) { _, on in
                        if on { Diagnostics.start(enabled: true) } else { Diagnostics.stop() }
                    }
                LabeledContent("Audit Log") {
                    Button("Reveal in Finder") { model.revealAuditLog() }
                }
            } header: {
                Text("Diagnostics")
            } footer: {
                Text("File and folder names are removed before crash reports are sent.")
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
