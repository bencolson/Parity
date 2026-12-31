import CryptoKit
import Foundation
import Network
import Observation
import os
import ParityCompanionProtocol
import Security

/// A paired iPhone or iPad running Parity Squawk. Its keys live in the Keychain, not UserDefaults.
struct PairedCompanionDevice: Codable, Identifiable, Hashable, Sendable {
    var id: UUID
    var name: String
    var role: CompanionRole
    var pairedAt: Date
    var lastSeenAt: Date?
}

/// Keychain storage for this Mac's Curve25519 identity key and, for each paired device, its public key
/// and the pairing's pre-shared key (`CompanionChannel.storedSecrets`).
enum CompanionMacKeychain {
    /// Debug builds can keep test keys apart with `PARITY_KEYCHAIN_SUFFIX`, so a test pairing never
    /// lands among the real ones (or replaces this Mac's real identity key).
    private static let service: String = {
        #if DEBUG
        if let suffix = ProcessInfo.processInfo.environment["PARITY_KEYCHAIN_SUFFIX"], !suffix.isEmpty {
            return "com.paritycapture.Parity.squawk.\(suffix)"
        }
        #endif
        return "com.paritycapture.Parity.squawk"
    }()
    private static let identityAccount = "mac-identity-key"

    static func loadOrCreateIdentityKey() -> CompanionKeyPair {
        #if DEBUG
        if AppModel.isRunningForPreviews { return CompanionKeyPair() }
        #endif
        if let raw = load(account: identityAccount), let kp = try? CompanionKeyPair(rawRepresentation: raw) {
            return kp
        }
        let fresh = CompanionKeyPair()
        try? save(fresh.rawRepresentation, account: identityAccount)
        return fresh
    }

    static func loadChannel(for deviceID: UUID, identityKey: CompanionKeyPair) -> CompanionChannel? {
        guard let raw = load(account: deviceAccount(deviceID)) else { return nil }
        return try? CompanionChannel(ownKey: identityKey, stored: raw)
    }

    static func saveChannel(_ channel: CompanionChannel) throws {
        try save(channel.storedSecrets, account: deviceAccount(channel.deviceID))
    }

    static func deleteChannel(for deviceID: UUID) {
        delete(account: deviceAccount(deviceID))
    }

    private static func deviceAccount(_ deviceID: UUID) -> String {
        "device-\(deviceID.uuidString)"
    }

    private static func save(_ data: Data, account: String) throws {
        delete(account: account)
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecValueData: data,
        ]
        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
    }

    private static func load(account: String) -> Data? {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecReturnData: true,
            kSecMatchLimit: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return nil }
        return result as? Data
    }

    private static func delete(account: String) {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}

/// Local-network Bonjour server (`_parity._tcp`) and paired-device registry for Parity Squawk.
/// Advertises this Mac on the LAN, validates QR pairing handshakes, pushes end-to-end encrypted
/// `CompanionSnapshot` updates, and routes authenticated commands into `AppModel`.
@MainActor
@Observable
final class CompanionServer {
    nonisolated private static let logger = Logger(subsystem: "com.paritycapture.Parity", category: "SquawkServer")
    private static let macIDKey = "squawk.macID"
    private static let pairedDevicesKey = "squawk.pairedDevices"

    let macID: UUID
    @ObservationIgnored private let identityKey: CompanionKeyPair
    @ObservationIgnored private let defaults: UserDefaults

    private(set) var isListening = false
    /// Bonjour has published `_parity._tcp`, so Squawk on the same network can find this Mac.
    private(set) var isAdvertising = false
    /// Listening, but the Bonjour advertisement hasn't appeared after a few seconds.
    private(set) var advertisingStalled = false
    private(set) var listenerError: String?
    private(set) var pairedDevices: [PairedCompanionDevice] = []
    private(set) var connectedDeviceIDs: Set<UUID> = []
    private(set) var activeInvitation: PairingInvitation?
    private(set) var lastPairedNotice: String?

    @ObservationIgnored var onRequestSnapshot: (() -> CompanionSnapshot)?
    @ObservationIgnored var onCommand: ((CompanionCommandRequest, CompanionRole) async -> CompanionCommandResult)?

