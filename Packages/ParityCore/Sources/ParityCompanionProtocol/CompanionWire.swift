import Foundation
import Network

/// Bonjour service advertisement and TXT record metadata for local-network Squawk connections.
public enum CompanionBonjour {
    public static let serviceType = "_parity._tcp"
    public static let versionKey = "v"
    public static let versionValue = "1"
    public static let macIDKey = "mac"
    /// Largest message either side accepts (4 MiB), so a malformed or hostile peer is cut off early.
    public static let maxMessageBytes = 4 << 20
}

/// Reply sent by the Mac after verifying a `PairingRequest` over the local network.
public struct PairingAck: Codable, Sendable, Hashable {
    public var accepted: Bool
    public var macName: String
    public var role: CompanionRole?
    public var error: String?

    public init(accepted: Bool, macName: String, role: CompanionRole? = nil, error: String? = nil) {
        self.accepted = accepted
        self.macName = macName
        self.role = role
        self.error = error
    }
}

/// JSON messages exchanged as WebSocket messages between Parity on macOS and Parity Squawk. After
/// pairing, snapshots, commands, results and alerts all travel inside HPKE-sealed `CompanionEnvelope`s.
public enum CompanionWireMessage: Codable, Sendable, Hashable {
    /// Sent by a newly scanned iPhone/iPad carrying its HMAC-SHA256 pairing proof.
    case pair(PairingRequest)
    /// Sent by the Mac in response to `.pair`.
    case pairAck(PairingAck)
    /// Sent by an already-paired iPhone/iPad on reconnect to identify which channel key to use.
    case hello(deviceID: UUID)
    /// Any end-to-end encrypted payload (snapshot, command, commandResult, alert, syncProgress).
    case envelope(CompanionEnvelope)
    /// Sent by the Mac if the device's pairing was removed in Settings › Squawk.
    case revoked
}

// A stable JSON shape the relay (TypeScript) can read without knowing Swift's enum encoding:
// {"type": "envelope", "envelope": {...}}, {"type": "hello", "deviceID": "..."}, {"type": "revoked"}.
extension CompanionWireMessage {
    private enum CodingKeys: String, CodingKey {
        case type, pair, pairAck, deviceID, envelope
    }

    private enum Kind: String, Codable {
        case pair, pairAck, hello, envelope, revoked
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(Kind.self, forKey: .type) {
        case .pair: self = .pair(try c.decode(PairingRequest.self, forKey: .pair))
        case .pairAck: self = .pairAck(try c.decode(PairingAck.self, forKey: .pairAck))
        case .hello: self = .hello(deviceID: try c.decode(UUID.self, forKey: .deviceID))
        case .envelope: self = .envelope(try c.decode(CompanionEnvelope.self, forKey: .envelope))
        case .revoked: self = .revoked
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .pair(let request):
            try c.encode(Kind.pair, forKey: .type)
            try c.encode(request, forKey: .pair)
        case .pairAck(let ack):
            try c.encode(Kind.pairAck, forKey: .type)
            try c.encode(ack, forKey: .pairAck)
        case .hello(let deviceID):
            try c.encode(Kind.hello, forKey: .type)
            try c.encode(deviceID, forKey: .deviceID)
        case .envelope(let envelope):
            try c.encode(Kind.envelope, forKey: .type)
            try c.encode(envelope, forKey: .envelope)
        case .revoked:
            try c.encode(Kind.revoked, forKey: .type)
        }
    }
}

public enum CompanionWireError: Error, Equatable, Sendable {
    case messageTooLarge(Int)
    case emptyMessage
}

extension CompanionWireMessage {
    /// One WebSocket message's worth of JSON.
    public func encoded() throws -> Data {
        let data = try CompanionCoding.encoder().encode(self)
        guard data.count <= CompanionBonjour.maxMessageBytes else { throw CompanionWireError.messageTooLarge(data.count) }
        return data
    }

    public static func decode(_ data: Data) throws -> CompanionWireMessage {
        guard !data.isEmpty else { throw CompanionWireError.emptyMessage }
        guard data.count <= CompanionBonjour.maxMessageBytes else { throw CompanionWireError.messageTooLarge(data.count) }
        return try CompanionCoding.decoder().decode(CompanionWireMessage.self, from: data)
    }
}

/// The transport both apps use on the local network: WebSocket over TCP from Apple's Network
/// framework, which does the message framing (and ping/pong) for us. The relay speaks WebSocket too,
/// so the same messages travel either way.
public enum CompanionWebSocket {
    /// Parameters for the Mac's listener and the device's connection. Connect to a Bonjour service
    /// endpoint (from `NWBrowser`) or a `ws://` / `wss://` URL: a bare host and port can't make the
    /// WebSocket upgrade request, and the connection aborts.
    public static func parameters() -> NWParameters {
        let params = NWParameters.tcp
        params.includePeerToPeer = true
        let ws = NWProtocolWebSocket.Options()
        ws.autoReplyPing = true
        ws.maximumMessageSize = CompanionBonjour.maxMessageBytes
        params.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
        return params
    }

    /// Sends one message as a single binary WebSocket message.
    public static func send(_ message: CompanionWireMessage, over connection: NWConnection) {
        guard let data = try? message.encoded() else { return }
        let metadata = NWProtocolWebSocket.Metadata(opcode: .binary)
        let context = NWConnection.ContentContext(identifier: "parity", metadata: [metadata])
        connection.send(content: data, contentContext: context, isComplete: true, completion: .idempotent)
    }

    public enum Received: Sendable {
        case message(CompanionWireMessage)
        /// A control frame (ping, pong) or a message that wasn't valid JSON for us: keep reading.
        case ignored
        /// The other side closed, or the connection failed: stop reading.
        case closed
    }

    /// Reads the next WebSocket message. Call again after handling it to keep reading.
    public static func receive(on connection: NWConnection, _ handler: @escaping @Sendable (Received) -> Void) {
        connection.receiveMessage { data, context, _, error in
            if error != nil {
                handler(.closed)
                return
            }
            let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
            if metadata?.opcode == .close {
                handler(.closed)
                return
            }
            guard let data, !data.isEmpty else {
                // An empty read with no metadata means the stream ended.
                handler(metadata == nil ? .closed : .ignored)
                return
            }
            handler((try? CompanionWireMessage.decode(data)).map { .message($0) } ?? .ignored)
        }
    }
}
