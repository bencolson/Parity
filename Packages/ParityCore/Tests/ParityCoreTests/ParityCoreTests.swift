import Foundation
import Testing
@testable import ParityCore

@Suite struct XXHashTests {
    @Test func knownVectors() {
        #expect(XXHash64.hash(Data()) == 0xEF46DB3751D8E999)
        #expect(XXHash64.hash(Data("a".utf8)) == 0xD24EC4F1A98C6E5B)
        #expect(XXHash64.hash(Data("abc".utf8)) == 0x44BC2CF5AD770999)
        #expect(XXHash64.hash(Data("Nobody inspects the spammish repetition".utf8)) == 0xFBCEA83C8A378BF1)
    }

    @Test func streamingMatchesOneShot() {
        let data = Data((0..<10_007).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        var h = XXHash64()
        var i = 0
        for step in [1, 3, 31, 32, 33, 100, 4096] where i < data.count {
            let end = min(data.count, i + step)
            h.update(data.slice(i, end - i)); i = end
        }
        h.update(data.slice(i, data.count - i))
        #expect(h.digest() == XXHash64.hash(data))
    }
}

@Suite struct InspectorTests {
    @Test func intactCR3() throws {
        let file = SyntheticCR3.make(.init())
        let ins = try CR3Inspector.inspect(DataSource(file))
        #expect(ins.header == .cr3)
        #expect(ins.health == .intact)
        #expect(ins.structureOK)
        #expect(ins.zeroSamples == 0)
        #expect(ins.metadata?.dateTimeOriginal == "2026:01:15 10:00:00")
        #expect(ins.metadata?.subSecTimeOriginal == "20")
        #expect(ins.metadata?.bodySerial == "000000001234")
        #expect(ins.metadata?.model == "Canon EOS R5m2")
        #expect(ins.metadata?.iso == 400)
        #expect(ins.metadata?.exposureTime == 1.0 / 250)
        #expect(ins.metadata?.fNumber == 2.8)
        #expect(ins.metadata?.fileNumber == 1000001)
    }

    @Test func crxpStubKeepsIdentity() throws {
        let full = SyntheticCR3.make(.init())
        let stub = SyntheticCR3.stub(of: full)
        let a = try CR3Inspector.inspect(DataSource(full))
        let b = try CR3Inspector.inspect(DataSource(stub))
        #expect(b.header == .crxpStub)
        #expect(b.health == .proxyStub)
        #expect(a.size == b.size)
        #expect(a.key == b.key)
    }

    @Test func zeroFilledFtypIsCorrupt() throws {
        var file = SyntheticCR3.make(.init())
        file.replaceSubrange(131_072..<file.count - 8, with: Data(count: file.count - 8 - 131_072))
        let ins = try CR3Inspector.inspect(DataSource(file))
        #expect(ins.header == .cr3)
        #expect(ins.health == .corrupt)
    }

    @Test func truncatedFileDetected() throws {
        let file = SyntheticCR3.make(.init())
        let ins = try CR3Inspector.inspect(DataSource(file.prefix(file.count - 1000)))
        #expect(ins.health == .truncated)
    }

    @Test func sizeCollisionStillDistinct() throws {
        let a = try CR3Inspector.inspect(DataSource(SyntheticCR3.make(.init(subSec: "20", seed: 1))))
        let b = try CR3Inspector.inspect(DataSource(SyntheticCR3.make(.init(subSec: "53", seed: 2))))
        #expect(a.size == b.size)
        #expect(a.key != b.key)
    }

    @Test func previewExtraction() throws {
        let dir = try TempDir.make()
        let url = dir.appendingPathComponent("a.CR3")
        try SyntheticCR3.make(.init()).write(to: url)
        let jpeg = try CR3Inspector.previewJPEG(url: url)
        #expect(jpeg?.count == 30_006)
    }

    @Test func naiveTime() {
        let t = CaptureMetadata.naiveSeconds("2026:01:15 10:00:00", subSec: "20")!
        let expected = ISO8601DateFormatter().date(from: "2026-01-15T10:00:00Z")!.timeIntervalSince1970 + 0.2
        #expect(abs(t - expected) < 0.0001)
    }
}

/// End-to-end: session with an intact file, a trashed file and a crxp stub; card with those plus a
/// missing shot and a frame from an older shoot. Camera clock is two weeks behind.
@Suite struct EndToEndTests {
    struct Fixture {
        var root: URL
        var session: URL
        var card: CardRef
        var stubURL: URL
        var cardFiles: [URL]
    }

