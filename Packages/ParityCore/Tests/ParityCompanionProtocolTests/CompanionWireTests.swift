import Foundation
import Network
import Testing
@testable import ParityCompanionProtocol

@Suite("Companion wire messages")
struct CompanionWireTests {
    @Test("Every message survives encoding as one WebSocket message")
    func roundTrips() throws {
        let macID = UUID()
        let deviceID = UUID()
        let macKey = CompanionKeyPair()
        let deviceKey = CompanionKeyPair()
        let invitation = PairingInvitation.make(macID: macID, macName: "Cart A", macKey: macKey, role: .controller)
        let request = PairingRequest.make(for: invitation, deviceID: deviceID, deviceName: "iPad mini", deviceKey: deviceKey)
        let channel = try CompanionChannel.forMac(macKey: macKey, request: request, invitation: invitation)
        let snapshot = CompanionSnapshot(
            macID: macID, macName: "Cart A", appVersion: "0.6.4",
            generatedAt: Date(timeIntervalSince1970: 1_790_000_000), session: .init(name: "Test_Shoot", frameCount: 42)
        )
        let env = try channel.seal(snapshot, kind: .snapshot, sender: macID, recipient: deviceID, counter: 1)

        let messages: [CompanionWireMessage] = [
            .pair(request),
            .pairAck(PairingAck(accepted: true, macName: "Cart A", role: .controller)),
            .hello(deviceID: deviceID),
            .envelope(env),
            .revoked,
        ]
        for msg in messages {
            #expect(try CompanionWireMessage.decode(msg.encoded()) == msg)
        }
    }

    @Test("Envelopes use the plain JSON shape the relay reads")
    func relayShape() throws {
        let macKey = CompanionKeyPair(), deviceKey = CompanionKeyPair()
        let invitation = PairingInvitation.make(macID: UUID(), macName: "Cart A", macKey: macKey, role: .controller)
        let request = PairingRequest.make(for: invitation, deviceID: UUID(), deviceName: "iPhone", deviceKey: deviceKey)
        let channel = try CompanionChannel.forMac(macKey: macKey, request: request, invitation: invitation)
        let env = try channel.seal(CompanionCommandResult(requestID: UUID(), status: .accepted, message: "ok"),
                                   kind: .commandResult, sender: invitation.macID, recipient: request.deviceID, counter: 1)
        let json = try #require(try JSONSerialization.jsonObject(with: CompanionWireMessage.envelope(env).encoded()) as? [String: Any])
        #expect(json["type"] as? String == "envelope")
        let envelope = try #require(json["envelope"] as? [String: Any])
        #expect(envelope["kind"] as? String == "commandResult")
        #expect(envelope["sealed"] is String)
        let revoked = try #require(try JSONSerialization.jsonObject(with: CompanionWireMessage.revoked.encoded()) as? [String: Any])
        #expect(revoked as NSDictionary == ["type": "revoked"])
    }

    @Test("Empty and oversized messages are refused")
    func limits() {
        #expect(throws: CompanionWireError.emptyMessage) { _ = try CompanionWireMessage.decode(Data()) }
        let tooBig = Data(repeating: 0x20, count: CompanionBonjour.maxMessageBytes + 1)
        #expect(throws: CompanionWireError.messageTooLarge(CompanionBonjour.maxMessageBytes + 1)) {
            _ = try CompanionWireMessage.decode(tooBig)
        }
    }

    @Test("A message crosses a real WebSocket connection on this machine", .timeLimit(.minutes(1)))
    func loopback() async throws {
        let listener = try NWListener(using: CompanionWebSocket.parameters(), on: .any)
        let queue = DispatchQueue(label: "parity.test.ws")

        listener.newConnectionHandler = { connection in
            connection.start(queue: queue)
            CompanionWebSocket.receive(on: connection) { result in
                if case .message(let message) = result {
                    // Echo it back, as the Mac would answer.
                    CompanionWebSocket.send(message, over: connection)
                }
            }
        }
        let port = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<NWEndpoint.Port, Error>) in
            let once = Once()
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready: if once.claim() { cont.resume(returning: listener.port!) }
                case .failed(let e): if once.claim() { cont.resume(throwing: e) }
                default: break
                }
            }
            listener.start(queue: queue)
        }
        defer { listener.cancel() }

        // A WebSocket client needs a ws:// URL or a Bonjour service endpoint, not a bare host and port.
        let url = try #require(URL(string: "ws://127.0.0.1:\(port.rawValue)/"))
        let client = NWConnection(to: .url(url), using: CompanionWebSocket.parameters())
        client.start(queue: queue)
        defer { client.cancel() }

        let hello = CompanionWireMessage.hello(deviceID: UUID())
        CompanionWebSocket.send(hello, over: client)
        let echoed = await withCheckedContinuation { (cont: CheckedContinuation<CompanionWebSocket.Received, Never>) in
            CompanionWebSocket.receive(on: client) { cont.resume(returning: $0) }
        }
        guard case .message(let back) = echoed else {
            Issue.record("expected the message back, got \(echoed)")
            return
        }
        #expect(back == hello)
    }
}

private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func claim() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}
