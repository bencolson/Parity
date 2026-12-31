import ParityCompanionProtocol
import SwiftUI
import UserNotifications

/// Paired Macs, which alerts to receive, and about.
struct SettingsSheet: View {
    @Environment(CompanionStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var notificationsAllowed: Bool?
    @State private var renaming: PairedMac?
    @State private var newName = ""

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
                            Text("Notifications are off for Parity. Turn them on in the Settings app to get alerts.")
                                .font(.inter(14)).foregroundStyle(Theme.warning)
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
                        Text("Alerts are encrypted on the Mac and opened on this iPhone. Neither Apple nor the relay can read them. Time Sensitive alerts break through Focus.")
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
                .padding(.horizontal, Theme.gutter)
                .padding(.vertical, 12)
            }
            .screenBackground()
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .alert("Rename Mac", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
                TextField("Name", text: $newName)
                Button("Save") { if let mac = renaming { store.rename(mac, to: newName) } }
                Button("Cancel", role: .cancel) {}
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
                Text(mac.name).font(.inter(16, .medium)).foregroundStyle(Theme.text)
                Readout(parts: [mac.role.displayName, store.connection(for: mac).label])
            }
            Spacer()
            Menu {
                if !mac.isDemo {
                    Button("Rename…") { newName = mac.name; renaming = mac }
                }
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
        let granted = (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])) ?? false
        notificationsAllowed = granted
    }
}