    @ObservationIgnored private let queue = DispatchQueue(label: "com.paritycapture.parity.squawk-net", qos: .utility)
    @ObservationIgnored private var listener: NWListener?
    @ObservationIgnored private var activeConnections: [UUID: ActiveClient] = [:]
    @ObservationIgnored private var sendCounter = CompanionSendCounter()
    @ObservationIgnored private var replayGuard = CompanionReplayGuard()
    @ObservationIgnored private var invitationExpiryTask: Task<Void, Never>?
    @ObservationIgnored private var pendingSnapshotTask: Task<Void, Never>?
    @ObservationIgnored private var advertisingWatchdog: Task<Void, Never>?
    @ObservationIgnored private var relayDevices: [UUID: RelayDevice] = [:]
    @ObservationIgnored private var pairingRelay: ActiveClient?
    /// Paired devices whose relay room this Mac is connected to.
    private(set) var relayConnectedDeviceIDs: Set<UUID> = []
    /// At most one relayed snapshot per device this often, to stay well inside the relay's limits.
    private static let relaySnapshotInterval: TimeInterval = 10

    /// One way of reaching a phone: a local WebSocket, or a relay room.
    @MainActor
    private final class ActiveClient {
        enum Route {
            case local(NWConnection)
            /// A paired device's channel room: sealed envelopes only.
            case relayChannel(CompanionRelayLink)
            /// The pairing room for the QR code on screen: `pair` in, `pairAck` out.
            case relayPairing(CompanionRelayLink)
        }

        let id = UUID()
        let route: Route
        var deviceID: UUID?

        init(_ route: Route, deviceID: UUID? = nil) {
            self.route = route
            self.deviceID = deviceID
        }

        var isLocal: Bool {
            if case .local = route { return true }
            return false
        }

        func send(_ message: CompanionWireMessage) {
            switch route {
            case .local(let connection): CompanionWebSocket.send(message, over: connection)
            case .relayChannel(let link), .relayPairing(let link): link.send(message)
            }
        }

        /// Hangs up a local connection. Relay rooms belong to the server, which stops them itself.
        func close() {
            if case .local(let connection) = route { connection.cancel() }
        }
    }

    /// A paired device's relay room, and what was last sent there, so unchanged snapshots aren't
    /// sent again and changed ones are spaced out.
    @MainActor
    private final class RelayDevice {
        let link: CompanionRelayLink
        let client: ActiveClient
        var lastSnapshotDigest: Data?
        var lastSnapshotAt: Date?
        var pendingSnapshot: Task<Void, Never>?

        init(link: CompanionRelayLink, client: ActiveClient) {
            self.link = link
            self.client = client
        }
    }

    init(defaults: UserDefaults = AppSettings.store) {
        self.defaults = defaults
        if let raw = defaults.string(forKey: Self.macIDKey), let existing = UUID(uuidString: raw) {
            self.macID = existing
        } else {
            let fresh = UUID()
            defaults.set(fresh.uuidString, forKey: Self.macIDKey)
            self.macID = fresh
        }
        self.identityKey = CompanionMacKeychain.loadOrCreateIdentityKey()
        if let data = defaults.data(forKey: Self.pairedDevicesKey),
           let decoded = try? JSONDecoder().decode([PairedCompanionDevice].self, from: data) {
            self.pairedDevices = decoded
        }
    }

    var macName: String {
        Host.current().localizedName ?? ProcessInfo.processInfo.hostName
    }

    // MARK: Lifecycle

