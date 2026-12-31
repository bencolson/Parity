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

    private final class ActiveClient {
        let id = UUID()
        let connection: NWConnection
        var deviceID: UUID?

        init(connection: NWConnection) {
            self.connection = connection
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
            client.connection.cancel()
        }
        activeConnections.removeAll()
        connectedDeviceIDs.removeAll()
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
            relayHost: "relay.paritycapture.com"
        )
        activeInvitation = inv
        invitationExpiryTask?.cancel()
        invitationExpiryTask = Task { [weak self] in
            let delay = max(1, inv.expiresAt.timeIntervalSinceNow)
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            if self?.activeInvitation?.secret == inv.secret {
                self?.activeInvitation = nil
            }
        }
        return inv
    }

    func cancelPairing() {
        invitationExpiryTask?.cancel()
        invitationExpiryTask = nil
        activeInvitation = nil
    }

    func updateRole(for deviceID: UUID, to role: CompanionRole) {
        guard let idx = pairedDevices.firstIndex(where: { $0.id == deviceID }) else { return }
        pairedDevices[idx].role = role
        savePairedDevices()
        for client in activeConnections.values where client.deviceID == deviceID {
            send(.pairAck(PairingAck(accepted: true, macName: macName, role: role)), over: client.connection)
        }
    }

    func revokeDevice(_ deviceID: UUID) {
        pairedDevices.removeAll { $0.id == deviceID }
        savePairedDevices()
        CompanionMacKeychain.deleteChannel(for: deviceID)
        for client in activeConnections.values where client.deviceID == deviceID {
            send(.revoked, over: client.connection)
            client.connection.cancel()
        }
        connectedDeviceIDs.remove(deviceID)
    }

    private func savePairedDevices() {
        if let data = try? JSONEncoder().encode(pairedDevices) {
            defaults.set(data, forKey: Self.pairedDevicesKey)
        }
    }

    // MARK: Snapshot Broadcasting

    /// Schedules a debounced encrypted snapshot push to all currently connected paired devices.
    func scheduleSnapshotBroadcast() {
        guard !connectedDeviceIDs.isEmpty else { return }
        guard pendingSnapshotTask == nil else { return }
        pendingSnapshotTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, let self else { return }
            self.pendingSnapshotTask = nil
            self.broadcastSnapshotNow()
        }
    }

    func broadcastSnapshotNow() {
        guard !connectedDeviceIDs.isEmpty, let snapshot = onRequestSnapshot?() else { return }
        for client in activeConnections.values {
            guard let deviceID = client.deviceID else { continue }
            sendSnapshot(snapshot, to: deviceID, over: client.connection)
        }
    }

    // MARK: Connection Handling

    private func acceptConnection(_ connection: NWConnection) {
        let client = ActiveClient(connection: connection)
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
                send(.pairAck(PairingAck(accepted: false, macName: macName, error: "No active pairing code on this Mac.")), over: client.connection)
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
                connectedDeviceIDs.insert(device.id)
                send(.pairAck(PairingAck(accepted: true, macName: macName, role: device.role)), over: client.connection)
                if let snapshot = onRequestSnapshot?() {
                    sendSnapshot(snapshot, to: device.id, over: client.connection)
                }
            } catch CompanionError.invitationExpired {
                Self.logger.notice("Squawk pairing refused: the code has expired")
                send(.pairAck(PairingAck(accepted: false, macName: macName, error: "That pairing code has expired.")), over: client.connection)
            } catch {
                Self.logger.notice("Squawk pairing refused: \(String(describing: error), privacy: .public)")
                send(.pairAck(PairingAck(accepted: false, macName: macName, error: "Pairing verification failed.")), over: client.connection)
            }

        case .hello(let deviceID):
            guard let idx = pairedDevices.firstIndex(where: { $0.id == deviceID }),
                  CompanionMacKeychain.loadChannel(for: deviceID, identityKey: identityKey) != nil else {
                Self.logger.notice("Squawk hello from a device this Mac doesn't know; telling it to unpair")
                send(.revoked, over: client.connection)
                client.connection.cancel()
                return
            }
            pairedDevices[idx].lastSeenAt = Date()
            savePairedDevices()
            client.deviceID = deviceID
            connectedDeviceIDs.insert(deviceID)
            Self.logger.notice("Squawk reconnected: \(self.pairedDevices[idx].name)")
            if let snapshot = onRequestSnapshot?() {
                sendSnapshot(snapshot, to: deviceID, over: client.connection)
            }

        case .envelope(let envelope):
            let deviceID = client.deviceID ?? envelope.sender
            guard let idx = pairedDevices.firstIndex(where: { $0.id == deviceID }),
                  let channel = CompanionMacKeychain.loadChannel(for: deviceID, identityKey: identityKey) else {
                send(.revoked, over: client.connection)
                client.connection.cancel()
                return
            }
            guard envelope.kind == .command else { return }
            do {
                let request = try channel.open(envelope, as: CompanionCommandRequest.self)
                try replayGuard.accept(envelope, recipient: macID, requireFresh: true)
                pairedDevices[idx].lastSeenAt = Date()
                savePairedDevices()
                client.deviceID = deviceID
                connectedDeviceIDs.insert(deviceID)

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
                send(.envelope(replyEnv), over: client.connection)

                if let snapshot = onRequestSnapshot?() {
                    sendSnapshot(snapshot, to: deviceID, over: client.connection)
                }
            } catch {
                Self.logger.warning("Rejected Squawk command envelope: \(String(describing: error))")
            }

        case .pairAck, .revoked:
            break
        }
    }

    private func sendSnapshot(_ snapshot: CompanionSnapshot, to deviceID: UUID, over connection: NWConnection) {
        guard let channel = CompanionMacKeychain.loadChannel(for: deviceID, identityKey: identityKey) else { return }
        do {
            let env = try channel.seal(snapshot, kind: .snapshot, sender: macID, recipient: deviceID, counter: sendCounter.next())
            send(.envelope(env), over: connection)
        } catch {
            Self.logger.error("Failed to seal snapshot: \(error.localizedDescription)")
        }
    }

    private func send(_ message: CompanionWireMessage, over connection: NWConnection) {
        CompanionWebSocket.send(message, over: connection)
    }
}
