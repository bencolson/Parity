import ParityCompanionProtocol
import SwiftUI
import UIKit
import UserNotifications

/// Paired Macs, which alerts to receive, and about.
struct SettingsSheet: View {
    @Environment(CompanionStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var notificationsAllowed: Bool?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 36) {
                    SectionBlock(index: 1, title: "Macs") {
                        Panel(padding: 0) {
                            ForEach(Array(store.macs.enumerated()), id: \.element.id) { index, mac in
                                if index > 0 { Hairline().padding(.leading, 14) }
                                macRow(mac)
                            }
                        }
                        if !store.hasDemo {
                            Button("Show the Demo Macs") { store.addDemo() }
                                .buttonStyle(.compactPill)
                        }
                    }

                    SectionBlock(index: 2, title: "Alerts") {
                        if notificationsAllowed == false {
                            // Once refused, iOS won't ask again, so the button goes to the Settings app.
                            Text("Notifications are off for Parity Squawk, so alerts from the Mac won't reach you.")
                                .font(.inter(14)).foregroundStyle(Theme.warning)
                            Button("Turn On in Settings") {
                                if let url = URL(string: UIApplication.openNotificationSettingsURLString) {
                                    UIApplication.shared.open(url)
                                }
                            }
                            .buttonStyle(.compactPill)
                        } else if notificationsAllowed == nil {
                            Button("Allow Notifications") { Task { await requestNotifications() } }
                                .buttonStyle(.compactPill)
                        }
                        Panel(padding: 0) {
                            ForEach(Array(CompanionAlertCategory.allCases.enumerated()), id: \.element) { index, category in
                                if index > 0 { Hairline().padding(.leading, 14) }
                                Toggle(isOn: Binding(get: { store.isAlertOn(category) }, set: { store.setAlert(category, on: $0) })) {
                                    VStack(alignment: .leading, spacing: 3) {
                                        HStack(spacing: 6) {
                                            Text(category.displayName).font(.inter(15, .medium)).foregroundStyle(Theme.text)
                                            if category.isTimeSensitive {
                                                Text("Time Sensitive").font(.inter(10, .medium)).foregroundStyle(Theme.warning)
                                                    .padding(.horizontal, 6).padding(.vertical, 1)
                                                    .overlay(Capsule().strokeBorder(Theme.warning.opacity(0.5)))
                                            }
                                        }
                                        Text(category.detail).font(.inter(13)).foregroundStyle(Theme.textDim)
                                    }
                                }
                                .tint(Theme.ok)
                                .padding(14)
                            }
                        }
                        Text("Alerts are encrypted on the Mac and opened on this \(Format.device). Neither Apple nor the relay can read them. Time Sensitive alerts break through Focus.")
                            .font(.inter(13)).foregroundStyle(Theme.textFaint)
                    }

                    SectionBlock(index: 3, title: "About") {
                        VStack(alignment: .leading, spacing: 10) {
                            Readout(parts: ["Version " + (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "–"),
                                            "GPL-3.0"])
                            Link("paritycapture.com", destination: URL(string: "https://paritycapture.com")!)
                            Link("Source on GitHub", destination: URL(string: "https://github.com/bencolson/Parity")!)
                        }
                        .font(.inter(15))
                        .foregroundStyle(Theme.text)
                    }
                }
                .readableWidth()
                .padding(.horizontal, Theme.gutter)
                .padding(.vertical, 12)
            }
            .screenBackground()
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .task { await checkNotifications() }
        }
        .presentationBackground(Theme.background)
    }

    private func macRow(_ mac: PairedMac) -> some View {
        HStack(spacing: 12) {
            Image(systemName: Theme.symbol(store.snapshot(for: mac)?.overallTone ?? .neutral))
                .foregroundStyle(Theme.color(store.snapshot(for: mac)?.overallTone ?? .neutral))
            VStack(alignment: .leading, spacing: 2) {
                MacNameField(mac: mac)
                Readout(parts: [mac.role.displayName, store.connection(for: mac).label])
            }
            Spacer()
            Menu {
                Button(mac.isDemo ? "Remove Demo Mac" : "Unpair", role: .destructive) { store.remove(mac) }
            } label: {
                Image(systemName: "ellipsis.circle").foregroundStyle(Theme.textDim).font(.system(size: 18))
            }
            .accessibilityLabel("Options for \(mac.name)")
        }
        .padding(14)
    }

    private func checkNotifications() async {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral: notificationsAllowed = true
        case .denied: notificationsAllowed = false
        default: notificationsAllowed = nil
        }
    }

    private func requestNotifications() async {
        await NotificationPermission.request()
        await checkNotifications()
    }
}

/// The Mac's name, edited in place: tap it and type.
private struct MacNameField: View {
    @Environment(CompanionStore.self) private var store
    var mac: PairedMac
    @State private var name = ""
    @FocusState private var editing: Bool

    var body: some View {
        TextField("Mac name", text: $name)
            .font(.inter(16, .medium))
            .foregroundStyle(Theme.text)
            .submitLabel(.done)
            .textInputAutocapitalization(.words)
            .autocorrectionDisabled()
            .focused($editing)
            .onAppear { name = mac.name }
            .onSubmit(save)
            .onChange(of: editing) { _, isEditing in if !isEditing { save() } }
            .accessibilityLabel("Mac name")
            .accessibilityHint("Double-tap to rename")
    }

    private func save() {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { name = mac.name } else if trimmed != mac.name { store.rename(mac, to: trimmed) }
    }
}

#Preview("Settings") {
    SettingsSheet()
        .environment(CompanionStore.preview())
        .preferredColorScheme(.dark)
}