    func fixture(cameraSkewDays: Int = 14) throws -> Fixture {
        let root = try TempDir.make()
        let session = root.appendingPathComponent("Day1")
        let capture = session.appendingPathComponent("Capture/StudioA")
        let trash = session.appendingPathComponent("Trash")
        let dcim = root.appendingPathComponent("CARD/DCIM/100EOSR5")
        for d in [capture, trash, dcim] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
        FileManager.default.createFile(atPath: session.appendingPathComponent("Day1.cosessiondb").path, contents: Data())

        // Real shoot happened "today"; camera thinks it's two weeks earlier.
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy:MM:dd HH:mm:ss"
        let realBase = Calendar.current.startOfDay(for: Date()).addingTimeInterval(12 * 3600)
        func shot(_ minute: Int, sub: String, seed: UInt64, days: Int = 0) -> (Data, Date) {
            let real = realBase.addingTimeInterval(Double(minute * 60) + Double(days * 86400))
            let cam = real.addingTimeInterval(-Double(cameraSkewDays * 86400))
            return (SyntheticCR3.make(.init(dateTimeOriginal: fmt.string(from: cam), subSec: sub, payloadSize: 1_500_000, seed: seed)), real)
        }

        let intact = shot(0, sub: "10", seed: 1)
        let trashed = shot(1, sub: "11", seed: 2)
        let broken = shot(2, sub: "12", seed: 3)
        let missing = shot(3, sub: "13", seed: 4)
        let neighbour = shot(4, sub: "14", seed: 5)
        let oldShoot = shot(0, sub: "15", seed: 6, days: -40)

        func put(_ d: Data, _ url: URL, created: Date) throws {
            try d.write(to: url)
            try FileManager.default.setAttributes([.creationDate: created.addingTimeInterval(3), .modificationDate: created.addingTimeInterval(3)], ofItemAtPath: url.path)
        }
        try put(intact.0, capture.appendingPathComponent("260115_DEMO_0001.CR3"), created: intact.1)
        try put(trashed.0, trash.appendingPathComponent("260115_DEMO_0002.CR3"), created: trashed.1)
        let stubURL = capture.appendingPathComponent("260115_DEMO_0003.CR3")
        try put(SyntheticCR3.stub(of: broken.0), stubURL, created: broken.1)
        try put(neighbour.0, capture.appendingPathComponent("260115_DEMO_0004.CR3"), created: neighbour.1)

        var cardFiles: [URL] = []
        for (i, s) in [intact, trashed, broken, missing, neighbour, oldShoot].enumerated() {
            let u = dcim.appendingPathComponent(String(format: "IMG_00%02d.CR3", i))
            try s.0.write(to: u)
            cardFiles.append(u)
        }
        let card = CardRef(id: "TEST-CARD", volumeURL: root.appendingPathComponent("CARD"), name: "EOS_DIGITAL", capacity: nil, isRemovable: true)
        return Fixture(root: root, session: session, card: card, stubURL: stubURL, cardFiles: cardFiles)
    }

