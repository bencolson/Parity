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

        // Opt-in deletion from card requires at least one connected, verified backup (#136).
        let del = report.items(.intact)[0]
        let backupRoot = fx.root.appendingPathComponent("BackupDrive/\(del.match!.session.name)", isDirectory: true)
        try FileManager.default.createDirectory(at: backupRoot, withIntermediateDirectories: true)
        let backupDest = BackupDestination(
            primarySessionID: del.match!.session.id,
            backupURL: backupRoot,
            volumeName: "BackupA",
            syncMode: .sync
        )
        let syncPlan = BackupPlanner.plan(
            primarySession: del.match!.session,
            destination: backupDest,
            store: store,
            policy: BackupSyncPolicy(settleWindow: 0)
        )
        let syncRes = BackupSyncer.execute(plan: syncPlan, store: store, audit: nil)
        #expect(syncRes.succeeded)

        _ = try op.deleteFromCard(del, cardID: fx.card.id, backupDestinations: [backupDest], allowSameDriveBackup: true)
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

    @Test func skippedVerificationStopsRequestsButKeepsIncompleteFlagged() throws {
        let fx = try fixture(cameraSkewDays: 0)
        let project = ProjectScanner.scan(sessions: SessionLocator.sessions(under: [fx.root]), store: nil)
        let before = TimelineBuilder.build(project, seen: [])
        let unchecked = Set(before.requests.flatMap(\.uncheckedKeys))
        #expect(!unchecked.isEmpty)
        #expect(before.requests.allSatisfy { $0.uncheckedKeys.count == $0.unchecked })

        let after = TimelineBuilder.build(project, seen: [], waived: unchecked)
        #expect(after.days[0].unseen == 0)
        #expect(after.days[0].waived == unchecked.count)
        #expect(after.days[0].proxies == before.days[0].proxies)
        // Only the incomplete frame is still requested.
        #expect(after.requests.reduce(0) { $0 + $1.frames } == before.days[0].proxies)
        #expect(after.requests.allSatisfy { $0.uncheckedKeys.isEmpty })

        // Seen on a card later wins over skipped.
        let seenLater = TimelineBuilder.build(project, seen: unchecked, waived: unchecked)
        #expect(seenLater.days[0].waived == 0)

        // The wrap report doesn't count skipped frames as verified.
        let notes = WrapNotes.format(project: project, days: after.days, gaps: [], resolutions: [:], backups: [])
        #expect(notes.contains("\(unchecked.count) not verified (card wiped)"))
        #expect(notes.contains("0 verified on cards"))
    }

    @Test func missingFrameDiagnosisNamesNeighboursAndLocations() throws {
        let fx = try fixture(cameraSkewDays: 0)
        let project = ProjectScanner.scan(sessions: SessionLocator.sessions(under: [fx.root]), store: nil)
        let report = Reconciler.reconcile(card: fx.card, files: CardScanner.scan(fx.card), project: project)
        let missing = try #require(report.items(.missing).first)
        let d = FrameDiagnostics.diagnose(missing, project: project)
        #expect(d.cardFile.lastPathComponent == "IMG_0003.CR3")
        #expect(d.cardPath.hasSuffix("100EOSR5/IMG_0003.CR3"))
        #expect(d.before?.location == "Day1/Capture/StudioA/260115_DEMO_0003.CR3")
        #expect(d.after?.location == "Day1/Capture/StudioA/260115_DEMO_0004.CR3")
        #expect(d.recoverTo == "Day1/Capture/Recovered")
        #expect(d.findings.first?.contains("either side") == true)
        #expect(d.sameName.isEmpty)
    }

    @Test func timelineSegmentsRevealTheirSessionFolder() throws {
        let fx = try fixture(cameraSkewDays: 0)
        let project = ProjectScanner.scan(sessions: SessionLocator.sessions(under: [fx.root]), store: nil)
        let (days, _) = TimelineBuilder.build(project, seen: [])
        let segs = days.flatMap(\.lanes).flatMap(\.segments)
        #expect(segs.reduce(0) { $0 + $1.files.count } == segs.reduce(0) { $0 + $1.frames })
        let proxy = try #require(segs.first { $0.coverage == .proxy })
        #expect(proxy.revealTarget?.files.map(\.lastPathComponent) == ["260115_DEMO_0003.CR3"])
        #expect(proxy.revealTarget?.folder.lastPathComponent == "StudioA")
    }

    @Test func sessionWithoutCardVerificationAsksOnlyForIncompleteFrames() throws {
        let fx = try fixture(cameraSkewDays: 0)
        let project = ProjectScanner.scan(sessions: SessionLocator.sessions(under: [fx.root]), store: nil)
        let before = TimelineBuilder.build(project, seen: [])
        let unchecked = before.requests.flatMap(\.uncheckedKeys)
        let sessions = Set(project.sessions.map(\.id))

        // Applies over ranges already skipped one by one.
        let after = TimelineBuilder.build(project, seen: [], waived: [unchecked[0]], exemptSessions: sessions)
        #expect(after.days[0].unseen == 0 && after.days[0].waived == 0)
        #expect(after.days[0].exempt == unchecked.count)
        #expect(after.days[0].proxies == before.days[0].proxies)
        #expect(after.requests.reduce(0) { $0 + $1.frames } == before.days[0].proxies)
        let notes = WrapNotes.format(project: project, days: after.days, gaps: [], resolutions: [:], backups: [])
        #expect(notes.contains("total · card verification skipped"))
        #expect(!notes.contains("verified on cards") && !notes.contains("not verified") && !notes.contains("unchecked"))

        // A frame that has been seen on a card still counts as verified.
        let seen = TimelineBuilder.build(project, seen: [unchecked[0]], exemptSessions: sessions)
        #expect(seen.days[0].exempt == unchecked.count - 1)
        #expect(WrapNotes.format(project: project, days: seen.days, gaps: [], resolutions: [:], backups: [])
            .contains("1 verified on cards · card verification skipped"))

        // Other sessions are unaffected.
        #expect(TimelineBuilder.build(project, seen: [], exemptSessions: ["/Other"]).days == before.days)
    }

    @Test func cardVerificationChoicePersistsPerSession() throws {
        let dir = try TempDir.make()
        try IndexStore(directory: dir).setCardChecksSkipped(true, sessionIDs: ["/A", "/B"])
        let reopened = try IndexStore(directory: dir)
        #expect(reopened.cardCheckExemptSessions() == ["/A", "/B"])
        reopened.setCardChecksSkipped(false, sessionIDs: ["/A"])
        #expect(reopened.cardCheckExemptSessions() == ["/B"])
        #expect(try IndexStore(directory: dir).cardCheckExemptSessions() == ["/B"])
    }

    @Test func waivedResolutionsPersistAndRestore() throws {
        let dir = try TempDir.make()
        do {
            let store = try IndexStore(directory: dir)
            store.setResolutions([Resolution(frameKey: "a", action: .waived), Resolution(frameKey: "b", action: .waived),
                                  Resolution(frameKey: "b", action: .verified)])
            #expect(store.waivedFrameKeys() == ["a", "b"])
        }
        let reopened = try IndexStore(directory: dir)
        #expect(reopened.waivedFrameKeys() == ["a", "b"])
        reopened.removeResolutions(action: .waived)
        #expect(reopened.waivedFrameKeys().isEmpty)
        #expect(reopened.resolutions() == ["b": [.verified]])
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

    @Test func nonCR3MediaAcrossWholeCardBlocksFormatUntilReviewed() throws {
        let root = try TempDir.make()
        let dcim = root.appendingPathComponent("CARD/DCIM/100EOSR5")
        let crm = root.appendingPathComponent("CARD/CRM")
        let misc = root.appendingPathComponent("CARD/MISC")
        for d in [dcim, crm, misc] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }

        try Data("video".utf8).write(to: crm.appendingPathComponent("A001C001.CRM"))
        try Data("clip".utf8).write(to: dcim.appendingPathComponent("MVI_0001.MP4"))
        try Data("jpg".utf8).write(to: dcim.appendingPathComponent("IMG_0001.JPG"))
        // Sidecars / MISC should be ignored.
        try Data("sidecar".utf8).write(to: dcim.appendingPathComponent("IMG_0001.CTG"))
        try Data("ignored".utf8).write(to: misc.appendingPathComponent("INFO.JPG"))

        let card = CardRef(id: "CARD-MEDIA", volumeURL: root.appendingPathComponent("CARD"), name: "CFEXPRESS", capacity: nil, isRemovable: true)
        let media = CardScanner.scanMedia(card)
        #expect(media.count == 3)
        #expect(Set(media.map(\.ext)) == ["CRM", "MP4", "JPG"])

        let report = Reconciler.reconcile(card: card, files: [], project: ProjectSnapshot(sessions: [], files: []), otherMedia: media)
        #expect(!Reconciler.gate(report, resolutions: [:], requireHashVerification: false, flagNonCR3Media: true).isSafe)
        #expect(Reconciler.gate(report, resolutions: [:], requireHashVerification: false, flagNonCR3Media: false).isSafe)

        let acked = Dictionary(uniqueKeysWithValues: media.map { ($0.resolutionKey(cardID: card.id), Set<ResolutionAction>([.acknowledged])) })
        #expect(Reconciler.gate(report, resolutions: acked, requireHashVerification: false, flagNonCR3Media: true).isSafe)
    }

    @Test func gapDetectorFindsDropsAndHandlesFolderRollover() throws {
        let root = try TempDir.make()
        let session = root.appendingPathComponent("Day1")
        let capture = session.appendingPathComponent("Capture/Look01")
        let trash = session.appendingPathComponent("Trash")
        for d in [capture, trash] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
        FileManager.default.createFile(atPath: session.appendingPathComponent("Day1.cosessiondb").path, contents: Data())

        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy:MM:dd HH:mm:ss"
        let base = Calendar.current.startOfDay(for: Date()).addingTimeInterval(10 * 3600)

        func putFrame(_ idx: Int, fileNumber: UInt32, in dir: URL, name: String) throws {
            let t = base.addingTimeInterval(Double(idx * 10))
            let data = SyntheticCR3.make(.init(dateTimeOriginal: fmt.string(from: t), subSec: "00", fileNumber: fileNumber, payloadSize: 1_200_000, seed: UInt64(idx + 1)))
            let url = dir.appendingPathComponent(name)
            try data.write(to: url)
            try FileManager.default.setAttributes([.creationDate: t, .modificationDate: t], ofItemAtPath: url.path)
        }

        // 1009999 -> 1010001 is Canon's normal folder rollover (0 dropped frames).
        try putFrame(0, fileNumber: 1_009_999, in: capture, name: "F0.CR3")
        try putFrame(1, fileNumber: 1_010_001, in: capture, name: "F1.CR3")
        // 1010002 is in Trash -> NOT a dropped frame.
        try putFrame(2, fileNumber: 1_010_002, in: trash, name: "F2.CR3")
        // 1010003 & 1010004 are missing -> 2 dropped frames before 1010005.
        try putFrame(3, fileNumber: 1_010_005, in: capture, name: "F5.CR3")

        let raw = ProjectScanner.scan(sessions: SessionLocator.sessions(under: [root]), store: nil)
        let afterGrace = ProjectSnapshot(sessions: raw.sessions, files: raw.files, scannedAt: base.addingTimeInterval(600))
        let gaps = GapDetector.detect(afterGrace, gracePeriod: 90)
        #expect(gaps.count == 1)
        #expect(gaps[0].missingCount == 2)
        #expect(gaps[0].afterCounter == 1_010_002)
        #expect(gaps[0].beforeCounter == 1_010_005)

        // Within grace period -> suppressed.
        let duringGrace = ProjectSnapshot(sessions: raw.sessions, files: raw.files, scannedAt: base.addingTimeInterval(40))
        #expect(GapDetector.detect(duringGrace, gracePeriod: 90).isEmpty)
    }

    @Test func backupDiscoveryVerificationAndWrapNotes() throws {
        let root = try TempDir.make()
        let primaryDir = root.appendingPathComponent("Primary/ShootA")
        let primaryCapture = primaryDir.appendingPathComponent("Capture/Look01")
        let driveA = root.appendingPathComponent("DriveA")
        let backupDir = driveA.appendingPathComponent("Backups/ShootA")
        let backupCapture = backupDir.appendingPathComponent("Capture/Look01")
        for d in [primaryCapture, backupCapture] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
        FileManager.default.createFile(atPath: primaryDir.appendingPathComponent("ShootA.cosessiondb").path, contents: Data())
        FileManager.default.createFile(atPath: backupDir.appendingPathComponent("ShootA.cosessiondb").path, contents: Data())

        let f1 = SyntheticCR3.make(.init(subSec: "10", payloadSize: 1_200_000, seed: 11))
        let f2 = SyntheticCR3.make(.init(subSec: "20", payloadSize: 1_200_000, seed: 22))
        try f1.write(to: primaryCapture.appendingPathComponent("A_0001.CR3"))
        try f2.write(to: primaryCapture.appendingPathComponent("A_0002.CR3"))
        try f1.write(to: backupCapture.appendingPathComponent("A_0001.CR3"))

        let primarySession = SessionRef(url: primaryDir)
        let suggestions = BackupDiscovery.discover(for: [primarySession], under: [driveA])
        #expect(suggestions.count == 1)
        #expect(suggestions[0].backupSession.url.standardizedFileURL == backupDir.standardizedFileURL)

        let project = ProjectScanner.scan(sessions: [primarySession], store: nil)
        let dest = BackupDestination(primarySessionID: primarySession.id, backupURL: backupDir, volumeName: "DriveA")

        let partial = BackupVerifier.check(primary: project, destination: dest, store: nil, verifyHash: false)
        #expect(partial.isConnected)
        #expect(partial.primaryCR3Count == 2)
        #expect(partial.matchedCount == 1)
        #expect(partial.missingCount == 1)
        #expect(partial.frames.values.filter { $0 == .notCopied }.count == 1)
        #expect(!partial.frames.values.contains(.problem)) // not copied yet isn't damage
        #expect(!partial.isComplete)

        // Copy second file -> complete & xxHash64 verified.
        try f2.write(to: backupCapture.appendingPathComponent("A_0002.CR3"))
        let full = BackupVerifier.check(primary: project, destination: dest, store: nil, verifyHash: true)
        #expect(full.isComplete)
        #expect(full.isHashVerified)
        #expect(full.hashCheckedCount == 2)
        #expect(full.hashMismatchCount == 0)

        let (days, _) = TimelineBuilder.build(project, seen: [])
        let notes = WrapNotes.format(project: project, days: days, gaps: [], resolutions: [:], backups: [full])
        #expect(notes.contains("Parity Wrap Report — ShootA"))
        #expect(notes.contains("DriveA: 2/2 intact (xxHash64 verified)"))
    }

    @Test func backupChecksumsPersistPerFrameAndShowOnTimeline() throws {
        let root = try TempDir.make()
        let primaryDir = root.appendingPathComponent("Primary/ShootB")
        let primaryCapture = primaryDir.appendingPathComponent("Capture")
        let backupDir = root.appendingPathComponent("Drive/ShootB")
        let backupCapture = backupDir.appendingPathComponent("Capture")
        for d in [primaryCapture, backupCapture] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
        FileManager.default.createFile(atPath: primaryDir.appendingPathComponent("ShootB.cosessiondb").path, contents: Data())
        FileManager.default.createFile(atPath: backupDir.appendingPathComponent("ShootB.cosessiondb").path, contents: Data())

        let a = SyntheticCR3.make(.init(subSec: "10", payloadSize: 1_200_000, seed: 1))
        let b = SyntheticCR3.make(.init(subSec: "20", payloadSize: 1_200_000, seed: 2))
        // Same capture identity and size as `b`, different bytes: only a checksum can tell.
        let bCorrupt = SyntheticCR3.make(.init(subSec: "20", payloadSize: 1_200_000, seed: 99))
        try a.write(to: primaryCapture.appendingPathComponent("B_0001.CR3"))
        try b.write(to: primaryCapture.appendingPathComponent("B_0002.CR3"))
        try a.write(to: backupCapture.appendingPathComponent("B_0001.CR3"))
        try bCorrupt.write(to: backupCapture.appendingPathComponent("B_0002.CR3"))

        let storeDir = try TempDir.make()
        let store = try IndexStore(directory: storeDir)
        let session = SessionRef(url: primaryDir)
        var project = ProjectScanner.scan(sessions: [session], store: store)
        let dest = BackupDestination(primarySessionID: session.id, backupURL: backupDir, volumeName: "Drive")

        let before = BackupVerifier.check(primary: project, destination: dest, store: store)
        #expect(before.isComplete && before.hashCheckedCount == 0)

        // A cut-off copy is damaged, not "not copied yet": whether or not its header survived, and if renamed.
        let cutOff = backupCapture.appendingPathComponent("B_0002.CR3")
        let renamed = backupCapture.appendingPathComponent("Renamed.CR3")
        for (length, url) in [(64, cutOff), (600_000, cutOff), (600_000, renamed)] {
            try? FileManager.default.removeItem(at: cutOff)
            try bCorrupt.prefix(length).write(to: url)
            let arriving = BackupVerifier.check(primary: project, destination: dest, store: store)
            #expect(arriving.damagedCount == 0 && arriving.missingCount == 1) // may still be being written
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-60)], ofItemAtPath: url.path)
            let broken = BackupVerifier.check(primary: project, destination: dest, store: store)
            #expect(broken.damagedCount == 1 && broken.missingCount == 0)
            #expect(broken.frames.values.sorted() == [.copied, .problem])
        }
        try FileManager.default.removeItem(at: renamed)
        try bCorrupt.write(to: cutOff)
        #expect(Set(before.frames.values) == [.copied])

        let hashed = BackupVerifier.check(primary: project, destination: dest, store: store, verifyHash: true)
        #expect(hashed.hashCheckedCount == 2)
        #expect(hashed.hashMismatchCount == 1)
        #expect(hashed.lastHashVerifiedAt != nil)

        // A routine refresh, and a fresh launch, keep both the match and the mismatch without rehashing.
        let reopened = try IndexStore(directory: storeDir)
        let later = BackupVerifier.check(primary: project, destination: dest, store: reopened)
        #expect(later.hashCheckedCount == 2 && later.hashMismatchCount == 1)
        #expect(later.frames.values.sorted() == [.checksumVerified, .problem])

        // Recopying the bad frame invalidates its stored result; a new frame starts unchecksummed.
        try b.write(to: backupCapture.appendingPathComponent("B_0002.CR3"))
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(5)],
                                              ofItemAtPath: backupCapture.appendingPathComponent("B_0002.CR3").path)
        let c = SyntheticCR3.make(.init(subSec: "30", payloadSize: 1_200_000, seed: 3))
        try c.write(to: primaryCapture.appendingPathComponent("B_0003.CR3"))
        try c.write(to: backupCapture.appendingPathComponent("B_0003.CR3"))
        project = ProjectScanner.scan(sessions: [session], store: reopened)
        let grown = BackupVerifier.check(primary: project, destination: dest, store: reopened)
        #expect(grown.hashCheckedCount == 1 && grown.hashMismatchCount == 0)
        #expect(grown.hashPendingCount == 2)

        let topUp = BackupVerifier.check(primary: project, destination: dest, store: reopened, verifyHash: true)
        #expect(topUp.isHashVerified)

        let (days, _) = TimelineBuilder.build(project, seen: [], backup: BackupVerifier.combinedFrames([topUp]))
        let lane = try #require(days.first?.lanes.first)
        #expect(lane.backupCounts == [.checksumVerified: 3])
        #expect(lane.backupSegments.map(\.state) == [.checksumVerified])

        // Several backups: a frame shows its weakest copy; disconnected ones don't count.
        var offline = grown
        offline.isConnected = false
        offline.frames = offline.frames.mapValues { _ in .problem }
        #expect(BackupVerifier.combinedFrames([topUp, offline]).values.allSatisfy { $0 == .checksumVerified })
        #expect(Set(BackupVerifier.combinedFrames([topUp, grown]).values) == [.checksumVerified, .copied])

        // An interrupted run keeps what it compared; the next run picks up the rest.
        let d = SyntheticCR3.make(.init(subSec: "40", payloadSize: 1_200_000, seed: 4))
        let e = SyntheticCR3.make(.init(subSec: "50", payloadSize: 1_200_000, seed: 5))
        for (data, name) in [(d, "B_0004.CR3"), (e, "B_0005.CR3")] {
            try data.write(to: primaryCapture.appendingPathComponent(name))
            try data.write(to: backupCapture.appendingPathComponent(name))
        }
        project = ProjectScanner.scan(sessions: [session], store: reopened)
        final class Counter: @unchecked Sendable { var n = 0 }
        let calls = Counter()
        // Polled before each file and between hash chunks (one chunk per 1.2 MB copy): 3 calls per file.
        let stopped = BackupVerifier.check(primary: project, destination: dest, store: reopened, verifyHash: true,
                                           shouldStop: { calls.n += 1; return calls.n > 3 })
        #expect(stopped.hashInterrupted)
        #expect(stopped.hashPendingCount == 1)
        let resumed = BackupVerifier.check(primary: project, destination: dest, store: reopened)
        #expect(resumed.hashPendingCount == 1)
        #expect(BackupVerifier.check(primary: project, destination: dest, store: reopened, verifyHash: true).isHashVerified)

        // An unreadable backup copy is reported, not counted as checked or stored, so it stays pending
        // (the app's retry gate relies on that count).
        let f = SyntheticCR3.make(.init(subSec: "60", payloadSize: 1_200_000, seed: 6))
        try f.write(to: primaryCapture.appendingPathComponent("B_0006.CR3"))
        let locked = backupCapture.appendingPathComponent("B_0006.CR3")
        try f.write(to: locked)
        project = ProjectScanner.scan(sessions: [session], store: reopened)
        let scanned = BackupVerifier.check(primary: project, destination: dest, store: reopened)
        #expect(scanned.hashPendingCount == 1)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: locked.path) }
        let unreadable = BackupVerifier.check(primary: project, destination: dest, store: reopened, verifyHash: true)
        #expect(unreadable.hashReadErrorCount == 1)
        #expect(unreadable.hashMismatchCount == 0)
        #expect(unreadable.hashPendingCount == 1)
        #expect(!unreadable.isComplete)
        #expect(BackupVerifier.check(primary: project, destination: dest, store: reopened).hashPendingCount == 1)

        reopened.removeBackupHashes(destinationID: dest.id)
        #expect(reopened.backupHashes(destinationID: dest.id).isEmpty)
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
