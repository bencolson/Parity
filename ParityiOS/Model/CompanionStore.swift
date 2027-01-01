import Foundation
import Observation
import ParityCompanionProtocol
import UIKit

/// Everything the app shows: paired Macs, their latest snapshots, and alert choices.
///
/// Real Macs are reached over the local network or the relay once the Mac side ships; until a Mac
/// has answered, it shows as "Not connected". The demo Macs are driven locally by `runDemo()`.
@MainActor
@Observable
final class CompanionStore {
    private(set) var macs: [PairedMac] = []
    var selectedMacID: UUID? {
        didSet { defaults.set(selectedMacID?.uuidString, forKey: Keys.selected) }
    }
    private(set) var snapshots: [UUID: CompanionSnapshot] = [:]
    private(set) var connections: [UUID: MacConnection] = [:]
    /// Local Network access is off for Squawk, so no Mac on the network can be found.
    private(set) var localNetworkDenied = false
    /// The answer to the last command, shown briefly at the bottom of the screen.
    var toast: Toast?
    /// Alert categories switched off on this iPhone.
    private(set) var mutedAlerts: Set<CompanionAlertCategory> = []

    struct Toast: Identifiable, Equatable {
        let id = UUID()
        var text: String
        var tone: CompanionTone
    }

    private let defaults: UserDefaults
    private var localClient: LocalNetworkClient?
    private var demoTask: Task<Void, Never>?
    // Demo state.
    private var demoSyncA: CompanionSnapshot.SyncProgress?
    private var demoFractionB = 0.42

    private enum Keys {
        static let macs = "companion.pairedMacs"
        static let selected = "companion.selectedMac"
        static let muted = "companion.mutedAlerts"
        static let deviceID = "companion.deviceID"
    }