    @Test func classifyRepairRecover() throws {
        let fx = try fixture()
        let storeDir = fx.root.appendingPathComponent("support")
        let store = try IndexStore(directory: storeDir)
        let sessions = SessionLocator.sessions(under: [fx.root])
        #expect(sessions.count == 1)

        var project = ProjectScanner.scan(sessions: sessions, store: store)
        #expect(project.files.count == 4)
        #expect(project.stubs.count == 1)

        // Two-week camera clock error detected and compensated.
        let clock = try #require(project.clock.bodies["000000001234"])
        #expect(clock.isSignificant)
        #expect(abs(clock.offset - 14 * 86400) < 10)

        let cardFiles = CardScanner.scan(fx.card)
        #expect(cardFiles.count == 6)
        var report = Reconciler.reconcile(card: fx.card, files: cardFiles, project: project)
        #expect(report.count(.intact) == 2)
        #expect(report.count(.trashed) == 1)
        #expect(report.count(.repair) == 1)
        #expect(report.count(.missing) == 1)
        #expect(report.count(.ignored) == 1)
        let miss = report.items(.missing)[0]
        #expect(miss.plan?.neighborFolder == "Capture/StudioA")
        #expect(miss.plan?.destination.lastPathComponent == "Recovered")
        #expect(!Reconciler.gate(report, resolutions: store.resolutions(), requireHashVerification: false).isSafe)

        // Repair the stub in place and recover the missing shot.
        let op = Operator(store: store, audit: AuditLog(directory: storeDir))
        let rec = try op.repair(report.items(.repair)[0], cardID: fx.card.id)
        #expect(rec.destination?.resolvingSymlinksInPath() == fx.stubURL.resolvingSymlinksInPath())
        #expect(try XXHash64.hashFile(fx.stubURL) == XXHash64.hashFile(fx.cardFiles[2]))
        let rcv = try op.recover(miss, cardID: fx.card.id)
        #expect(rcv.destination?.deletingLastPathComponent().lastPathComponent == "Recovered")

        // Never overwrite a non-stub.
        #expect(throws: ParityError.self) { try op.repair(report.items(.repair)[0], cardID: fx.card.id) }

        project = ProjectScanner.scan(sessions: sessions, store: store)
        #expect(project.stubs.isEmpty)
        report = Reconciler.reconcile(card: fx.card, files: cardFiles, project: project)
        #expect(report.count(.intact) == 4)
        #expect(report.count(.repair) == 0)
        #expect(report.count(.missing) == 0)
        #expect(Reconciler.gate(report, resolutions: store.resolutions(), requireHashVerification: false).isSafe)
        #expect(!Reconciler.gate(report, resolutions: store.resolutions(), requireHashVerification: true).isSafe)

        for item in report.items where item.verdict == .intact || item.verdict == .trashed {
            #expect(try op.verify(item, cardID: fx.card.id))
        }
        #expect(Reconciler.gate(report, resolutions: store.resolutions(), requireHashVerification: true).isSafe)

        // Opt-in deletion from card, hash verified.
        let del = report.items(.intact)[0]
        _ = try op.deleteFromCard(del, cardID: fx.card.id, hashVerify: true)
        #expect(!FileManager.default.fileExists(atPath: del.file.url.path))
        #expect(FileManager.default.fileExists(atPath: del.match!.url.path))
    }

    @Test func timelineAndCardRequests() throws {
        let fx = try fixture(cameraSkewDays: 0)
        let project = ProjectScanner.scan(sessions: SessionLocator.sessions(under: [fx.root]), store: nil)
        let (days, requests) = TimelineBuilder.build(project, seen: [])
        #expect(days.count == 1)
        #expect(days[0].proxies == 1)
        #expect(requests.count == 1)
        #expect(requests[0].proxies == 1)

        let report = Reconciler.reconcile(card: fx.card, files: CardScanner.scan(fx.card), project: project)
        let seen = Set(report.relevant.compactMap { $0.file.key?.description })
        let after = TimelineBuilder.build(project, seen: seen)
        #expect(after.days[0].unseen == 0)
    }

    @Test func previewCachePurgeMatchesOnlyCaches() throws {
        let dir = try TempDir.make()
        let raw = dir.appendingPathComponent("260115_DEMO_0009.CR3")
        FileManager.default.createFile(atPath: raw.path, contents: Data())
        let cache = dir.appendingPathComponent("CaptureOne/Cache/Proxies")
        let settings = dir.appendingPathComponent("CaptureOne/Settings153")
        for d in [cache, settings] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
        for n in ["260115_DEMO_0009.CR3.cop", "260115_DEMO_0009.cot", "260115_DEMO_0010.CR3.cop"] {
            FileManager.default.createFile(atPath: cache.appendingPathComponent(n).path, contents: Data())
        }
        FileManager.default.createFile(atPath: settings.appendingPathComponent("260115_DEMO_0009.CR3.cos").path, contents: Data())
        let found = PreviewCache.cacheFiles(for: [raw]).map(\.lastPathComponent).sorted()
        #expect(found == ["260115_DEMO_0009.CR3.cop", "260115_DEMO_0009.cot"])
    }