    func start() {
        guard listener == nil else { return }
        listenerError = nil
        do {
            let l = try NWListener(using: CompanionWebSocket.parameters())
            let txt = NWTXTRecord([
                CompanionBonjour.macIDKey: macID.uuidString,
                CompanionBonjour.versionKey: CompanionBonjour.versionValue,
            ])
            l.service = NWListener.Service(name: macName, type: CompanionBonjour.serviceType, txtRecord: txt)
            l.stateUpdateHandler = { [weak self] state in
                Task { @MainActor [weak self] in
                    self?.handleListenerState(state)
                }
            }
            l.serviceRegistrationUpdateHandler = { [weak self] change in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    switch change {
                    case .add(let endpoint):
                        self.isAdvertising = true
                        self.advertisingStalled = false
                        Self.logger.notice("Squawk advertised on the network as \(String(describing: endpoint), privacy: .public)")
                    case .remove:
                        self.isAdvertising = false
                        Self.logger.notice("Squawk Bonjour advertisement removed")
                    @unknown default:
                        break
                    }
                }
            }
            l.newConnectionHandler = { [weak self] connection in
                Task { @MainActor [weak self] in
                    self?.acceptConnection(connection)
                }
            }
            listener = l
            l.start(queue: queue)
            for device in pairedDevices { startRelay(for: device.id) }
        } catch {
            listenerError = error.localizedDescription
            isListening = false
            Self.logger.error("Failed to start Squawk listener: \(error.localizedDescription)")
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        isListening = false
        isAdvertising = false
        advertisingStalled = false
        advertisingWatchdog?.cancel()
        listenerError = nil
        for client in activeConnections.values {
            client.close()
        }
        activeConnections.removeAll()
        connectedDeviceIDs.removeAll()
        for deviceID in Array(relayDevices.keys) { stopRelay(for: deviceID) }
        stopPairingRelay(after: 0)
    }

