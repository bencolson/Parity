import CryptoKit
import Foundation

// End-to-end encryption between a Mac and a paired iPhone.
//
// Pairing: the Mac shows a QR code holding its public key and a one-time secret. The iPhone scans it,
// makes its own key pair and sends back its public key with a proof (an HMAC under the secret) that
// it really saw the code. Both sides then run Curve25519 key agreement and derive, with HKDF-SHA256
// salted by the secret, one ChaCha20-Poly1305 key per direction plus a token that names the pairing
// to the relay. Nothing that can decrypt a message ever leaves the two devices: the relay and Apple's
// push service only handle sealed envelopes.

public enum CompanionError: Error, Equatable, Sendable {
    case invalidInvitation
    case invitationExpired
    case unsupportedVersion(Int)
    case invalidProof
    case invalidKey
    /// The envelope was altered, sealed with another key, or its header doesn't match its contents.
    case authenticationFailed
    case wrongRecipient
    /// Seen before, or older than the last message from the same sender.
    case replayed
    /// Sent too long ago (or too far in the future) to act on.
    case stale
}

/// JSON settings both apps use, so the same value always encodes to the same bytes.
public enum CompanionCoding {
    public static func encoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        e.dateEncodingStrategy = .millisecondsSince1970
        e.dataEncodingStrategy = .base64
        return e
    }

    public static func decoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .millisecondsSince1970
        d.dataDecodingStrategy = .base64
        return d
    }
}

/// A device's long-term key-agreement key. Kept in the Keychain on each device.
public struct CompanionKeyPair: Sendable {
    public let privateKey: Curve25519.KeyAgreement.PrivateKey

    public init() {
        privateKey = Curve25519.KeyAgreement.PrivateKey()
    }

    public init(rawRepresentation: Data) throws {
        do {
            privateKey = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: rawRepresentation)
        } catch {
            throw CompanionError.invalidKey
        }
    }

    public var rawRepresentation: Data { privateKey.rawRepresentation }
    public var publicKey: Data { privateKey.publicKey.rawRepresentation }

    func sharedSecret(with peerPublicKey: Data) throws -> SharedSecret {
        guard let peer = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: peerPublicKey) else {
            throw CompanionError.invalidKey
        }
        return try privateKey.sharedSecretFromKeyAgreement(with: peer)
    }
}

/// What the Mac's pairing QR code carries.
public struct PairingInvitation: Codable, Sendable, Hashable {
    public static let currentVersion = 1
    public static let urlScheme = "parity"
    /// How long a code can be scanned after it appears.
    public static let defaultLifetime: TimeInterval = 10 * 60

    public var version: Int
    public var macID: UUID
    public var macName: String
    public var macPublicKey: Data
    /// One-time secret: proves the iPhone saw the code, and salts the key derivation.
    public var secret: Data
    public var role: CompanionRole
    public var expiresAt: Date
    /// The relay used when the iPhone isn't on the Mac's network, e.g. "relay.paritycapture.com".
    public var relayHost: String?

    public init(
        version: Int = PairingInvitation.currentVersion, macID: UUID, macName: String, macPublicKey: Data,
        secret: Data, role: CompanionRole, expiresAt: Date, relayHost: String?
    ) {
        self.version = version
        self.macID = macID
        self.macName = macName
        self.macPublicKey = macPublicKey
        self.secret = secret
        self.role = role
        self.expiresAt = expiresAt
        self.relayHost = relayHost
    }

    /// A fresh invitation with a new random secret.
    public static func make(
        macID: UUID, macName: String, macKey: CompanionKeyPair, role: CompanionRole,
        relayHost: String? = "relay.paritycapture.com", lifetime: TimeInterval = defaultLifetime, now: Date = Date()
    ) -> PairingInvitation {
        PairingInvitation(
            macID: macID, macName: macName, macPublicKey: macKey.publicKey,
            secret: SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) },
            role: role, expiresAt: now.addingTimeInterval(lifetime), relayHost: relayHost
        )
    }

    /// `parity://pair?i=<base64url JSON>`, for the QR code.
    public var url: URL {
        let json = (try? CompanionCoding.encoder().encode(self)) ?? Data()
        var c = URLComponents()
        c.scheme = Self.urlScheme
        c.host = "pair"
        c.queryItems = [URLQueryItem(name: "i", value: json.base64URLEncodedString())]
        return c.url!
    }

    /// Reads a scanned code. Doesn't check expiry: see `validate(now:)`.
    public init(url: URL) throws {
        guard let c = URLComponents(url: url, resolvingAgainstBaseURL: false),
              c.scheme == Self.urlScheme, c.host == "pair",
              let value = c.queryItems?.first(where: { $0.name == "i" })?.value,
              let json = Data(base64URLEncoded: value),
              let decoded = try? CompanionCoding.decoder().decode(PairingInvitation.self, from: json) else {
            throw CompanionError.invalidInvitation
        }
        guard decoded.version == Self.currentVersion else { throw CompanionError.unsupportedVersion(decoded.version) }
        guard decoded.secret.count == 32, decoded.macPublicKey.count == 32 else { throw CompanionError.invalidInvitation }
        self = decoded
    }

    public init(string: String) throws {
        guard let url = URL(string: string.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw CompanionError.invalidInvitation
        }
        try self.init(url: url)
    }

    public func validate(now: Date = Date()) throws {
        guard now <= expiresAt else { throw CompanionError.invitationExpired }
    }
}

