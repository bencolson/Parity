import Foundation
import ParityCompanionProtocol
import Security

/// A Mac this iPhone is paired with. Secrets live in the Keychain, not here.
struct PairedMac: Codable, Identifiable, Hashable, Sendable {
    var id: UUID
    var name: String
    var role: CompanionRole
    var relayHost: String?
    var pairedAt: Date
    /// Built into the app to show what Parity looks like before pairing a real Mac.
    var isDemo = false
    /// The reply to the Mac's pairing code, kept until the Mac has received it.
    var pendingRequest: PairingRequest?
    /// Names the relay room where that reply can reach a Mac on another network. It only opens a
    /// room for the code's ten minutes, and the reply inside is still checked against the code.
    var pendingRelayToken: Data?
}

/// How the app is reaching a Mac right now.
enum MacConnection: Equatable, Sendable {
    case demo
    /// On the same network (Bonjour).
    case local
    /// Through the encrypted relay, e.g. over 5G.
    case relay
    /// Paired, but the Mac hasn't been reached yet.
    case waiting

    var label: String {
        switch self {
        case .demo: "Demo"
        case .local: "Same network"
        case .relay: "Via relay"
        case .waiting: "Not connected"
        }
    }
}

/// Keychain storage for each pairing's keys: this device's private key and the pairing's stored
/// secrets (`CompanionChannel.storedSecrets`: the Mac's public key and the pre-shared key).
/// Stored for this device only, and readable after first unlock so the notification extension can
/// decrypt alerts that arrive while the phone is locked.
enum PairingKeychain {
    static let service = "com.paritycapture.Parity.companion"

    struct Secrets: Codable {
        var deviceKey: Data
        var channel: Data
    }

    /// The pairing's HPKE channel, ready to seal for and open from that Mac.
    static func channel(for macID: UUID) -> CompanionChannel? {
        guard let secrets = load(for: macID), let key = try? CompanionKeyPair(rawRepresentation: secrets.deviceKey) else { return nil }
        return try? CompanionChannel(ownKey: key, stored: secrets.channel)
    }

    static func save(_ secrets: Secrets, for macID: UUID) throws {
        let data = try JSONEncoder().encode(secrets)
        let query = baseQuery(macID)
        SecItemDelete(query as CFDictionary)
        var add = query
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(add as CFDictionary, nil)
        guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }

    static func load(for macID: UUID) -> Secrets? {
        var query = baseQuery(macID)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return try? JSONDecoder().decode(Secrets.self, from: data)
    }

    static func delete(for macID: UUID) {
        SecItemDelete(baseQuery(macID) as CFDictionary)
    }

    private static func baseQuery(_ macID: UUID) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: macID.uuidString,
        ]
    }
}