    /// `networking: false` skips looking for Macs on the network (previews).
    init(defaults: UserDefaults = .standard, networking: Bool = true) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Keys.macs), let saved = try? JSONDecoder().decode([PairedMac].self, from: data) {
            macs = saved
        }
        if let raw = defaults.stringArray(forKey: Keys.muted) {
            mutedAlerts = Set(raw.compactMap(CompanionAlertCategory.init(rawValue:)))
        } else {
            mutedAlerts = Set(CompanionAlertCategory.allCases.filter { !$0.isOnByDefault })
        }
        selectedMacID = defaults.string(forKey: Keys.selected).flatMap(UUID.init(uuidString:)) ?? macs.first?.id
        for mac in macs { connections[mac.id] = mac.isDemo ? .demo : .waiting }
        if macs.contains(where: \.isDemo) { startDemo() }
        if networking { startLocalClient() }
    }

    private func startLocalClient() {
        let client = LocalNetworkClient(deviceID: deviceID)
        client.macsProvider = { [weak self] in self?.macs ?? [] }
        client.onConnectionChanged = { [weak self] macID, state in
            self?.connections[macID] = state
        }
        client.onLocalNetworkDenied = { [weak self] denied in
            self?.localNetworkDenied = denied
        }
        client.onPairingAccepted = { [weak self] macID, ack in
            guard let self, let idx = self.macs.firstIndex(where: { $0.id == macID }) else { return }
            let wasPending = self.macs[idx].pendingRequest != nil
            self.macs[idx].pendingRequest = nil
            self.macs[idx].pendingRelayToken = nil
            if !ack.macName.isEmpty { self.macs[idx].name = ack.macName }
            if let role = ack.role { self.macs[idx].role = role }
            self.save()
            if wasPending {
                self.toast = Toast(text: "Connected to \(self.macs[idx].name).", tone: .ok)
            }
        }
        client.onPairingRejected = { [weak self] macID, error in
            // The request can reach the Mac both locally and through the relay. Once one copy has
            // been accepted, the other is refused because the code is used up: that isn't news.
            guard let self, let idx = self.macs.firstIndex(where: { $0.id == macID }),
                  self.macs[idx].pendingRequest != nil else { return }
            self.toast = Toast(text: error, tone: .problem)
            // Drop the rejected pairing and its unused Keychain channel so we don't open a dead
            // channel relay room for a Mac that refused us.
            self.remove(self.macs[idx])
        }
        client.onSnapshot = { [weak self] macID, snapshot in
            guard let self else { return }
            self.snapshots[macID] = snapshot
            if let idx = self.macs.firstIndex(where: { $0.id == macID }), !snapshot.macName.isEmpty {
                if self.macs[idx].name != snapshot.macName {
                    self.macs[idx].name = snapshot.macName
                    self.save()
                }
            }
        }
        client.onCommandResult = { [weak self] _, result in
            self?.show(result)
        }
        client.onRevoked = { [weak self] macID in
            guard let self else { return }
            let name = self.macs.first(where: { $0.id == macID })?.name ?? "that Mac"
            self.toast = Toast(text: "Removed from \(name). Scan a new pairing code to reconnect.", tone: .warning)
        }
        localClient = client
        client.sync(with: macs)
    }

    func resumeNetworking() {
        localClient?.resume()
    }

    func suspendNetworking() {
        localClient?.suspend()
    }

    // MARK: Lookups

    var selectedMac: PairedMac? { macs.first { $0.id == selectedMacID } ?? macs.first }
    var hasDemo: Bool { macs.contains(where: \.isDemo) }
    var hasRealMacs: Bool { macs.contains { !$0.isDemo } }

    func snapshot(for mac: PairedMac) -> CompanionSnapshot? { snapshots[mac.id] }
    func connection(for mac: PairedMac) -> MacConnection { connections[mac.id] ?? .waiting }

    /// This install's ID, sent to Macs when pairing.
    var deviceID: UUID {
        if let s = defaults.string(forKey: Keys.deviceID), let id = UUID(uuidString: s) { return id }
        let id = UUID()
        defaults.set(id.uuidString, forKey: Keys.deviceID)
        return id
    }

    // MARK: Pairing

    /// Accepts a scanned code: makes this device's key, sets up the pairing's encrypted channel, keeps
    /// it in the Keychain and adds the Mac. The reply to the Mac is held until it can be delivered.
    @discardableResult
    func pair(with invitation: PairingInvitation, now: Date = Date()) throws -> PairedMac {
        try invitation.validate(now: now)
        let deviceKey = CompanionKeyPair()
        let channel = try CompanionChannel.forDevice(deviceKey: deviceKey, deviceID: deviceID, invitation: invitation)
        try PairingKeychain.save(.init(deviceKey: deviceKey.rawRepresentation, channel: channel.storedSecrets), for: invitation.macID)
        let request = PairingRequest.make(for: invitation, deviceID: deviceID, deviceName: UIDevice.current.name, deviceKey: deviceKey)
        let mac = PairedMac(id: invitation.macID, name: invitation.macName, role: invitation.role,
                            relayHost: invitation.relayHost, pairedAt: now, pendingRequest: request,
                            pendingRelayToken: invitation.pairingRoomToken)
        macs.removeAll { $0.id == mac.id }
        macs.append(mac)
        connections[mac.id] = .waiting
        selectedMacID = mac.id
        save()
        localClient?.sync(with: macs)
        return mac
    }

    func rename(_ mac: PairedMac, to name: String) {
        guard let i = macs.firstIndex(where: { $0.id == mac.id }) else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        macs[i].name = trimmed
        save()
    }

    func remove(_ mac: PairedMac) {
        macs.removeAll { $0.id == mac.id }
        snapshots[mac.id] = nil
        connections[mac.id] = nil
        if !mac.isDemo { PairingKeychain.delete(for: mac.id) }
        if selectedMacID == mac.id { selectedMacID = macs.first?.id }
        if !hasDemo { stopDemo() }
        save()
        localClient?.sync(with: macs)
    }

    // MARK: Alerts

    func isAlertOn(_ category: CompanionAlertCategory) -> Bool { !mutedAlerts.contains(category) }

    func setAlert(_ category: CompanionAlertCategory, on: Bool) {
        if on { mutedAlerts.remove(category) } else { mutedAlerts.insert(category) }
        defaults.set(mutedAlerts.map(\.rawValue).sorted(), forKey: Keys.muted)
    }

    // MARK: Commands

    /// Sends a command to the selected Mac and shows its answer. The role is checked here as well as
    /// on the Mac, so a Viewer never even sends one.
    func send(_ command: CompanionCommand, to mac: PairedMac) {
        let request = CompanionCommandRequest(command: command)
        if let refused = CompanionCommandResult.check(request, role: mac.role) {
            show(refused)
            return
        }
        guard mac.isDemo else {
            if localClient?.sendCommand(request, to: mac.id) == true {
                return
            }
            toast = Toast(text: "\(mac.name) isn't connected yet. Check Parity is open on the Mac with Squawk turned on.", tone: .warning)
            return
        }
        show(demoAnswer(to: request, mac: mac))
    }

    private func show(_ result: CompanionCommandResult) {
        let tone: CompanionTone = switch result.status {
        case .accepted: .ok
        case .heldOnMac: .warning
        case .notAllowed, .unavailable: .neutral
        }
        toast = Toast(text: result.message, tone: tone)
    }

    // MARK: Demo

    func addDemo() {
        for mac in DemoMacs.macs where !macs.contains(where: { $0.id == mac.id }) {
            macs.append(mac)
            connections[mac.id] = .demo
        }
        if selectedMacID == nil || !macs.contains(where: { $0.id == selectedMacID }) {
            selectedMacID = DemoMacs.cartA
        }
        save()
        startDemo()
    }

    private func startDemo() {
        refreshDemo()
        guard demoTask == nil else { return }
        demoTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                self?.tickDemo()
            }
        }
    }

    private func stopDemo() {
        demoTask?.cancel()
        demoTask = nil
        snapshots[DemoMacs.cartA] = nil
        snapshots[DemoMacs.cartB] = nil
    }

    private func tickDemo() {
        demoFractionB += 0.004
        if demoFractionB >= 1 { demoFractionB = 0.05 }
        if var sync = demoSyncA, !sync.isPaused {
            sync.fraction = min(1, sync.fraction + 0.02)
            sync.filesDone = Int(Double(sync.filesTotal) * sync.fraction)
            sync.secondsRemaining = Double(sync.filesTotal - sync.filesDone) * 0.05
            if sync.phase == "Copying files", sync.fraction >= 0.7 { sync.phase = "Comparing checksums" }
            demoSyncA = sync.fraction >= 1 ? nil : sync
            if demoSyncA == nil { toast = Toast(text: "Backup finished. All 2,964 checksums match.", tone: .ok) }
        }
        refreshDemo()
    }

    private func refreshDemo() {
        let now = Date()
        if macs.contains(where: { $0.id == DemoMacs.cartA }) {
            snapshots[DemoMacs.cartA] = DemoMacs.cartASnapshot(now: now, sync: demoSyncA)
        }
        if macs.contains(where: { $0.id == DemoMacs.cartB }) {
            snapshots[DemoMacs.cartB] = DemoMacs.cartBSnapshot(now: now, fraction: demoFractionB)
        }
    }

    /// What a Mac would answer. Shuttle is on a Safety Hold, which can only be cleared on the Mac.
    private func demoAnswer(to request: CompanionCommandRequest, mac: PairedMac) -> CompanionCommandResult {
        switch request.command {
        case .syncNow:
            if demoSyncA == nil {
                demoSyncA = .init(volumeName: "Cart_A", phase: "Copying files", fraction: 0, filesDone: 0, filesTotal: 64,
                                  bytesPerSecond: 742_000_000, secondsRemaining: 30)
                refreshDemo()
            }
            return .init(requestID: request.id, status: .accepted,
                         message: "Backing up to Cart_A and Cart_B. Shuttle: held on Mac — review on workstation.")
        case .pauseBackups:
            guard demoSyncA != nil else { return .init(requestID: request.id, status: .unavailable, message: "Nothing is backing up.") }
            demoSyncA?.isPaused = true
            refreshDemo()
            return .init(requestID: request.id, status: .accepted, message: "Backup paused.")
        case .resumeBackups:
            demoSyncA?.isPaused = false
            refreshDemo()
            return .init(requestID: request.id, status: .accepted, message: "Backup resumed.")
        case .verifyChecksums:
            if demoSyncA == nil {
                demoSyncA = .init(volumeName: "Cart_A", phase: "Comparing checksums", fraction: 0.7, filesDone: 0, filesTotal: 1_482,
                                  bytesPerSecond: 1_900_000_000, secondsRemaining: 40)
                refreshDemo()
            }
            return .init(requestID: request.id, status: .accepted, message: "Comparing checksums on Cart_A and Cart_B.")
        case .refresh:
            refreshDemo()
            return .init(requestID: request.id, status: .accepted, message: "Up to date.")
        }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(macs) { defaults.set(data, forKey: Keys.macs) }
    }
}
