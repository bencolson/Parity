import CryptoKit
import Foundation
import Network
import os

/// The Cloudflare relay (`relay/` in this repo) that carries Squawk traffic when the phone and the
/// Mac aren't on the same network. It forwards `CompanionWireMessage`s between the two sides of a
/// room and holds a few for a side that's offline. It sees only sealed envelopes and their clear-text
/// headers (kind, counter, time), never what's inside them.
///
/// Rooms are named by a bearer token both sides derive from the QR code's one-time secret:
/// - a channel room per pairing (`CompanionChannel.relayToken`), for envelopes;
/// - a pairing room per QR code (`PairingInvitation.pairingRoomToken`), for the pairing request and
///   its answer when the phone can't see the Mac on the local network.
public enum CompanionRelay {
    public static let defaultHost = "relay.paritycapture.com"

    public enum Room: String, Sendable {
        /// A paired device's channel: sealed envelopes only.
        case channel = "connect"
        /// A QR code's pairing room: `pair` from the device, `pairAck` from the Mac.
        case pairing = "pair"
    }

    public enum Side: String, Sendable {
        case mac, device
    }

    /// `wss://<host>/v1/<connect|pair>?side=<mac|device>`.
    public static func url(host: String, room: Room, side: Side) -> URL? {
        var c = URLComponents()
        c.scheme = "wss"
        c.host = host
        c.path = "/v1/\(room.rawValue)"
        c.queryItems = [URLQueryItem(name: "side", value: side.rawValue)]
        return c.url
    }

    /// TLS, then a WebSocket that presents the room's token.
    public static func parameters(token: Data) -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 60
        tcp.keepaliveInterval = 15
        tcp.keepaliveCount = 4
        let params = NWParameters(tls: NWProtocolTLS.Options(), tcp: tcp)
        let ws = NWProtocolWebSocket.Options()
        ws.autoReplyPing = true
        ws.maximumMessageSize = CompanionBonjour.maxMessageBytes
        ws.setAdditionalHeaders([("Authorization", "Bearer \(token.base64URLEncodedString())")])
        params.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
        return params
    }

    /// Close code the relay sends to a connection that a newer one for the same side replaced.
    public static let replacedCloseCode: UInt16 = 4000
}

extension PairingInvitation {
    /// Names the relay room where a device that can't see the Mac locally delivers its pairing
    /// request. Anyone with the QR code can derive it, which is no more than the code already allows:
    /// the request inside is still checked against the secret.
    public var pairingRoomToken: Data {
        HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: secret),
            info: Data("parity-companion/v2|pairing-room|\(macID.uuidString)".utf8),
            outputByteCount: 32
        ).withUnsafeBytes { Data($0) }
    }
}

/// One relay room connection that keeps itself up: it reconnects with backoff until stopped, and
/// stops for good if the relay says a newer connection took its place.
@MainActor
public final class CompanionRelayLink {
    nonisolated private static let logger = Logger(subsystem: "com.paritycapture.Parity", category: "SquawkRelay")

    public let room: CompanionRelay.Room
    public let side: CompanionRelay.Side
    private let url: URL
    private let token: Data
    private let queue: DispatchQueue

    public var onMessage: (CompanionWireMessage) -> Void = { _ in }
    /// Called with true once the WebSocket is open, false when it drops.
    public var onConnected: (Bool) -> Void = { _ in }

    public private(set) var isConnected = false
    private var connection: NWConnection?
    private var generation = 0
    private var attempts = 0
    private var retryTask: Task<Void, Never>?
    private var pingTask: Task<Void, Never>?
    private var stopped = true

    /// Periodic WebSocket ping keeps NAT mappings open and catches silent half-open drops.
    /// Cloudflare answers RFC 6455 ping control frames at the edge without waking the room.
    private static let pingInterval: TimeInterval = 45
    private static let pongTimeout: TimeInterval = 15

    public init?(host: String, room: CompanionRelay.Room, side: CompanionRelay.Side, token: Data,
                 queue: DispatchQueue = DispatchQueue(label: "com.paritycapture.parity.squawk-relay", qos: .utility)) {
        guard token.count == 32, let url = CompanionRelay.url(host: host, room: room, side: side) else { return nil }
        self.room = room
        self.side = side
        self.url = url
        self.token = token
        self.queue = queue
    }

    public func start() {
        guard stopped else { return }
        stopped = false
        attempts = 0
        connect()
    }

    public func stop() {
        stopped = true
        retryTask?.cancel()
        retryTask = nil
        pingTask?.cancel()
        pingTask = nil
        generation += 1
        connection?.cancel()
        connection = nil
        setConnected(false)
    }

    /// Sends now if connected. Returns false if it couldn't, so the caller can decide what to do.
    @discardableResult
    public func send(_ message: CompanionWireMessage) -> Bool {
        guard isConnected, let connection else { return false }
        CompanionWebSocket.send(message, over: connection)
        return true
    }

