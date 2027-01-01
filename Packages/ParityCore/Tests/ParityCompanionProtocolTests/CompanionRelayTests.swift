import Foundation
import Testing
@testable import ParityCompanionProtocol

@Suite("Companion relay")
struct CompanionRelayTests {
    @Test("Relay URLs name the room and side")
    func urls() throws {
        let channel = try #require(CompanionRelay.url(host: "relay.example.com", room: .channel, side: .mac))
        #expect(channel.absoluteString == "wss://relay.example.com/v1/connect?side=mac")
        let pairing = try #require(CompanionRelay.url(host: "relay.example.com", room: .pairing, side: .device))
        #expect(pairing.absoluteString == "wss://relay.example.com/v1/pair?side=device")
    }

    @Test("Both sides derive the same relay tokens, and they differ by room and by QR code")
    func tokens() throws {
        let macKey = CompanionKeyPair(), deviceKey = CompanionKeyPair()
        let invitation = PairingInvitation.make(macID: UUID(), macName: "Cart A", macKey: macKey, role: .viewer)
        // The phone only has what it decoded from the QR link.
        let scanned = try PairingInvitation(url: invitation.url)
        #expect(scanned.pairingRoomToken == invitation.pairingRoomToken)
        #expect(invitation.pairingRoomToken.count == 32)
        #expect(invitation.pairingRoomToken.base64URLEncodedString().count == 43)

        let request = PairingRequest.make(for: scanned, deviceID: UUID(), deviceName: "iPhone", deviceKey: deviceKey)
        let onMac = try CompanionChannel.forMac(macKey: macKey, request: request, invitation: invitation)
        let onDevice = try CompanionChannel.forDevice(deviceKey: deviceKey, deviceID: request.deviceID, invitation: scanned)
        #expect(onMac.relayToken == onDevice.relayToken)
        #expect(onMac.relayToken != invitation.pairingRoomToken)

        let other = PairingInvitation.make(macID: invitation.macID, macName: "Cart A", macKey: macKey, role: .viewer)
        #expect(other.pairingRoomToken != invitation.pairingRoomToken)
    }

    @Test("A link refuses a token the relay wouldn't accept")
    @MainActor func rejectsBadToken() {
        #expect(CompanionRelayLink(host: CompanionRelay.defaultHost, room: .channel, side: .mac, token: Data(count: 16)) == nil)
    }

    /// Talks to the deployed relay, so it only runs with PARITY_RELAY_LIVE=1.
    @Test("Envelopes and pairing cross the deployed relay",
          .enabled(if: ProcessInfo.processInfo.environment["PARITY_RELAY_LIVE"] == "1"),
          .timeLimit(.minutes(1)))
    @MainActor func live() async throws {
        let host = ProcessInfo.processInfo.environment["PARITY_RELAY_HOST"] ?? CompanionRelay.defaultHost
        let macKey = CompanionKeyPair(), deviceKey = CompanionKeyPair()
        let invitation = PairingInvitation.make(macID: UUID(), macName: "Cart A", macKey: macKey, role: .controller)
        let request = PairingRequest.make(for: invitation, deviceID: UUID(), deviceName: "iPhone", deviceKey: deviceKey)

        // Pairing room: the phone asks before the Mac is there, and the relay holds the request.
        let phonePairing = try #require(CompanionRelayLink(host: host, room: .pairing, side: .device, token: invitation.pairingRoomToken))
        let macPairing = try #require(CompanionRelayLink(host: host, room: .pairing, side: .mac, token: invitation.pairingRoomToken))
        defer { phonePairing.stop(); macPairing.stop() }
        try await connect(phonePairing)
        #expect(phonePairing.send(.pair(request)))

        let received: CompanionWireMessage = try await withCheckedThrowingContinuation { cont in
            macPairing.onMessage = { cont.resume(returning: $0); macPairing.onMessage = { _ in } }
            macPairing.start()
        }
        guard case .pair(let delivered) = received else { Issue.record("Expected a pairing request"); return }
        try delivered.verify(against: invitation)

        let ack: CompanionWireMessage = try await withCheckedThrowingContinuation { cont in
            phonePairing.onMessage = { cont.resume(returning: $0); phonePairing.onMessage = { _ in } }
            macPairing.send(.pairAck(PairingAck(accepted: true, macName: "Cart A", role: .controller)))
        }
        guard case .pairAck(let answer) = ack else { Issue.record("Expected an answer"); return }
        #expect(answer.accepted)

        // Channel room: a sealed snapshot from the Mac opens on the phone.
        let onMac = try CompanionChannel.forMac(macKey: macKey, request: request, invitation: invitation)
        let onDevice = try CompanionChannel.forDevice(deviceKey: deviceKey, deviceID: request.deviceID, invitation: invitation)
        let mac = try #require(CompanionRelayLink(host: host, room: .channel, side: .mac, token: onMac.relayToken))
        let phone = try #require(CompanionRelayLink(host: host, room: .channel, side: .device, token: onDevice.relayToken))
        defer { mac.stop(); phone.stop() }
        try await connect(mac)
        try await connect(phone)

        let snapshot = CompanionSnapshot(macID: invitation.macID, macName: "Cart A", appVersion: "test", generatedAt: Date(), session: nil)
        let env = try onMac.seal(snapshot, kind: .snapshot, sender: invitation.macID, recipient: request.deviceID, counter: 1)
        let relayed: CompanionWireMessage = try await withCheckedThrowingContinuation { cont in
            phone.onMessage = { cont.resume(returning: $0); phone.onMessage = { _ in } }
            mac.send(.envelope(env))
        }
        guard case .envelope(let got) = relayed else { Issue.record("Expected an envelope"); return }
        #expect(try onDevice.open(got, as: CompanionSnapshot.self).macName == "Cart A")
    }

    @MainActor private func connect(_ link: CompanionRelayLink) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            link.onConnected = { up in
                guard up else { return }
                link.onConnected = { _ in }
                cont.resume()
            }
            link.start()
        }
    }
}
