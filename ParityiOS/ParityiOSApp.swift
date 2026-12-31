import ParityCompanionProtocol
import SwiftUI

@main
struct ParityiOSApp: App {
    @State private var store = CompanionStore()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(store)
                .preferredColorScheme(.dark)
                .tint(Theme.text)
                .onOpenURL { url in
                    // A pairing link opened from the Camera app or a message.
                    if let invitation = try? PairingInvitation(url: url) {
                        _ = try? store.pair(with: invitation)
                    }
                }
        }
    }
}

struct RootView: View {
    @Environment(CompanionStore.self) private var store

    var body: some View {
        Group {
            if store.macs.isEmpty {
                WelcomeView()
            } else {
                NavigationStack { StatusView() }
            }
        }
        .animation(.easeOut(duration: 0.3), value: store.macs.isEmpty)
        .task { await NotificationPermission.requestOnFirstLaunch() }
    }
}
