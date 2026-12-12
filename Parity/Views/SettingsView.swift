import SwiftUI
import ParityCore

struct SettingsView: View {
    var body: some View {
        TabView {
            GeneralSettings().tabItem { Label("General", systemImage: "gearshape") }
            SafetySettings().tabItem { Label("Verification", systemImage: "checkmark.shield") }
            UpdateSettings().tabItem { Label("Updates", systemImage: "arrow.down.circle") }
        }
        .frame(width: 500)
        .padding(20)
    }
}

private struct GeneralSettings: View {
    @Environment(AppModel.self) private var model
    @State private var launchAtLogin = LaunchAtLogin.isEnabled

    var body: some View {
        @Bindable var settings = model.settings
        Form {
            Toggle("Launch Parity at login", isOn: $launchAtLogin)
                .onChange(of: launchAtLogin) { _, on in LaunchAtLogin.set(on) }
            Toggle("Notify about proxy files and card results", isOn: $settings.notify)

            Section("Sessions") {
                Toggle("Follow the session open in Capture One", isOn: $settings.followCaptureOne)
                if let s = model.c1Session {
                    Text("Following \(s.name)").font(.caption).foregroundStyle(.secondary)
                }
                ForEach(settings.projectRoots, id: \.self) { url in
                    HStack {
                        Image(systemName: "folder")
                        Text(url.path).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Button { model.removeProjectRoot(url) } label: { Image(systemName: "minus.circle") }
                            .buttonStyle(.borderless)
                    }
                }
                Button("Add Project Folder…") { model.addProjectRoot() }
                Text("A project folder can hold several shoot-day sessions; cards are matched across all of them. Card files from days not in any session are ignored.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .formStyle(.grouped)
    }
}

private struct SafetySettings: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var settings = model.settings
        Form {
            Section {
                Toggle("xxHash64-verify every shot against its card copy", isOn: $settings.hashVerifyAll)
                Text("Off: a structurally valid CR3 with matching capture identity counts as complete. Rebuilt and recovered files are always xxHash64-verified.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Section("Capture One") {
                Toggle("Regenerate previews of rebuilt files", isOn: $settings.regeneratePreviews)
                Text("Clears Capture One's cached proxy previews (.cop/.cot/.cof) for rebuilt files, after Capture One quits. Adjustments (.cos) are never touched.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Section("Cards") {
                Toggle("Offer to delete verified shots from cards", isOn: $settings.allowCardDeletion)
                Toggle("xxHash64-compare before deleting", isOn: $settings.hashBeforeDelete)
                    .disabled(!settings.allowCardDeletion)
                Text("Otherwise Parity never writes to a card.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Diagnostics") {
                Toggle("Send crash reports and diagnostics", isOn: $settings.sendDiagnostics)
                    .onChange(of: settings.sendDiagnostics) { _, on in
                        if on { Diagnostics.start(enabled: true) } else { Diagnostics.stop() }
                    }
                Text("File and folder paths are removed before anything is sent.")
                    .font(.caption).foregroundStyle(.secondary)
                Button("Show Audit Log") { model.revealAuditLog() }
            }
        }
        .formStyle(.grouped)
    }
}

private struct UpdateSettings: View {
    @Environment(AppModel.self) private var model
    @State private var autoCheck = true
    @State private var autoInstall = true

    var body: some View {
        let updater = model.updater
        Form {
            Toggle("Check for updates automatically", isOn: $autoCheck)
                .onChange(of: autoCheck) { _, v in updater.automaticallyChecks = v }
            Toggle("Install updates automatically", isOn: $autoInstall)
                .onChange(of: autoInstall) { _, v in updater.automaticallyDownloads = v }
                .disabled(!autoCheck)
            HStack {
                Text("Version \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?")")
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Check Now") { updater.checkForUpdates() }
            }
            if !updater.isAvailable {
                Text("Updates are disabled in this build (no Sparkle signing key).")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .disabled(!updater.isAvailable)
        .onAppear {
            autoCheck = updater.automaticallyChecks
            autoInstall = updater.automaticallyDownloads
        }
    }
}
