import CryptoKit
import Foundation
import Testing
@testable import ParityCompanionProtocol

@Suite("Pairing")
struct PairingTests {
    let macID = UUID()
    let deviceID = UUID()
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test("An invitation survives the QR link and is refused once expired")
    func invitationRoundTrip() throws {
        let mac = CompanionKeyPair()
        let invitation = PairingInvitation.make(macID: macID, macName: "Cart A", macKey: mac, role: .viewer, now: now)
        #expect(invitation.url.absoluteString.hasPrefix("parity://pair?i="))
        let scanned = try PairingInvitation(string: invitation.url.absoluteString)
        #expect(scanned == invitation)
        #expect(scanned.role == .viewer && scanned.secret.count == 32)
        try scanned.validate(now: now.addingTimeInterval(60))
        #expect(throws: CompanionError.invitationExpired) {
            try scanned.validate(now: now.addingTimeInterval(PairingInvitation.defaultLifetime + 1))
        }
    }

    @Test("Codes that aren't Parity invitations are rejected")
    func badCodes() {
        for code in ["https://paritycapture.com", "parity://pair", "parity://pair?i=bm90IGpzb24", "parity://other?i=e30", ""] {
            #expect(throws: (any Error).self, "\(code)") { try PairingInvitation(string: code) }
        }
    }

    @Test("Both sides build matching channels, and only from the right code")
    func keyAgreement() throws {
        let mac = CompanionKeyPair(), phone = CompanionKeyPair()
        let invitation = PairingInvitation.make(macID: macID, macName: "Cart A", macKey: mac, role: .controller, now: now)
        let request = PairingRequest.make(for: invitation, deviceID: deviceID, deviceName: "Ben's iPhone", deviceKey: phone)
        try request.verify(against: invitation, now: now)

        let phoneSide = try CompanionChannel.forDevice(deviceKey: phone, deviceID: deviceID, invitation: invitation)
        let macSide = try CompanionChannel.forMac(macKey: mac, request: request, invitation: invitation)
        #expect(phoneSide.relayToken == macSide.relayToken)
        #expect(phoneSide.peerPublicKey.rawRepresentation == mac.publicKey)
        #expect(macSide.peerPublicKey.rawRepresentation == phone.publicKey)

        // Someone who never saw the code can't produce a valid proof.
        var forged = request
        forged.proof = Data(repeating: 0, count: 32)
        #expect(throws: CompanionError.invalidProof) { try forged.verify(against: invitation, now: now) }
        // A different code (another secret) can't be answered with this request.
        let other = PairingInvitation.make(macID: macID, macName: "Cart A", macKey: mac, role: .controller, now: now)
        #expect(throws: CompanionError.invalidProof) { try request.verify(against: other, now: now) }

        // The channel survives the Keychain round trip.
        let restored = try CompanionChannel(ownKey: phone, stored: phoneSide.storedSecrets)
        #expect(restored.storedSecrets == phoneSide.storedSecrets)
        let sealed = try macSide.seal(CompanionCommandRequest(command: .refresh), kind: .command, sender: macID, recipient: deviceID, counter: 1)
        #expect(try restored.open(sealed, as: CompanionCommandRequest.self).command == .refresh)
    }
}

@Suite("Envelopes")
struct EnvelopeTests {
    let mac = UUID(), phone = UUID()
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    /// A Mac and a phone paired through one invitation, plus a stranger who wasn't.
    private func pairing() throws -> (mac: CompanionChannel, phone: CompanionChannel, stranger: CompanionChannel) {
        let macKey = CompanionKeyPair(), phoneKey = CompanionKeyPair()
        let invitation = PairingInvitation.make(macID: mac, macName: "Cart A", macKey: macKey, role: .controller, now: now)
        let request = PairingRequest.make(for: invitation, deviceID: phone, deviceName: "iPhone", deviceKey: phoneKey)
        let macSide = try CompanionChannel.forMac(macKey: macKey, request: request, invitation: invitation)
        let phoneSide = try CompanionChannel.forDevice(deviceKey: phoneKey, deviceID: phone, invitation: invitation)
        // Same Mac public key, but a different QR code (so a different pre-shared key).
        let otherCode = PairingInvitation.make(macID: mac, macName: "Cart A", macKey: macKey, role: .controller, now: now)
        let stranger = try CompanionChannel.forDevice(deviceKey: CompanionKeyPair(), deviceID: phone, invitation: otherCode)
        return (macSide, phoneSide, stranger)
    }