    private func handleListenerState(_ state: NWListener.State) {
        switch state {
        case .ready:
            isListening = true
            listenerError = nil
            Self.logger.notice("Squawk listening on port \(self.listener?.port?.rawValue ?? 0, privacy: .public)")
            advertisingWatchdog?.cancel()
            advertisingWatchdog = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(5))
                guard let self, !Task.isCancelled, self.isListening, !self.isAdvertising else { return }
                self.advertisingStalled = true
                Self.logger.error("Squawk listener is up but Bonjour hasn't published _parity._tcp")
            }
        case .failed(let error):
            isListening = false
            isAdvertising = false
            listenerError = error.localizedDescription
            listener?.cancel()
            listener = nil
            Self.logger.error("Squawk listener failed: \(error.localizedDescription)")
        case .cancelled:
            isListening = false
        default:
            break
        }
    }

    // MARK: QR Pairing & Device Registry

    @discardableResult
    func beginPairing(role: CompanionRole) -> PairingInvitation {
        if listener == nil { start() }
        lastPairedNotice = nil
        let inv = PairingInvitation.make(
            macID: macID,
            macName: macName,
            macKey: identityKey,
            role: role,
            relayHost: CompanionRelay.defaultHost
        )
        activeInvitation = inv
        startPairingRelay(for: inv)
        invitationExpiryTask?.cancel()
        invitationExpiryTask = Task { [weak self] in
            let delay = max(1, inv.expiresAt.timeIntervalSinceNow)
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            if self?.activeInvitation?.secret == inv.secret {
                self?.activeInvitation = nil
                self?.stopPairingRelay(after: 0)
            }
        }
        return inv
    }

    func cancelPairing() {
        invitationExpiryTask?.cancel()
        invitationExpiryTask = nil
        activeInvitation = nil
        // Give a pairing answer that's just been sent time to leave before hanging up.
        stopPairingRelay(after: 3)
    }

    func updateRole(for deviceID: UUID, to role: CompanionRole) {
        guard let idx = pairedDevices.firstIndex(where: { $0.id == deviceID }) else { return }
        pairedDevices[idx].role = role
        savePairedDevices()
        for client in activeConnections.values where client.deviceID == deviceID {
            client.send(.pairAck(PairingAck(accepted: true, macName: macName, role: role)))
        }
    }

    func revokeDevice(_ deviceID: UUID) {
        pairedDevices.removeAll { $0.id == deviceID }
        savePairedDevices()
        CompanionMacKeychain.deleteChannel(for: deviceID)
        for client in activeConnections.values where client.deviceID == deviceID {
            client.send(.revoked)
            client.close()
        }
        connectedDeviceIDs.remove(deviceID)
        // The relay only carries envelopes, so a phone that's away learns of this when it next
        // reaches the Mac locally; until then its room just goes quiet.
        stopRelay(for: deviceID)
    }

    // MARK: Relay

    /// Joins a paired device's relay room, so the phone can reach this Mac from another network.
    private func startRelay(for deviceID: UUID) {
        guard relayDevices[deviceID] == nil,
              let channel = CompanionMacKeychain.loadChannel(for: deviceID, identityKey: identityKey),
              let link = CompanionRelayLink(host: CompanionRelay.defaultHost, room: .channel, side: .mac,
                                            token: channel.relayToken, queue: queue) else { return }
        let client = ActiveClient(.relayChannel(link), deviceID: deviceID)
        let relay = RelayDevice(link: link, client: client)
        link.onMessage = { [weak self, weak client] message in
            guard let self, let client else { return }
            Task { @MainActor in await self.handle(message, from: client) }
        }
        link.onConnected = { [weak self] up in
            guard let self else { return }
            if up {
                self.relayConnectedDeviceIDs.insert(deviceID)
                // Leave the latest state in the room, so the phone has it the moment it arrives.
                self.sendRelaySnapshot(to: deviceID, force: true)
            } else {
                self.relayConnectedDeviceIDs.remove(deviceID)
            }
        }
        relayDevices[deviceID] = relay
        link.start()
    }

    private func stopRelay(for deviceID: UUID) {
        guard let relay = relayDevices.removeValue(forKey: deviceID) else { return }
        relay.pendingSnapshot?.cancel()
        relay.link.stop()
        relayConnectedDeviceIDs.remove(deviceID)
    }

    /// Waits in the QR code's pairing room, for a phone that can't see this Mac on the network.
    private func startPairingRelay(for invitation: PairingInvitation) {
        stopPairingRelay(after: 0)
        guard let host = invitation.relayHost,
              let link = CompanionRelayLink(host: host, room: .pairing, side: .mac,
                                            token: invitation.pairingRoomToken, queue: queue) else { return }
        let client = ActiveClient(.relayPairing(link))
        link.onMessage = { [weak self, weak client] message in
            guard let self, let client, case .pair = message else { return }
            Task { @MainActor in await self.handle(message, from: client) }
        }
        pairingRelay = client
        link.start()
    }

    private func stopPairingRelay(after delay: TimeInterval) {
        guard let client = pairingRelay, case .relayPairing(let link) = client.route else { return }
        pairingRelay = nil
        guard delay > 0 else { link.stop(); return }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(delay))
            link.stop()
        }
    }

    /// Sends the current snapshot to a device's relay room if it changed, at most once per
    /// `relaySnapshotInterval` unless forced (the room just opened, or the phone asked).
    private func sendRelaySnapshot(to deviceID: UUID, force: Bool = false) {
        guard let relay = relayDevices[deviceID], relay.link.isConnected,
              let snapshot = onRequestSnapshot?() else { return }
        // Compare without the timestamp, which changes every time.
        var unstamped = snapshot
        unstamped.generatedAt = .distantPast
        let digest = (try? CompanionCoding.encoder().encode(unstamped)).map { Data(SHA256.hash(data: $0)) }
        if !force, digest != nil, digest == relay.lastSnapshotDigest { return }

        let wait = relay.lastSnapshotAt.map { Self.relaySnapshotInterval - Date().timeIntervalSince($0) } ?? 0
        if !force, wait > 0 {
            guard relay.pendingSnapshot == nil else { return }
            relay.pendingSnapshot = Task { @MainActor [weak self, weak relay] in
                try? await Task.sleep(for: .seconds(wait))
                guard !Task.isCancelled else { return }
                relay?.pendingSnapshot = nil
                self?.sendRelaySnapshot(to: deviceID)
            }
            return
        }
        relay.pendingSnapshot?.cancel()
        relay.pendingSnapshot = nil
        relay.lastSnapshotDigest = digest
        relay.lastSnapshotAt = Date()
        sendSnapshot(snapshot, to: deviceID, via: relay.client)
    }

    private func savePairedDevices() {
        if let data = try? JSONEncoder().encode(pairedDevices) {
            defaults.set(data, forKey: Self.pairedDevicesKey)
        }
    }

    // MARK: Snapshot Broadcasting

    /// Schedules a debounced encrypted snapshot push to all currently connected paired devices.
    func scheduleSnapshotBroadcast() {
        guard !connectedDeviceIDs.isEmpty || !relayConnectedDeviceIDs.isEmpty else { return }
        guard pendingSnapshotTask == nil else { return }
        pendingSnapshotTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, let self else { return }
            self.pendingSnapshotTask = nil
            self.broadcastSnapshotNow()
        }
    }

    func broadcastSnapshotNow() {
        if !connectedDeviceIDs.isEmpty, let snapshot = onRequestSnapshot?() {
            for client in activeConnections.values {
                guard let deviceID = client.deviceID else { continue }
                sendSnapshot(snapshot, to: deviceID, via: client)
            }
        }
        // Devices that aren't here locally get it through the relay, spaced out.
        for deviceID in relayConnectedDeviceIDs where !connectedDeviceIDs.contains(deviceID) {
            sendRelaySnapshot(to: deviceID)
        }
    }

    // MARK: Connection Handling

    private func acceptConnection(_ connection: NWConnection) {
        let client = ActiveClient(.local(connection))
        let clientID = client.id
        activeConnections[clientID] = client
        Self.logger.notice("Squawk connection from \(String(describing: connection.endpoint), privacy: .public)")

        connection.stateUpdateHandler = { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch state {
                case .failed(let error):
                    Self.logger.notice("Squawk connection failed: \(error.localizedDescription, privacy: .public)")
                    self.removeClient(clientID)
                case .cancelled:
                    self.removeClient(clientID)
                default:
                    break
                }
            }
        }
        connection.start(queue: queue)
        receiveNext(clientID: clientID, connection: connection)
    }

    private func removeClient(_ clientID: UUID) {
        guard let removed = activeConnections.removeValue(forKey: clientID) else { return }
        if let deviceID = removed.deviceID {
            let stillConnected = activeConnections.values.contains { $0.deviceID == deviceID }
            if !stillConnected {
                connectedDeviceIDs.remove(deviceID)
            }
        }
    }

    private func receiveNext(clientID: UUID, connection: NWConnection) {
        CompanionWebSocket.receive(on: connection) { [weak self] received in
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch received {
                case .closed:
                    self.removeClient(clientID)
                    connection.cancel()
                    return
                case .ignored:
                    break
                case .message(let message):
                    guard let client = self.activeConnections[clientID] else { return }
                    await self.handle(message, from: client)
                }
                if self.activeConnections[clientID] != nil {
                    self.receiveNext(clientID: clientID, connection: connection)
                }
            }
        }
    }

    private func handle(_ message: CompanionWireMessage, from client: ActiveClient) async {
        switch message {
        case .pair(let request):
            guard let invitation = activeInvitation else {
                Self.logger.notice("Squawk pairing refused: no pairing code is showing")
                client.send(.pairAck(PairingAck(accepted: false, macName: macName, error: "No active pairing code on this Mac.")))
                return
            }
            do {
                try request.verify(against: invitation)
                let channel = try CompanionChannel.forMac(macKey: identityKey, request: request, invitation: invitation)
                try CompanionMacKeychain.saveChannel(channel)
                let now = Date()
                let device = PairedCompanionDevice(
                    id: request.deviceID,
                    name: request.deviceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "iPhone" : request.deviceName,
                    role: invitation.role,
                    pairedAt: now,
                    lastSeenAt: now
                )
                pairedDevices.removeAll { $0.id == device.id }
                pairedDevices.append(device)
                savePairedDevices()

                // One-time invitation consumed on successful pair.
                cancelPairing()
                Self.logger.notice("Squawk paired with \(device.name) as \(device.role.displayName, privacy: .public)")
                lastPairedNotice = "Paired with \(device.name) (\(device.role.displayName))."

                client.deviceID = device.id
                if client.isLocal { connectedDeviceIDs.insert(device.id) }
                client.send(.pairAck(PairingAck(accepted: true, macName: macName, role: device.role)))
                if let snapshot = onRequestSnapshot?() {
                    sendSnapshot(snapshot, to: device.id, via: client)
                }
                // From now on the phone can also reach this Mac from another network.
                stopRelay(for: device.id)
                startRelay(for: device.id)
            } catch CompanionError.invitationExpired {
                Self.logger.notice("Squawk pairing refused: the code has expired")
                client.send(.pairAck(PairingAck(accepted: false, macName: macName, error: "That pairing code has expired.")))
            } catch {
                Self.logger.notice("Squawk pairing refused: \(String(describing: error), privacy: .public)")
                client.send(.pairAck(PairingAck(accepted: false, macName: macName, error: "Pairing verification failed.")))
            }

        case .hello(let deviceID):
            guard let idx = pairedDevices.firstIndex(where: { $0.id == deviceID }),
                  CompanionMacKeychain.loadChannel(for: deviceID, identityKey: identityKey) != nil else {
                Self.logger.notice("Squawk hello from a device this Mac doesn't know; telling it to unpair")
                client.send(.revoked)
                client.close()
                return
            }
            pairedDevices[idx].lastSeenAt = Date()
            savePairedDevices()
            client.deviceID = deviceID
            connectedDeviceIDs.insert(deviceID)
            Self.logger.notice("Squawk reconnected: \(self.pairedDevices[idx].name)")
            if let snapshot = onRequestSnapshot?() {
                sendSnapshot(snapshot, to: deviceID, via: client)
            }

        case .envelope(let envelope):
            let deviceID = client.deviceID ?? envelope.sender
            guard let idx = pairedDevices.firstIndex(where: { $0.id == deviceID }),
                  let channel = CompanionMacKeychain.loadChannel(for: deviceID, identityKey: identityKey) else {
                if client.isLocal {
                    client.send(.revoked)
                    client.close()
                } else {
                    // The relay doesn't carry `revoked`; just leave the room.
                    stopRelay(for: deviceID)
                }
                return
            }
            guard envelope.kind == .command else { return }
            do {
                let request = try channel.open(envelope, as: CompanionCommandRequest.self)
                try replayGuard.accept(envelope, recipient: macID, requireFresh: true)
                pairedDevices[idx].lastSeenAt = Date()
                savePairedDevices()
                client.deviceID = deviceID
                if client.isLocal { connectedDeviceIDs.insert(deviceID) }

                let role = pairedDevices[idx].role
                let result: CompanionCommandResult
                if let refused = CompanionCommandResult.check(request, role: role) {
                    result = refused
                } else if let handler = onCommand {
                    result = await handler(request, role)
                } else {
                    result = CompanionCommandResult(requestID: request.id, status: .unavailable, message: "Mac isn't ready.")
                }

                let replyEnv = try channel.seal(
                    result, kind: .commandResult, sender: macID, recipient: deviceID, counter: sendCounter.next()
                )
                client.send(.envelope(replyEnv))

                if client.isLocal {
                    if let snapshot = onRequestSnapshot?() {
                        sendSnapshot(snapshot, to: deviceID, via: client)
                    }
                } else {
                    sendRelaySnapshot(to: deviceID, force: true)
                }
            } catch {
                Self.logger.warning("Rejected Squawk command envelope: \(String(describing: error))")
            }

        case .pairAck, .revoked:
            break
        }
    }

    private func sendSnapshot(_ snapshot: CompanionSnapshot, to deviceID: UUID, via client: ActiveClient) {
        // The pairing room only carries the pairing answer; the snapshot follows in the channel room.
        if case .relayPairing = client.route { return }
        guard let channel = CompanionMacKeychain.loadChannel(for: deviceID, identityKey: identityKey) else { return }
        do {
            let env = try channel.seal(snapshot, kind: .snapshot, sender: macID, recipient: deviceID, counter: sendCounter.next())
            client.send(.envelope(env))
        } catch {
            Self.logger.error("Failed to seal snapshot: \(error.localizedDescription)")
        }
    }
}
