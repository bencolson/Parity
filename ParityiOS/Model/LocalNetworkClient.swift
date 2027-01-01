import Foundation
import Network
import os
import ParityCompanionProtocol

/// Local-network Bonjour client (`_parity._tcp`) for Parity Squawk on iOS/iPadOS.
/// Discovers paired Macs on the same Wi-Fi (or peer-to-peer) network, completes QR pairing
/// handshakes, decrypts live `CompanionSnapshot` updates, and sends authenticated commands.
@MainActor
final class LocalNetworkClient {
    nonisolated private static let logger = Logger(subsystem: "com.paritycapture.Parity", category: "SquawkClient")

    let deviceID: UUID
    var macsProvider: () -> [PairedMac] = { [] }
    var onConnectionChanged: (UUID, MacConnection) -> Void = { _, _ in }
    var onPairingAccepted: (UUID, PairingAck) -> Void = { _, _ in }
    var onPairingRejected: (UUID, String) -> Void = { _, _ in }
    var onSnapshot: (UUID, CompanionSnapshot) -> Void = { _, _ in }
    var onCommandResult: (UUID, CompanionCommandResult) -> Void = { _, _ in }
    var onRevoked: (UUID) -> Void = { _ in }
    /// Whether iOS is blocking Bonjour because Local Network access is off for the app.
    var onLocalNetworkDenied: (Bool) -> Void = { _ in }

    private let queue = DispatchQueue(label: "com.paritycapture.parity.squawk-ios-net", qos: .utility)
    private var browser: NWBrowser?
    private var endpointsByMacID: [UUID: NWEndpoint] = [:]
    private var sessions: [UUID: PeerSession] = [:]
    private var reconnectTasks: [UUID: Task<Void, Never>] = [:]
    private var isSuspended = false
    /// Each Mac's relay room, used while it can't be reached on the local network.
    private var relays: [UUID: CompanionRelayLink] = [:]
    /// The QR code's pairing room, while a pairing request is waiting for a Mac this phone can't see.
    private var pairingRelays: [UUID: (token: Data, link: CompanionRelayLink)] = [:]
    /// One counter and one replay check per Mac, shared by both routes, so a message that arrives
    /// late through the relay can't replace a newer one that came locally.
    private var sendCounters: [UUID: CompanionSendCounter] = [:]
    private var replayGuards: [UUID: CompanionReplayGuard] = [:]

    private enum Route { case local, relay }
    /// Refreshes this client sent by itself, whose answers aren't shown to anyone.
    private var quietRequests: Set<UUID> = []

    private final class PeerSession {
        let id = UUID()
        let macID: UUID
        let endpoint: NWEndpoint
        let connection: NWConnection
        var isReady = false

        init(macID: UUID, endpoint: NWEndpoint, connection: NWConnection) {
            self.macID = macID
            self.endpoint = endpoint
            self.connection = connection
        }
    }

    init(deviceID: UUID) {
        self.deviceID = deviceID
    }

    // MARK: Lifecycle

    func sync(with macs: [PairedMac]) {
        let realMacIDs = Set(macs.filter { !$0.isDemo }.map(\.id))

        // Tear down sessions for Macs that were removed.
        for macID in Array(sessions.keys) where !realMacIDs.contains(macID) {
            disconnect(macID: macID, notifyWaiting: false)
        }
        for macID in Set(relays.keys).union(pairingRelays.keys) where !realMacIDs.contains(macID) {
            stopRelays(for: macID)
        }
        for macID in Set(sendCounters.keys).union(replayGuards.keys) where !realMacIDs.contains(macID) {
            sendCounters[macID] = nil
            replayGuards[macID] = nil
        }

        guard !realMacIDs.isEmpty else {
            stopBrowser()
            return
        }

        guard !isSuspended else { return }
        startBrowserIfNeeded()
        reconcileConnections()
        reconcileRelays()
    }

    func resume() {
        isSuspended = false
        let realMacs = macsProvider().filter { !$0.isDemo }
        guard !realMacs.isEmpty else { return }
        startBrowserIfNeeded()
        reconcileConnections()
        reconcileRelays()
    }

    func suspend() {
        isSuspended = true
        stopBrowser()
        for macID in Array(sessions.keys) {
            disconnect(macID: macID, notifyWaiting: true)
        }
        for macID in Set(relays.keys).union(pairingRelays.keys) {
            stopRelays(for: macID)
        }
    }

    // MARK: Commands