    private func sampleSnapshot() -> CompanionSnapshot {
        CompanionSnapshot(
            macID: mac, macName: "Cart A", appVersion: "0.7.0", generatedAt: now,
            session: .init(name: "2027-01-12_Lookbook", frameCount: 1_482, cameras: [.init(name: "EOS R5m2 #4821", frames: 1_482)]),
            backups: [.init(id: "a", volumeName: "Cart_A", mode: .sync, health: .verified, detail: "1,482 CR3 · checksums match")],
            checksumSummary: .init("All 1,482 checksums match", tone: .ok),
            wrapReport: "Wrap report"
        )
    }

    @Test("A sealed snapshot opens on the paired phone, and nowhere else")
    func roundTrip() throws {
        let (macSide, phoneSide, stranger) = try pairing()
        let snapshot = sampleSnapshot()
        let envelope = try macSide.seal(snapshot, kind: .snapshot, sender: mac, recipient: phone, counter: 1, now: now)
        #expect(envelope.version == 2 && envelope.encapsulatedKey.count == 32)
        let wire = try envelope.encoded()
        let received = try CompanionEnvelope.decode(wire)
        #expect(try phoneSide.open(received, as: CompanionSnapshot.self) == snapshot)
        // The session name never appears in what travels.
        #expect(String(decoding: wire, as: UTF8.self).contains("Lookbook") == false)
        // Not with another pairing's keys, and not by the sender itself.
        #expect(throws: CompanionError.authenticationFailed) { try stranger.open(received, as: CompanionSnapshot.self) }
        #expect(throws: CompanionError.authenticationFailed) { try macSide.open(received, as: CompanionSnapshot.self) }
    }

    @Test("Only the paired phone can send the Mac a command")
    func senderIsAuthenticated() throws {
        let (macSide, phoneSide, stranger) = try pairing()
        let real = try phoneSide.seal(CompanionCommandRequest(command: .syncNow), kind: .command, sender: phone, recipient: mac, counter: 1)
        #expect(try macSide.open(real, as: CompanionCommandRequest.self).command == .syncNow)
        // Someone who knows the Mac's public key, but not the pairing, can't forge one.
        let forged = try stranger.seal(CompanionCommandRequest(command: .syncNow), kind: .command, sender: phone, recipient: mac, counter: 2)
        #expect(throws: CompanionError.authenticationFailed) { try macSide.open(forged, as: CompanionCommandRequest.self) }
    }

    @Test("Changing any header field breaks the envelope")
    func headerIsAuthenticated() throws {
        let (macSide, phoneSide, _) = try pairing()
        let envelope = try phoneSide.seal(
            CompanionCommandRequest(command: .syncNow, issuedAt: now), kind: .command,
            sender: phone, recipient: mac, counter: 7, now: now
        )
        var tampered = [envelope, envelope, envelope, envelope, envelope, envelope]
        tampered[0].kind = .alert
        tampered[1].sender = UUID()
        tampered[2].recipient = UUID()
        tampered[3].counter = 8
        tampered[4].sentAt += 1
        tampered[5].encapsulatedKey[0] ^= 0x01
        for t in tampered {
            #expect(throws: CompanionError.authenticationFailed) { try macSide.open(t, as: CompanionCommandRequest.self) }
        }
        var flipped = envelope
        flipped.sealed[flipped.sealed.count / 2] ^= 0x01
        #expect(throws: CompanionError.authenticationFailed) { try macSide.open(flipped, as: CompanionCommandRequest.self) }
    }

