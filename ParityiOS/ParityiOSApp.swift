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
                    do {
                        try store.pair(with: PairingInvitation(url: url))
                    } catch CompanionError.invitationExpired {
                        store.toast = .init(text: "That pairing code has expired. Show a new one on the Mac.", tone: .warning)
                    } catch {
                        store.toast = .init(text: "Couldn't pair from that link: \(error.localizedDescription)", tone: .warning)
                    }
                }
        }
    }
}

struct RootView: View {
    @Environment(CompanionStore.self) private var store
    @Environment(\.scenePhase) private var scenePhase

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
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active:
                store.resumeNetworking()
            case .background:
                store.suspendNetworking()
            default:
                break
            }
        }
    }
}