    @discardableResult
    func sendCommand(_ request: CompanionCommandRequest, to macID: UUID) -> Bool {
        let local = sessions[macID].flatMap { $0.isReady ? $0 : nil }
        let relay = relays[macID].flatMap { $0.isConnected ? $0 : nil }
        guard local != nil || relay != nil, let channel = PairingKeychain.channel(for: macID) else {
            return false
        }
        do {
            let envelope = try channel.seal(
                request, kind: .command, sender: deviceID, recipient: macID, counter: sendCounters[macID, default: .init()].next()
            )
            if let local {
                send(.envelope(envelope), over: local.connection)
            } else if let relay {
                // The relay holds it for a few minutes if the Mac is briefly away.
                relay.send(.envelope(envelope))
            }
            return true
        } catch {
            Self.logger.error("Failed to seal command for \(macID.uuidString): \(error.localizedDescription)")
            return false
        }
    }

    // MARK: Bonjour Discovery

    private func startBrowserIfNeeded() {
        guard browser == nil else { return }
        #if DEBUG
        // squawkRelayOnly=YES skips local discovery, to test the relay with the Mac on the same network.
        if UserDefaults.standard.bool(forKey: "squawkRelayOnly") { return }
        // -squawkDirectEndpoint ws://127.0.0.1:PORT skips Bonjour and connects straight to a Mac, for
        // testing pairing and the encrypted channel when Bonjour isn't available (e.g. an unsigned Mac build).
        if let raw = UserDefaults.standard.string(forKey: "squawkDirectEndpoint"), let url = URL(string: raw) {
            for mac in macsProvider() where !mac.isDemo { endpointsByMacID[mac.id] = .url(url) }
            reconcileConnections()
            return
        }
        #endif
        let params = NWParameters()
        params.includePeerToPeer = true
        let descriptor = NWBrowser.Descriptor.bonjourWithTXTRecord(type: CompanionBonjour.serviceType, domain: nil)
        let b = NWBrowser(for: descriptor, using: params)
        b.stateUpdateHandler = { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch state {
                case .ready:
                    self.onLocalNetworkDenied(false)
                case .waiting(let error):
                    // iOS parks the browser in .waiting with PolicyDenied while Local Network access is off.
                    if Self.isPolicyDenied(error) { self.onLocalNetworkDenied(true) }
                    Self.logger.notice("Squawk Bonjour browser waiting: \(error.localizedDescription)")
                case .failed(let error):
                    if Self.isPolicyDenied(error) { self.onLocalNetworkDenied(true) }
                    Self.logger.error("Squawk Bonjour browser failed: \(error.localizedDescription)")
                    self.stopBrowser()
                default:
                    break
                }
            }
        }
        b.browseResultsChangedHandler = { [weak self] results, _ in
            var discovered: [UUID: NWEndpoint] = [:]
            Self.logger.notice("Squawk sees \(results.count, privacy: .public) Parity Mac(s) on the network")
            for result in results {
                if case .bonjour(let txt) = result.metadata,
                   let rawID = txt[CompanionBonjour.macIDKey],
                   let macID = UUID(uuidString: rawID) {
                    discovered[macID] = result.endpoint
                }
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.endpointsByMacID = discovered
                self.reconcileConnections()
            }
        }
        browser = b
        b.start(queue: queue)
    }

    /// kDNSServiceErr_PolicyDenied: the user hasn't allowed Local Network access.
    nonisolated private static func isPolicyDenied(_ error: NWError) -> Bool {
        if case .dns(let code) = error { return code == -65570 }
        return false
    }

    private func stopBrowser() {
        browser?.cancel()
        browser = nil
        endpointsByMacID.removeAll()
        for task in reconnectTasks.values { task.cancel() }
        reconnectTasks.removeAll()
    }

    private func reconcileConnections() {
        guard !isSuspended else { return }
        let pairedRealMacs = macsProvider().filter { !$0.isDemo }
        for mac in pairedRealMacs {
            guard let endpoint = endpointsByMacID[mac.id] else { continue }
            if let existing = sessions[mac.id] {
                // If the Mac re-appeared with a fresh pairing request, re-establish to deliver `.pair`.
                if mac.pendingRequest != nil && existing.isReady {
                    send(.pair(mac.pendingRequest!), over: existing.connection)
                }
                continue
            }
            connect(macID: mac.id, endpoint: endpoint)
        }
    }

    // MARK: Connection Management

    private func connect(macID: UUID, endpoint: NWEndpoint) {
        reconnectTasks[macID]?.cancel()
        reconnectTasks[macID] = nil

        Self.logger.notice("Squawk connecting to \(String(describing: endpoint), privacy: .public)")
        let connection = NWConnection(to: endpoint, using: CompanionWebSocket.parameters())
        let session = PeerSession(macID: macID, endpoint: endpoint, connection: connection)
        let sessionID = session.id
        sessions[macID] = session

        connection.stateUpdateHandler = { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self, let live = self.sessions[macID], live.id == sessionID else { return }
                switch state {
                case .ready:
                    Self.logger.notice("Squawk connected")
                    live.isReady = true
                    self.performHandshake(for: live)
                    self.reconcileRelays()
                    self.receiveNext(macID: macID, sessionID: sessionID, connection: connection)
                case .failed(let error):
                    Self.logger.notice("Squawk connection failed: \(error.localizedDescription, privacy: .public)")
                    self.handleDisconnect(macID: macID, sessionID: sessionID)
                case .cancelled:
                    self.handleDisconnect(macID: macID, sessionID: sessionID)
                case .waiting(let error):
                    Self.logger.notice("Squawk connection waiting: \(error.localizedDescription, privacy: .public)")
                default:
                    break
                }
            }
        }
        connection.start(queue: queue)
    }

    private func performHandshake(for session: PeerSession) {
        guard let mac = macsProvider().first(where: { $0.id == session.macID }) else {
            disconnect(macID: session.macID, notifyWaiting: false)
            return
        }
        if let pending = mac.pendingRequest {
            send(.pair(pending), over: session.connection)
        } else {
            send(.hello(deviceID: deviceID), over: session.connection)
            onConnectionChanged(session.macID, .local)
        }
    }

    private func disconnect(macID: UUID, notifyWaiting: Bool) {
        reconnectTasks[macID]?.cancel()
        reconnectTasks[macID] = nil
        if let session = sessions.removeValue(forKey: macID) {
            session.connection.cancel()
        }
        if notifyWaiting {
            onConnectionChanged(macID, .waiting)
        }
    }

    private func handleDisconnect(macID: UUID, sessionID: UUID) {
        guard let existing = sessions[macID], existing.id == sessionID else { return }
        sessions.removeValue(forKey: macID)
        onConnectionChanged(macID, .waiting)
        // Lost the Mac locally: carry on through the relay.
        reconcileRelays()

        guard !isSuspended,
              macsProvider().contains(where: { $0.id == macID && !$0.isDemo }),
              endpointsByMacID[macID] != nil else { return }

        reconnectTasks[macID]?.cancel()
        reconnectTasks[macID] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled, let self, !self.isSuspended else { return }
            if let endpoint = self.endpointsByMacID[macID], self.sessions[macID] == nil {
                self.connect(macID: macID, endpoint: endpoint)
            }
        }
    }

    // MARK: Reading

    private func receiveNext(macID: UUID, sessionID: UUID, connection: NWConnection) {
        CompanionWebSocket.receive(on: connection) { [weak self] received in
            Task { @MainActor [weak self] in
                guard let self, let live = self.sessions[macID], live.id == sessionID else { return }
                switch received {
                case .closed:
                    self.handleDisconnect(macID: macID, sessionID: sessionID)
                    connection.cancel()
                    return
                case .ignored:
                    break
                case .message(let message):
                    self.handle(message, from: live.macID, via: .local)
                }
                if let stillLive = self.sessions[macID], stillLive.id == sessionID {
                    self.receiveNext(macID: macID, sessionID: sessionID, connection: connection)
                }
            }
        }
    }

    private func handle(_ message: CompanionWireMessage, from macID: UUID, via route: Route) {
        let connection: MacConnection = route == .local ? .local : .relay
        switch message {
        case .pairAck(let ack):
            if ack.accepted {
                onConnectionChanged(macID, connection)
                onPairingAccepted(macID, ack)
            } else if macsProvider().first(where: { $0.id == macID })?.pendingRequest == nil {
                // Already paired through the other route, so this copy found the code used up.
                // Carry on as a paired phone.
                if route == .local, let session = sessions[macID], session.isReady {
                    send(.hello(deviceID: deviceID), over: session.connection)
                }
            } else {
                onPairingRejected(macID, ack.error ?? "Pairing was rejected by the Mac.")
                if route == .local { disconnect(macID: macID, notifyWaiting: true) }
            }
            // Paired, or not: either way the pairing room is done with. Paired Macs move to their
            // channel room if they're not here locally.
            pairingRelays.removeValue(forKey: macID)?.link.stop()
            reconcileRelays()

        case .revoked:
            disconnect(macID: macID, notifyWaiting: true)
            onRevoked(macID)

        case .envelope(let envelope):
            guard let channel = PairingKeychain.channel(for: macID) else { return }
            do {
                // Open first, then record the counter, so a forged envelope can't advance it.
                switch envelope.kind {
                case .snapshot:
                    let snapshot = try channel.open(envelope, as: CompanionSnapshot.self)
                    try replayGuards[macID, default: .init()].accept(envelope, recipient: deviceID, requireFresh: false)
                    onConnectionChanged(macID, connection)
                    onSnapshot(macID, snapshot)
                case .commandResult:
                    let result = try channel.open(envelope, as: CompanionCommandResult.self)
                    try replayGuards[macID, default: .init()].accept(envelope, recipient: deviceID, requireFresh: true)
                    onConnectionChanged(macID, connection)
                    if quietRequests.remove(result.requestID) == nil {
                        onCommandResult(macID, result)
                    }
                case .command, .alert, .syncProgress:
                    break
                }
            } catch {
                Self.logger.warning("Rejected envelope from \(macID.uuidString): \(String(describing: error))")
            }

        case .pair, .hello:
            break
        }
    }

    private func send(_ message: CompanionWireMessage, over connection: NWConnection) {
        CompanionWebSocket.send(message, over: connection)
    }

    // MARK: Relay

    /// Uses the relay for each Mac that isn't reachable locally: its pairing room while a pairing
    /// request is waiting, its channel room once paired. Stops them when the Mac is here locally.
    private func reconcileRelays() {
        guard !isSuspended else { return }
        for mac in macsProvider() where !mac.isDemo {
            let isLocal = sessions[mac.id]?.isReady == true
            let host = mac.relayHost ?? CompanionRelay.defaultHost
            if let pending = mac.pendingRequest {
                relays.removeValue(forKey: mac.id)?.stop()
                if isLocal {
                    pairingRelays.removeValue(forKey: mac.id)?.link.stop()
                } else if let token = mac.pendingRelayToken {
                    // Scanning a fresh code for the same Mac gives a new pairing room token.
                    if let existing = pairingRelays[mac.id], existing.token != token {
                        existing.link.stop()
                        pairingRelays.removeValue(forKey: mac.id)
                    }
                    if pairingRelays[mac.id] == nil,
                       let link = CompanionRelayLink(host: host, room: .pairing, side: .device, token: token, queue: queue) {
                        let macID = mac.id
                        link.onConnected = { [weak link] up in
                            // The relay keeps the latest request for the Mac, so sending on every
                            // (re)connect is safe.
                            if up { link?.send(.pair(pending)) }
                        }
                        link.onMessage = { [weak self] message in
                            guard case .pairAck = message else { return }
                            self?.handle(message, from: macID, via: .relay)
                        }
                        pairingRelays[mac.id] = (token, link)
                        Self.logger.notice("Squawk sending the pairing request through the relay")
                        link.start()
                    }
                }
            } else {
                pairingRelays.removeValue(forKey: mac.id)?.link.stop()
                if isLocal {
                    relays.removeValue(forKey: mac.id)?.stop()
                } else if relays[mac.id] == nil, let channel = PairingKeychain.channel(for: mac.id),
                          let link = CompanionRelayLink(host: host, room: .channel, side: .device, token: channel.relayToken, queue: queue) {
                    let macID = mac.id
                    link.onConnected = { [weak self] up in
                        guard let self else { return }
                        if up {
                            // Ask for the latest state; the answer also shows the Mac is there.
                            let refresh = CompanionCommandRequest(command: .refresh)
                            if self.sendCommand(refresh, to: macID) { self.quietRequests.insert(refresh.id) }
                        } else if self.sessions[macID]?.isReady != true {
                            self.onConnectionChanged(macID, .waiting)
                        }
                    }
                    link.onMessage = { [weak self] message in
                        guard case .envelope = message else { return }
                        self?.handle(message, from: macID, via: .relay)
                    }
                    relays[mac.id] = link
                    Self.logger.notice("Squawk reaching the Mac through the relay")
                    link.start()
                }
            }
        }
    }

    private func stopRelays(for macID: UUID) {
        relays.removeValue(forKey: macID)?.stop()
        pairingRelays.removeValue(forKey: macID)?.link.stop()
    }
}