    @Test("Replays, misdirected and stale commands are refused")
    func replayGuard() throws {
        let (_, phoneSide, _) = try pairing()
        var guardian = CompanionReplayGuard()
        func command(_ counter: UInt64, sentAt: Date, to recipient: UUID? = nil) throws -> CompanionEnvelope {
            try phoneSide.seal(CompanionCommandRequest(command: .pauseBackups), kind: .command,
                               sender: phone, recipient: recipient ?? mac, counter: counter, now: sentAt)
        }
        let first = try command(10, sentAt: now)
        try guardian.accept(first, recipient: mac, requireFresh: true, now: now)
        #expect(throws: CompanionError.replayed) { try guardian.accept(first, recipient: mac, requireFresh: true, now: now) }
        #expect(throws: CompanionError.replayed) {
            try guardian.accept(try command(9, sentAt: now), recipient: mac, requireFresh: true, now: now)
        }
        #expect(throws: CompanionError.wrongRecipient) {
            try guardian.accept(try command(11, sentAt: now, to: UUID()), recipient: mac, requireFresh: true, now: now)
        }
        let old = try command(12, sentAt: now.addingTimeInterval(-600))
        #expect(throws: CompanionError.stale) { try guardian.accept(old, recipient: mac, requireFresh: true, now: now) }
        // A snapshot held by the relay for a while is still fine to show.
        try guardian.accept(old, recipient: mac, requireFresh: false, now: now)
    }

    @Test("Send counters always increase, even when the clock steps back")
    func counters() {
        var counter = CompanionSendCounter()
        let a = counter.next(now: now)
        let b = counter.next(now: now)
        let c = counter.next(now: now.addingTimeInterval(-3600))
        #expect(a < b && b < c)
        #expect(a == UInt64(now.timeIntervalSince1970 * 1_000_000))
    }
}

@Suite("Roles and commands")
struct RoleTests {
    @Test("Viewers can only refresh; controllers can do everything")
    func roles() {
        for command in CompanionCommand.allCases {
            #expect(CompanionRole.controller.allows(command))
            #expect(CompanionRole.viewer.allows(command) == (command == .refresh))
        }
        let request = CompanionCommandRequest(command: .syncNow)
        #expect(CompanionCommandResult.check(request, role: .viewer)?.status == .notAllowed)
        #expect(CompanionCommandResult.check(request, role: .controller) == nil)
    }

    @Test("A Safety Hold always answers with the Mac-only message")
    func heldOnMac() {
        let result = CompanionCommandResult.heldOnMac(CompanionCommandRequest(command: .syncNow), volumes: ["Cart_B"])
        #expect(result.status == .heldOnMac)
        #expect(result.message == "Held on Mac (Cart_B) — review on workstation")
    }

    @Test("The overall tone is the worst one shown")
    func overallTone() {
        var s = CompanionSnapshot(macID: UUID(), macName: "Cart A", appVersion: "1", generatedAt: Date(),
                                  session: .init(name: "Shoot", frameCount: 10))
        #expect(s.overallTone == .ok)
        s.backups = [.init(id: "a", volumeName: "A", mode: .sync, health: .behind, detail: "")]
        #expect(s.overallTone == .warning)
        s.notices = [.init(id: "n", tone: .problem, text: "Wrong session open")]
        #expect(s.overallTone == .problem)
    }

    @Test("Only frame-threatening alerts break through Focus, and only Backup finished starts off")
    func alertDefaults() {
        let timeSensitive = CompanionAlertCategory.allCases.filter(\.isTimeSensitive)
        #expect(Set(timeSensitive) == [.wrongSession, .droppedFrames, .incompleteTransfers, .lowSpace, .checksumMismatch])
        #expect(CompanionAlertCategory.allCases.filter { !$0.isOnByDefault } == [.backupFinished])
    }
}