    private func connect() {
        generation += 1
        let gen = generation
        let c = NWConnection(to: .url(url), using: CompanionRelay.parameters(token: token))
        connection = c
        c.stateUpdateHandler = { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self, self.generation == gen else { return }
                switch state {
                case .ready:
                    self.attempts = 0
                    self.setConnected(true)
                    self.startKeepalive(on: c, generation: gen)
                    self.receiveNext(on: c, generation: gen)
                case .waiting(let error):
                    Self.logger.notice("Squawk relay \(self.room.rawValue, privacy: .public) waiting: \(error.localizedDescription, privacy: .public)")
                    // No network yet: drop this attempt and retry on the backoff timer.
                    self.dropped(gen)
                case .failed(let error):
                    Self.logger.notice("Squawk relay \(self.room.rawValue, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
                    self.dropped(gen)
                case .cancelled:
                    self.dropped(gen)
                default:
                    break
                }
            }
        }
        c.start(queue: queue)
    }

    private func receiveNext(on c: NWConnection, generation gen: Int) {
        c.receiveMessage { [weak self] data, context, _, error in
            let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
            let closeCode: UInt16? = metadata?.opcode == .close ? Self.rawCloseCode(metadata?.closeCode) : nil
            let ended = error != nil || metadata?.opcode == .close || (data?.isEmpty ?? true) && metadata == nil
            let message = (data.flatMap { $0.isEmpty ? nil : $0 }).flatMap { try? CompanionWireMessage.decode($0) }
            Task { @MainActor [weak self] in
                guard let self, self.generation == gen else { return }
                if let message { self.onMessage(message) }
                if ended {
                    if closeCode == CompanionRelay.replacedCloseCode {
                        Self.logger.notice("Squawk relay \(self.room.rawValue, privacy: .public): replaced by a newer connection")
                        self.stop()
                    } else {
                        if let closeCode {
                            Self.logger.notice("Squawk relay \(self.room.rawValue, privacy: .public) closed with \(closeCode, privacy: .public)")
                        }
                        self.dropped(gen)
                    }
                    return
                }
                self.receiveNext(on: c, generation: gen)
            }
        }
    }

    private func dropped(_ gen: Int) {
        guard generation == gen else { return }
        // Move on a generation first, so the cancelled connection's own callbacks are ignored.
        generation += 1
        let retryGen = generation
        pingTask?.cancel()
        pingTask = nil
        connection?.cancel()
        connection = nil
        setConnected(false)
        guard !stopped else { return }
        attempts += 1
        // 1, 2, 4 … 60 seconds, with jitter so a fleet of phones doesn't reconnect in step.
        let base = min(60.0, pow(2.0, Double(min(attempts - 1, 6))))
        let delay = base * Double.random(in: 0.8...1.2)
        retryTask?.cancel()
        retryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, !Task.isCancelled, !self.stopped, self.generation == retryGen else { return }
            self.connect()
        }
    }

    private func startKeepalive(on c: NWConnection, generation gen: Int) {
        pingTask?.cancel()
        pingTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Self.pingInterval))
                guard let self, !Task.isCancelled, self.generation == gen else { return }
                let alive = await self.sendPing(on: c)
                guard !Task.isCancelled, self.generation == gen else { return }
                if !alive {
                    Self.logger.notice("Squawk relay \(self.room.rawValue, privacy: .public) keepalive timed out")
                    self.dropped(gen)
                    return
                }
            }
        }
    }

    private func sendPing(on c: NWConnection) async -> Bool {
        let queue = self.queue
        return await withCheckedContinuation { cont in
            final class Once: @unchecked Sendable {
                private let lock = NSLock()
                private var resumed = false
                func finish(_ value: Bool, _ cont: CheckedContinuation<Bool, Never>) {
                    lock.lock()
                    let shouldResume = !resumed
                    resumed = true
                    lock.unlock()
                    if shouldResume { cont.resume(returning: value) }
                }
            }
            let once = Once()
            let ping = NWProtocolWebSocket.Metadata(opcode: .ping)
            ping.setPongHandler(queue) { error in
                once.finish(error == nil, cont)
            }
            let context = NWConnection.ContentContext(identifier: "parity-ping", metadata: [ping])
            c.send(content: Data(), contentContext: context, isComplete: true, completion: .contentProcessed { error in
                if error != nil { once.finish(false, cont) }
            })
            queue.asyncAfter(deadline: .now() + Self.pongTimeout) {
                once.finish(false, cont)
            }
        }
    }

    private func setConnected(_ value: Bool) {
        guard isConnected != value else { return }
        isConnected = value
        onConnected(value)
    }

    nonisolated private static func rawCloseCode(_ code: NWProtocolWebSocket.CloseCode?) -> UInt16? {
        switch code {
        case .protocolCode(let p): p.rawValue
        case .applicationCode(let a): a
        case .privateCode(let p): p
        case nil: nil
        @unknown default: nil
        }
    }
}