/// The iPhone's reply to a scanned invitation, sent to the Mac to finish pairing.
public struct PairingRequest: Codable, Sendable, Hashable {
    public var macID: UUID
    public var deviceID: UUID
    public var deviceName: String
    public var devicePublicKey: Data
    /// HMAC-SHA256 under the invitation's secret over the device's key and IDs.
    public var proof: Data

    public static func make(for invitation: PairingInvitation, deviceID: UUID, deviceName: String, deviceKey: CompanionKeyPair) -> PairingRequest {
        PairingRequest(
            macID: invitation.macID, deviceID: deviceID, deviceName: deviceName, devicePublicKey: deviceKey.publicKey,
            proof: proofCode(secret: invitation.secret, macID: invitation.macID, deviceID: deviceID, devicePublicKey: deviceKey.publicKey)
        )
    }

    /// Run on the Mac: the request answers this invitation, in time, from someone who saw the code.
    public func verify(against invitation: PairingInvitation, now: Date = Date()) throws {
        try invitation.validate(now: now)
        guard macID == invitation.macID, devicePublicKey.count == 32 else { throw CompanionError.invalidProof }
        let message = Self.proofMessage(macID: macID, deviceID: deviceID, devicePublicKey: devicePublicKey)
        guard HMAC<SHA256>.isValidAuthenticationCode(proof, authenticating: message, using: SymmetricKey(data: invitation.secret)) else {
            throw CompanionError.invalidProof
        }
    }

    static func proofCode(secret: Data, macID: UUID, deviceID: UUID, devicePublicKey: Data) -> Data {
        let message = proofMessage(macID: macID, deviceID: deviceID, devicePublicKey: devicePublicKey)
        return Data(HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: secret)))
    }

    static func proofMessage(macID: UUID, deviceID: UUID, devicePublicKey: Data) -> Data {
        Data("parity-pair/v1|\(macID.uuidString)|\(deviceID.uuidString)|".utf8) + devicePublicKey
    }
}

/// The keys one pairing uses. Each side derives the same set independently.
public struct CompanionChannelKeys: Sendable {
    public let macToDevice: SymmetricKey
    public let deviceToMac: SymmetricKey
    /// Names this pairing to the relay (it can route by it, but can't decrypt anything with it).
    public let relayToken: Data

    /// On the iPhone, after scanning.
    public static func forDevice(deviceKey: CompanionKeyPair, deviceID: UUID, invitation: PairingInvitation) throws -> Self {
        try derive(shared: deviceKey.sharedSecret(with: invitation.macPublicKey), salt: invitation.secret,
                   macID: invitation.macID, deviceID: deviceID)
    }

    /// On the Mac, once `request.verify(against:)` has passed.
    public static func forMac(macKey: CompanionKeyPair, request: PairingRequest, invitation: PairingInvitation) throws -> Self {
        try derive(shared: macKey.sharedSecret(with: request.devicePublicKey), salt: invitation.secret,
                   macID: invitation.macID, deviceID: request.deviceID)
    }

    static func derive(shared: SharedSecret, salt: Data, macID: UUID, deviceID: UUID) throws -> Self {
        func key(_ purpose: String) -> SymmetricKey {
            shared.hkdfDerivedSymmetricKey(
                using: SHA256.self, salt: salt,
                sharedInfo: Data("parity-companion/v1|\(purpose)|\(macID.uuidString)|\(deviceID.uuidString)".utf8),
                outputByteCount: 32
            )
        }
        return Self(
            macToDevice: key("mac-to-device"),
            deviceToMac: key("device-to-mac"),
            relayToken: key("relay-token").withUnsafeBytes { Data($0) }
        )
    }

    init(macToDevice: SymmetricKey, deviceToMac: SymmetricKey, relayToken: Data) {
        self.macToDevice = macToDevice
        self.deviceToMac = deviceToMac
        self.relayToken = relayToken
    }

    /// For storing in the Keychain: 96 bytes, the two keys then the token.
    public var rawRepresentation: Data {
        macToDevice.withUnsafeBytes { Data($0) } + deviceToMac.withUnsafeBytes { Data($0) } + relayToken
    }