    @Test func unreadableCardFileCanBeAcknowledged() throws {
        let root = try TempDir.make()
        let dcim = root.appendingPathComponent("CARD/DCIM/100EOSR5")
        try FileManager.default.createDirectory(at: dcim, withIntermediateDirectories: true)
        let badFile = dcim.appendingPathComponent("IMG_9999.CR3")
        try Data("not-a-cr3".utf8).write(to: badFile)

        let card = CardRef(id: "CARD-UNREADABLE", volumeURL: root.appendingPathComponent("CARD"), name: "EOS_DIGITAL", capacity: nil, isRemovable: true)
        let project = ProjectSnapshot(sessions: [], files: [])
        let report = Reconciler.reconcile(card: card, files: CardScanner.scan(card), project: project)
        #expect(report.count(.unreadable) == 1)

        let item = try #require(report.items(.unreadable).first)
        #expect(item.file.key == nil)
        #expect(!Reconciler.gate(report, resolutions: [:], requireHashVerification: false).isSafe)

        let key = item.resolutionKey(cardID: card.id)
        #expect(Reconciler.gate(report, resolutions: [key: [.acknowledged]], requireHashVerification: false).isSafe)
    }

    @Test func timelineRespectsProxyGracePeriod() throws {
        let fx = try fixture(cameraSkewDays: 0)
        let scanned = ProjectScanner.scan(sessions: SessionLocator.sessions(under: [fx.root]), store: nil)
        let stubMod = try #require(scanned.stubs.first?.modified)

        // 30s after stub modification: within 90s grace period -> not flagged as proxy yet.
        let fresh = ProjectSnapshot(sessions: scanned.sessions, files: scanned.files, scannedAt: stubMod.addingTimeInterval(30))
        let duringGrace = TimelineBuilder.build(fresh, seen: [], proxyGracePeriod: 90)
        #expect(duringGrace.days[0].proxies == 0)
        #expect(duringGrace.requests.allSatisfy { $0.proxies == 0 })

        // 120s after stub modification: past 90s grace period -> flagged as proxy.
        let settled = ProjectSnapshot(sessions: scanned.sessions, files: scanned.files, scannedAt: stubMod.addingTimeInterval(120))
        let afterGrace = TimelineBuilder.build(settled, seen: [], proxyGracePeriod: 90)
        #expect(afterGrace.days[0].proxies == 1)
        #expect(afterGrace.requests.contains { $0.proxies == 1 })
    }
}

/// Writes a demo session + card folder for manual testing of the app:
///   PARITY_FIXTURE_DIR=/tmp/x swift test --filter writeDemoFixture
@Suite struct DemoFixture {
    @Test func writeDemoFixture() throws {
        guard let dir = ProcessInfo.processInfo.environment["PARITY_FIXTURE_DIR"] else { return }
        let root = URL(fileURLWithPath: dir)
        let session = root.appendingPathComponent("Session/260115_DEMO")
        let capture = session.appendingPathComponent("Capture/StudioA")
        let trash = session.appendingPathComponent("Trash")
        let card = root.appendingPathComponent("Card/DCIM/100EOSR5")
        for d in [capture, trash, card] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
        FileManager.default.createFile(atPath: session.appendingPathComponent("260115_DEMO.cosessiondb").path, contents: Data())
        let fmt = DateFormatter(); fmt.dateFormat = "yyyy:MM:dd HH:mm:ss"
        let base = Date().addingTimeInterval(-3 * 3600)
        for i in 0..<40 {
            let real = base.addingTimeInterval(Double(i * 45))
            let cam = real.addingTimeInterval(-14 * 86400)   // camera clock two weeks behind
            let data = SyntheticCR3.make(.init(dateTimeOriginal: fmt.string(from: cam), subSec: String(format: "%02d", i), payloadSize: 1_200_000, seed: UInt64(i + 1)))
            try data.write(to: card.appendingPathComponent(String(format: "IMG_00%02d.CR3", i)))
            let name = String(format: "260115_DEMO_00%02d.CR3", i)
            let dst: URL? = i == 7 || i == 22 ? nil                                   // never transferred
                : i == 5 ? trash.appendingPathComponent(name)                         // trashed in C1
                : capture.appendingPathComponent(name)
            guard let dst else { continue }
            try ([11, 12, 30].contains(i) ? SyntheticCR3.stub(of: data) : data).write(to: dst)   // crxp proxies
            try FileManager.default.setAttributes([.creationDate: real.addingTimeInterval(4)], ofItemAtPath: dst.path)
        }
    }
}
