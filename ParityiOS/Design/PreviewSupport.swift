#if DEBUG
import Foundation
import ParityCompanionProtocol

// Sample data for Xcode Previews: a store with its own throwaway preferences, no networking, and
// the built-in demo Macs.

extension CompanionStore {
    /// `demo: true` adds Cart A (Controller) and Cart B (Viewer); `selecting` picks which one shows.
    @MainActor static func preview(demo: Bool = true, selecting macID: UUID = DemoMacs.cartA) -> CompanionStore {
        let defaults = UserDefaults(suiteName: "parity.previews.\(UUID().uuidString)")!
        let store = CompanionStore(defaults: defaults, networking: false)
        if demo {
            store.addDemo()
            store.selectedMacID = macID
        }
        return store
    }
}

enum PreviewData {
    static var cartA: CompanionSnapshot { DemoMacs.cartASnapshot(now: Date(), sync: nil) }
    static var cartAMac: PairedMac { DemoMacs.macs[0] }
    /// Cart A's Shuttle drive, which is on a Safety Hold.
    static var heldBackup: CompanionSnapshot.Backup { cartA.backups.first { $0.issue != nil }! }
}
#endif