    public init(rawRepresentation data: Data) throws {
        guard data.count == 96 else { throw CompanionError.invalidKey }
        let bytes = [UInt8](data)
        macToDevice = SymmetricKey(data: bytes[0..<32])
        deviceToMac = SymmetricKey(data: bytes[32..<64])
        relayToken = Data(bytes[64..<96])
    }
}

/// One encrypted message. The header travels in the clear so it can be routed, but it's bound into
/// the authentication tag, so changing any of it makes the envelope fail to open.
public struct CompanionEnvelope: Codable, Sendable, Hashable {
    public static let currentVersion = 1

    public enum Kind: String, Codable, Sendable {
        case snapshot, alert, command, commandResult, syncProgress
    }

    public var version: Int
    public var kind: Kind
    public var sender: UUID
    public var recipient: UUID
    /// Increases with every message from the same sender, for replay protection.
    public var counter: UInt64
    /// Milliseconds since 1970.
    public var sentAt: Int64
    /// ChaCha20-Poly1305 combined box: nonce, ciphertext and tag.
    public var sealed: Data

    public static func seal<T: Encodable>(
        _ payload: T, kind: Kind, sender: UUID, recipient: UUID, counter: UInt64,
        key: SymmetricKey, now: Date = Date()
    ) throws -> CompanionEnvelope {
        var envelope = CompanionEnvelope(
            version: currentVersion, kind: kind, sender: sender, recipient: recipient, counter: counter,
            sentAt: Int64((now.timeIntervalSince1970 * 1000).rounded()), sealed: Data()
        )
        let plaintext = try CompanionCoding.encoder().encode(payload)
        envelope.sealed = try ChaChaPoly.seal(plaintext, using: key, authenticating: envelope.associatedData).combined
        return envelope
    }

    /// Decrypts and decodes. Throws `authenticationFailed` for a wrong key or any tampering.
    public func open<T: Decodable>(_ type: T.Type, key: SymmetricKey) throws -> T {
        guard version == Self.currentVersion else { throw CompanionError.unsupportedVersion(version) }
        let plaintext: Data
        do {
            plaintext = try ChaChaPoly.open(ChaChaPoly.SealedBox(combined: sealed), using: key, authenticating: associatedData)
        } catch {
            throw CompanionError.authenticationFailed
        }
        return try CompanionCoding.decoder().decode(T.self, from: plaintext)
    }

    public var sentDate: Date { Date(timeIntervalSince1970: Double(sentAt) / 1000) }

    var associatedData: Data {
        Data("parity-envelope/v\(version)|\(kind.rawValue)|\(sender.uuidString)|\(recipient.uuidString)|\(counter)|\(sentAt)".utf8)
    }

    /// For the push payload and the relay: compact JSON.
    public func encoded() throws -> Data { try CompanionCoding.encoder().encode(self) }

    public static func decode(_ data: Data) throws -> CompanionEnvelope {
        try CompanionCoding.decoder().decode(CompanionEnvelope.self, from: data)
    }
}

/// Hands out increasing counters for outgoing envelopes. Seeded from the clock (microseconds), so a
/// sender that restarts without saving its counter still counts up.
public struct CompanionSendCounter: Sendable {
    private var last: UInt64 = 0

    public init() {}

    public mutating func next(now: Date = Date()) -> UInt64 {
        let clock = UInt64(max(0, now.timeIntervalSince1970 * 1_000_000))
        last = max(last &+ 1, clock)
        return last
    }
}

/// Rejects envelopes already seen, and commands that are too old to act on.
public struct CompanionReplayGuard: Codable, Sendable {
    /// How far a command's send time may be from now.
    public var maximumSkew: TimeInterval
    private var lastCounter: [UUID: UInt64] = [:]

    public init(maximumSkew: TimeInterval = 5 * 60) {
        self.maximumSkew = maximumSkew
    }

    /// Checks the envelope is addressed to `recipient`, newer than anything accepted from its sender
    /// and, when `requireFresh` (commands), sent within `maximumSkew` of `now`. Records it if so.
    /// Call it only after `open` has succeeded, so a forged envelope can't advance the counter.
    public mutating func accept(_ envelope: CompanionEnvelope, recipient: UUID, requireFresh: Bool, now: Date = Date()) throws {
        guard envelope.recipient == recipient else { throw CompanionError.wrongRecipient }
        if requireFresh, abs(now.timeIntervalSince(envelope.sentDate)) > maximumSkew { throw CompanionError.stale }
        if let last = lastCounter[envelope.sender], envelope.counter <= last { throw CompanionError.replayed }
        lastCounter[envelope.sender] = envelope.counter
    }
}

extension Data {
    public func base64URLEncodedString() -> String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    public init?(base64URLEncoded string: String) {
        var s = string.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while s.count % 4 != 0 { s += "=" }
        self.init(base64Encoded: s)
    }
}
