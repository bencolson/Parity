import Foundation
import SQLite3
import Testing
@testable import ParityCore

// MARK: - Malformed files must never crash the inspector

@Suite struct MalformedFileTests {
    static func be32(_ v: UInt32) -> Data { SyntheticCR3.be32(v) }
    static func be64(_ v: UInt64) -> Data { withUnsafeBytes(of: v.bigEndian) { Data($0) } }

    @Test func hugeExtendedBoxSizeIsTruncatedNotACrash() throws {
        let ftyp = SyntheticCR3.box("ftyp", Data("crx ".utf8) + Self.be32(1) + Data("crx isom".utf8))
        let bogus = Self.be32(1) + Data("mdat".utf8) + Self.be64(.max - 15) + Data(count: 64)
        let ins = try CR3Inspector.inspect(DataSource(ftyp + bogus))
        #expect(ins.header == .cr3)
        #expect(ins.health == .truncated)
    }

    @Test func hugeChildBoxSizeInsideMoovIsIgnored() throws {
        // moov { uuid(Canon) { CMTx with 64-bit size near UInt64.max } }
        let child = Self.be32(1) + Data("CMT2".utf8) + Self.be64(.max) + Data(count: 32)
        let moov = SyntheticCR3.box("moov", SyntheticCR3.box("uuid", CR3Inspector.canonUUID + child))
        let ftyp = SyntheticCR3.box("ftyp", Data("crx ".utf8) + Self.be32(1) + Data("crx isom".utf8))
        let file = ftyp + moov + SyntheticCR3.box("mdat", Data(repeating: 7, count: 4096))
        let ins = try CR3Inspector.inspect(DataSource(file))
        #expect(ins.metadata == nil)
    }

    /// Seeded mutations of box headers, TIFF entries and file length. Any outcome is fine except a crash.
    @Test func fuzzedHeadersNeverCrash() throws {
        let base = SyntheticCR3.make(.init(payloadSize: 1_100_000))
        var rng: UInt64 = 0x5EED
        func next() -> UInt64 { rng = rng &* 6364136223846793005 &+ 1442695040888963407; return rng >> 11 }
        let headerRegion = min(base.count, 64 * 1024)
        // Offsets of every box header (size field) in the file, top level and nested.
        let types: Set<String> = ["ftyp", "moov", "uuid", "CMT1", "CMT2", "CMT3", "THMB", "PRVW", "mdat"]
        let boxStarts = (0..<(headerRegion - 8)).filter { types.contains(base.fourCC($0 + 4)) }
        #expect(boxStarts.count >= 8)
        for _ in 0..<600 {
            var d = base
            for _ in 0..<(1 + Int(next() % 4)) {
                let off = Int(next() % UInt64(headerRegion - 8))
                let box = boxStarts[Int(next() % UInt64(boxStarts.count))]
                switch next() % 6 {
                case 0: d[off] = UInt8(truncatingIfNeeded: next())
                case 1: d.replaceSubrange(off..<off + 8, with: Self.be64(next()))
                case 2: d.replaceSubrange(box..<box + 4, with: Self.be32(UInt32(truncatingIfNeeded: next())))
                case 3: d.replaceSubrange(box..<box + 4, with: Self.be32(.max - UInt32(next() % 16)))
                case 4: d.replaceSubrange(box..<box + 4, with: Self.be32(0))  // "extends to end"
                default:  // extended 64-bit size, usually absurd
                    d.replaceSubrange(box..<box + 4, with: Self.be32(1))
                    d.replaceSubrange(box + 8..<box + 16, with: Self.be64(next() % 2 == 0 ? .max - next() % 64 : next()))
                }
            }
            if next() % 5 == 0 { d = d.prefix(Int(next() % UInt64(d.count))) }
            _ = try? CR3Inspector.inspect(DataSource(d))
        }
    }

    @Test func emptyAndTinyFiles() throws {
        #expect(try CR3Inspector.inspect(DataSource(Data())).health == .corrupt)
        #expect(try CR3Inspector.inspect(DataSource(Data([0, 0, 0]))).health == .notCR3)
        #expect(try CR3Inspector.inspect(DataSource(Data(count: 4096))).health == .corrupt)
    }
}

// MARK: - Scenario builder

/// A session plus a card, with frames placed at chosen real times for chosen bodies.
struct Scenario {
    let root: URL
    let session: URL
    let dcim: URL
    let card: CardRef
    let realBase: Date
    private var n = 0

    init() throws {
        root = try TempDir.make()
        session = root.appendingPathComponent("Shoot")
        dcim = root.appendingPathComponent("CARD/DCIM/100EOSR5")
        for d in ["Capture", "Selects", "Trash", "Output", "CaptureOne/Cache", "Notes"] {
            try FileManager.default.createDirectory(at: session.appendingPathComponent(d), withIntermediateDirectories: true)
        }
        try FileManager.default.createDirectory(at: dcim, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: session.appendingPathComponent("Shoot.cosessiondb").path, contents: Data())
        card = CardRef(id: "CARD-1", volumeURL: root.appendingPathComponent("CARD"), name: "EOS_DIGITAL", capacity: nil, isRemovable: true)
        realBase = Calendar.current.startOfDay(for: Date()).addingTimeInterval(12 * 3600)
    }

    /// Frame data for `serial`, `hours` after the base time, with the camera clock off by `skewHours`.
    mutating func frame(serial: String = "000000001234", hours: Double, skewHours: Double = 0) -> (data: Data, real: Date) {
        n += 1
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy:MM:dd HH:mm:ss"
        let real = realBase.addingTimeInterval(hours * 3600 + Double(n))
        let cam = real.addingTimeInterval(skewHours * 3600)
        let data = SyntheticCR3.make(.init(dateTimeOriginal: fmt.string(from: cam), subSec: String(format: "%02d", n % 100),
                                           serial: serial, fileNumber: 1_000_000 + UInt32(n), payloadSize: 1_200_000, seed: UInt64(n)))
        return (data, real)
    }

    @discardableResult
    func putInSession(_ f: (data: Data, real: Date), folder: String = "Capture", name: String) throws -> URL {
        let url = session.appendingPathComponent(folder).appendingPathComponent(name)
        try f.data.write(to: url)
        let landed = f.real.addingTimeInterval(3)
        try FileManager.default.setAttributes([.creationDate: landed, .modificationDate: landed], ofItemAtPath: url.path)
        return url
    }

    @discardableResult
    func putOnCard(_ data: Data, name: String) throws -> URL {
        let url = dcim.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }

    func scan(store: IndexStore? = nil) -> ProjectSnapshot {
        ProjectScanner.scan(sessions: SessionLocator.sessions(under: [root]), store: store)
    }

    func reconcile(_ project: ProjectSnapshot) -> CardReport {
        Reconciler.reconcile(card: card, files: CardScanner.scan(card), project: project)
    }
}

// MARK: - Reconciliation rules

@Suite struct ReconcilerRuleTests {
    @Test func unknownBodyCountsWhenItsTimesBroadlyLineUp() throws {
        var s = try Scenario()
        try s.putInSession(s.frame(hours: 0), name: "A_0001.CR3")
        try s.putInSession(s.frame(hours: 1), name: "A_0002.CR3")
        // Body B never transferred anything. Its clock is wrong by most of a day: still this shoot.
        let nearby = s.frame(serial: "000000009999", hours: 0.5, skewHours: 20)
        // Body B frames from a shoot a week earlier: another shoot.
        let lastWeek = s.frame(serial: "000000009999", hours: -24 * 7)
        // Body A (known, calibrated) frame from the next day: another shoot.
        let knownElsewhere = s.frame(hours: 24 * 3)
        try s.putOnCard(nearby.data, name: "IMG_0001.CR3")
        try s.putOnCard(lastWeek.data, name: "IMG_0002.CR3")
        try s.putOnCard(knownElsewhere.data, name: "IMG_0003.CR3")

        let project = s.scan()
        #expect(project.bodies == ["000000001234"])
        let report = s.reconcile(project)
        let byName = Dictionary(uniqueKeysWithValues: report.items.map { ($0.file.cameraName, $0.verdict) })
        #expect(byName["IMG_0001.CR3"] == .missing)
        #expect(byName["IMG_0002.CR3"] == .ignored)
        #expect(byName["IMG_0003.CR3"] == .ignored)
        #expect(!Reconciler.gate(report, resolutions: [:], requireHashVerification: false).isSafe)
    }

    @Test func damagedCardCopyWithIntactSessionCopyIsSafe() throws {
        var s = try Scenario()
        let f = s.frame(hours: 0)
        try s.putInSession(f, name: "A_0001.CR3")
        var damaged = f.data
        damaged.replaceSubrange(131_072..<damaged.count - 8, with: Data(count: damaged.count - 8 - 131_072))
        try s.putOnCard(damaged, name: "IMG_0001.CR3")

        let report = s.reconcile(s.scan())
        let item = try #require(report.items.first)
        #expect(item.verdict == .intact)
        #expect(item.note?.contains("session copy is intact") == true)
        #expect(!item.isHashVerifiable)
        // Even with hash verification required, a frame that can't be hashed doesn't block formatting.
        #expect(Reconciler.gate(report, resolutions: [:], requireHashVerification: true).isSafe)
    }

    @Test func damagedCardCopyWithoutSessionCopyNeedsReview() throws {
        var s = try Scenario()
        try s.putInSession(s.frame(hours: 0), name: "A_0001.CR3")
        var damaged = s.frame(hours: 0.2).data
        damaged.replaceSubrange(131_072..<damaged.count - 8, with: Data(count: damaged.count - 8 - 131_072))
        try s.putOnCard(damaged, name: "IMG_0002.CR3")

        let report = s.reconcile(s.scan())
        #expect(report.items.first?.verdict == .unreadable)
        #expect(!Reconciler.gate(report, resolutions: [:], requireHashVerification: false).isSafe)
    }

    @Test func scannerClassifiesFoldersAndSkipsCaptureOneData() throws {
        var s = try Scenario()
        try s.putInSession(s.frame(hours: 0), folder: "Capture", name: "1.CR3")
        try s.putInSession(s.frame(hours: 0.1), folder: "Selects", name: "2.CR3")
        try s.putInSession(s.frame(hours: 0.2), folder: "Trash", name: "3.CR3")
        try s.putInSession(s.frame(hours: 0.3), folder: "Notes", name: "4.CR3")
        try s.putInSession(s.frame(hours: 0.4), folder: "Output", name: "5.CR3")
        try s.putInSession(s.frame(hours: 0.5), folder: "CaptureOne/Cache", name: "6.CR3")
        let sub = s.session.appendingPathComponent("Capture/Look02")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try s.putInSession(s.frame(hours: 0.6), folder: "Capture/Look02", name: "7.CR3")

        let project = s.scan()
        let buckets = Dictionary(uniqueKeysWithValues: project.files.map { ($0.url.lastPathComponent, $0.bucket) })
        #expect(buckets == ["1.CR3": .capture, "2.CR3": .selects, "3.CR3": .trash, "4.CR3": .other, "7.CR3": .capture])
        #expect(project.files.first { $0.url.lastPathComponent == "7.CR3" }?.relativeFolder == "Capture/Look02")
        #expect(project.stubs.isEmpty)
    }
}

// MARK: - Operator refuses unsafe work

@Suite struct OperatorSafetyTests {
    func setup() throws -> (Scenario, Operator, URL, URL, BackupDestination) {
        var s = try Scenario()
        let f = s.frame(hours: 0)
        let sessionCopy = try s.putInSession(f, name: "A_0001.CR3")
        let cardCopy = try s.putOnCard(f.data, name: "IMG_0001.CR3")
        let support = s.root.appendingPathComponent("support")
        let store = try IndexStore(directory: support)
        let sessionRef = SessionRef(url: s.session)
        let backupRoot = s.root.appendingPathComponent("BackupSetup/\(sessionRef.name)", isDirectory: true)
        try FileManager.default.createDirectory(at: backupRoot, withIntermediateDirectories: true)
        let dest = BackupDestination(primarySessionID: sessionRef.id, backupURL: backupRoot, volumeName: "BackupSetup", syncMode: .sync)
        let plan = BackupPlanner.plan(primarySession: sessionRef, destination: dest, store: store, policy: BackupSyncPolicy(settleWindow: 0))
        #expect(BackupSyncer.execute(plan: plan, store: store, audit: nil).succeeded)
        return (s, Operator(store: store, audit: AuditLog(directory: support), isSameDrive: { _, _ in false }), sessionCopy, cardCopy, dest)
    }

    @Test func keepsCardFileWhenSessionCopyDiffers() throws {
        let (s, op, sessionCopy, cardCopy, dest) = try setup()
        let item = try #require(s.reconcile(s.scan()).items.first)
        #expect(item.verdict == .intact)
        // Same size and metadata, different payload bytes (e.g. bit rot on the session drive).
        var bytes = try Data(contentsOf: sessionCopy)
        bytes[bytes.count - 5000] ^= 0xFF
        try bytes.write(to: sessionCopy)

        #expect(throws: ParityError.self) { try op.deleteFromCard(item, cardID: s.card.id, backupDestinations: [dest]) }
        #expect(FileManager.default.fileExists(atPath: cardCopy.path))
    }

    @Test func keepsCardFileWhenSessionCopyBecameAStub() throws {
        let (s, op, sessionCopy, cardCopy, dest) = try setup()
        let item = try #require(s.reconcile(s.scan()).items.first)
        try SyntheticCR3.stub(of: Data(contentsOf: sessionCopy)).write(to: sessionCopy)

        #expect(throws: ParityError.self) { try op.deleteFromCard(item, cardID: s.card.id, backupDestinations: [dest]) }
        #expect(FileManager.default.fileExists(atPath: cardCopy.path))
    }

    @Test("Card clearing requires a connected, verified backup (#136)")
    func cardClearingRequiresVerifiedBackup() throws {
        let fm = FileManager.default
        var s = try Scenario()
        let f1 = s.frame(hours: 0)
        let f2 = s.frame(hours: 0.01)
        let fTrash = s.frame(hours: 0.02)
        _ = try s.putInSession(f1, name: "A_0001.CR3")
        _ = try s.putInSession(f2, name: "A_0002.CR3")
        _ = try s.putInSession(fTrash, folder: "Trash", name: "A_0003.CR3")
        let card1 = try s.putOnCard(f1.data, name: "IMG_0001.CR3")
        let card2 = try s.putOnCard(f2.data, name: "IMG_0002.CR3")
        let cardTrash = try s.putOnCard(fTrash.data, name: "IMG_0003.CR3")

        let support = s.root.appendingPathComponent("support")
        let store = try IndexStore(directory: support)
        let op = Operator(store: store, audit: AuditLog(directory: support), isSameDrive: { _, _ in false })
        let report = s.reconcile(s.scan())
        let item1 = try #require(report.items.first { $0.file.url.lastPathComponent == "IMG_0001.CR3" })
        let item2 = try #require(report.items.first { $0.file.url.lastPathComponent == "IMG_0002.CR3" })
        let itemTrash = try #require(report.items.first { $0.file.url.lastPathComponent == "IMG_0003.CR3" })
        #expect(itemTrash.verdict == .trashed)

        // 1. No backup configured: every frame (including Trash) stays on the card.
        #expect(throws: ParityError.self) { try op.deleteFromCard(item1, cardID: s.card.id, backupDestinations: []) }
        #expect(throws: ParityError.self) { try op.deleteFromCard(itemTrash, cardID: s.card.id, backupDestinations: []) }
        #expect(fm.fileExists(atPath: card1.path))
        #expect(fm.fileExists(atPath: cardTrash.path))

        let sessionRef = SessionRef(url: s.session)

        // 2. Unverified backup copy (file exists on drive, no verified hash record): stays on the card.
        let backupRoot = s.root.appendingPathComponent("BackupA/\(sessionRef.name)", isDirectory: true)
        try fm.createDirectory(at: backupRoot.appendingPathComponent("Capture"), withIntermediateDirectories: true)
        let unverifiedCopy = backupRoot.appendingPathComponent("Capture/A_0001.CR3")
        try f1.data.write(to: unverifiedCopy)
        let dest = BackupDestination(primarySessionID: sessionRef.id, backupURL: backupRoot, volumeName: "BackupA", syncMode: .sync)
        #expect(throws: ParityError.self) { try op.deleteFromCard(item1, cardID: s.card.id, backupDestinations: [dest]) }
        #expect(fm.fileExists(atPath: card1.path))

        // 3. Sync ONLY f1 and fTrash (remove f2 temporarily or sync all then corrupt f2 on backup).
        let plan = BackupPlanner.plan(primarySession: sessionRef, destination: dest, store: store, policy: BackupSyncPolicy(settleWindow: 0))
        #expect(BackupSyncer.execute(plan: plan, store: store, audit: nil).succeeded)

        // 4. Disconnected backup (non-existent folder / wrong volume UUID): keeps frame on card.
        let disconnectedDest = BackupDestination(
            primarySessionID: sessionRef.id,
            backupURL: s.root.appendingPathComponent("MissingDrive/\(sessionRef.name)", isDirectory: true),
            volumeName: "Missing",
            syncMode: .sync
        )
        #expect(throws: ParityError.self) { try op.deleteFromCard(item1, cardID: s.card.id, backupDestinations: [disconnectedDest]) }
        #expect(fm.fileExists(atPath: card1.path))

        // 5. Mismatched backup on f2 (corrupted bytes on backup drive): keeps f2 on card.
        let backup2 = backupRoot.appendingPathComponent("Capture/A_0002.CR3")
        var tampered = try Data(contentsOf: backup2)
        tampered[tampered.count - 4096] ^= 0xFF
        try tampered.write(to: backup2)
        #expect(throws: ParityError.self) { try op.deleteFromCard(item2, cardID: s.card.id, backupDestinations: [dest]) }
        #expect(fm.fileExists(atPath: card2.path))

        // 6. Mixed selection: f1 (intact + verified backup) and fTrash (trashed + verified backup) clear;
        //    f2 (mismatched backup) stays on the card.
        var cleared: [String] = []
        for item in [item1, item2, itemTrash] {
            if (try? op.deleteFromCard(item, cardID: s.card.id, backupDestinations: [dest])) != nil {
                cleared.append(item.file.cameraName)
            }
        }
        #expect(Set(cleared) == Set(["IMG_0001.CR3", "IMG_0003.CR3"]))
        #expect(!fm.fileExists(atPath: card1.path))
        #expect(fm.fileExists(atPath: card2.path))
        #expect(!fm.fileExists(atPath: cardTrash.path))
    }

    @Test("Same-drive verified backup refuses by default and succeeds with explicit override (#136)")
    func sameDriveBackupRefusedByDefaultAndAllowedWithOverride() throws {
        let fm = FileManager.default
        var s = try Scenario()
        let f1 = s.frame(hours: 0)
        _ = try s.putInSession(f1, name: "A_0001.CR3")
        let card1 = try s.putOnCard(f1.data, name: "IMG_0001.CR3")

        let support = s.root.appendingPathComponent("support")
        let store = try IndexStore(directory: support)
        let audit = AuditLog(directory: support)
        // Scan before creating the backup copy under the same root so SessionLocator matches the master session.
        let item1 = try #require(s.reconcile(s.scan()).items.first)
        // Use the default Operator with the real BackupDiscovery.isOnSameDrive check:
        // both session and backup live on the same temp volume.
        let op = Operator(store: store, audit: audit)
        let sessionRef = SessionRef(url: s.session)
        let backupRoot = s.root.appendingPathComponent("SameDiskBackup/\(sessionRef.name)", isDirectory: true)
        try fm.createDirectory(at: backupRoot, withIntermediateDirectories: true)
        let dest = BackupDestination(primarySessionID: sessionRef.id, backupURL: backupRoot, volumeName: "Macintosh HD", syncMode: .sync)
        let plan = BackupPlanner.plan(primarySession: sessionRef, destination: dest, store: store, policy: BackupSyncPolicy(settleWindow: 0))
        #expect(BackupSyncer.execute(plan: plan, store: store, audit: nil).succeeded)

        // 1. Default: refuses with `.sameDriveBackupOnly` and keeps the frame on the card.
        var caughtSameDrive = false
        do {
            _ = try op.deleteFromCard(item1, cardID: s.card.id, backupDestinations: [dest])
        } catch ParityError.sameDriveBackupOnly {
            caughtSameDrive = true
        }
        #expect(caughtSameDrive, "Verified backup on the same physical drive must throw sameDriveBackupOnly by default")
        #expect(fm.fileExists(atPath: card1.path))

        // 2. Explicit user override: succeeds after full off-disk checksum verification and logs override.
        _ = try op.deleteFromCard(item1, cardID: s.card.id, backupDestinations: [dest], allowSameDriveBackup: true)
        #expect(!fm.fileExists(atPath: card1.path))
        let auditText = try String(contentsOf: audit.url, encoding: .utf8)
        #expect(auditText.contains("same-drive-override"))
    }

    @Test func unmatchedDeleteRefusesFramesThatHaveASessionCopy() throws {
        let (s, op, _, cardCopy, _) = try setup()
        let item = try #require(s.reconcile(s.scan()).items.first)
        #expect(throws: ParityError.self) { try op.deleteUnmatchedFromCard(item, cardID: s.card.id) }
        #expect(FileManager.default.fileExists(atPath: cardCopy.path))
    }

    @Test func recoverIsIdempotentAndNeverOverwrites() throws {
        var s = try Scenario()
        try s.putInSession(s.frame(hours: 0), name: "A_0001.CR3")
        let missing = s.frame(hours: 0.1)
        try s.putOnCard(missing.data, name: "IMG_0002.CR3")
        let support = s.root.appendingPathComponent("support")
        let op = Operator(store: try IndexStore(directory: support), audit: AuditLog(directory: support))

        let item = try #require(s.reconcile(s.scan()).items(.missing).first)
        // An unrelated file already uses the camera filename in Recovered.
        let recovered = s.session.appendingPathComponent("Capture/Recovered")
        try FileManager.default.createDirectory(at: recovered, withIntermediateDirectories: true)
        let squatter = recovered.appendingPathComponent("IMG_0002.CR3")
        try Data("not a raw".utf8).write(to: squatter)

        let first = try op.recover(item, cardID: s.card.id)
        #expect(first.destination?.lastPathComponent == "IMG_0002-1.CR3")
        #expect(try Data(contentsOf: squatter) == Data("not a raw".utf8))
        let second = try op.recover(item, cardID: s.card.id)
        #expect(second.destination?.lastPathComponent == "IMG_0002-1.CR3")
        let names = try FileManager.default.contentsOfDirectory(atPath: recovered.path).filter { !$0.hasPrefix(".") }.sorted()
        #expect(names == ["IMG_0002-1.CR3", "IMG_0002.CR3"])
    }
}

// MARK: - IndexStore caching, persistence and pruning

@Suite struct IndexStoreTests {
    let inspection = try! CR3Inspector.inspect(DataSource(SyntheticCR3.make(.init(payloadSize: 1_100_000))))

    @Test func resolutionsAndSeenKeysStayInSyncWithDisk() throws {
        let dir = try TempDir.make()
        do {
            let store = try IndexStore(directory: dir)
            store.setResolution(Resolution(frameKey: "k1", action: .skipped))
            store.setResolution(Resolution(frameKey: "k1", action: .verified))
            store.setResolution(Resolution(frameKey: "k2", action: .acknowledged))
            store.removeResolution(frameKey: "k1", action: .skipped)
            store.removeResolution(frameKey: "k2", action: .acknowledged)
            store.recordCardScan(cardID: "C", name: "EOS_DIGITAL", bodies: ["b"], frameKeys: ["k1", "k3"])
            #expect(store.resolutions() == ["k1": [.verified]])
            #expect(store.seenFrameKeys() == ["k1", "k3"])
        }
        let reopened = try IndexStore(directory: dir)
        #expect(reopened.resolutions() == ["k1": [.verified]])
        #expect(reopened.seenFrameKeys() == ["k1", "k3"])
    }

    @Test func fileCacheEntriesExpireUnlessSeen() throws {
        let dir = try TempDir.make()
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let day: TimeInterval = 86_400
        do {
            let store = try IndexStore(directory: dir, now: { t0 })
            store.storeInspections([("/a.CR3", 10, 1, inspection), ("/b.CR3", 10, 1, inspection)])
        }
        do {
            // Day 10: a scan sees /a again; its stamp is refreshed. /b is not seen.
            let store = try IndexStore(directory: dir, now: { t0 + 10 * day })
            #expect(store.fileCacheCount == 2)
            #expect(store.cachedInspection(path: "/a.CR3", size: 10, mtime: 1) == inspection)
            #expect(store.cachedInspection(path: "/a.CR3", size: 11, mtime: 1) == nil)
            store.flushTouches()
        }
        let later = try IndexStore(directory: dir, now: { t0 + 35 * day })
        #expect(later.fileCacheCount == 1)
        #expect(later.cachedInspection(path: "/a.CR3", size: 10, mtime: 1) != nil)
        #expect(later.cachedInspection(path: "/b.CR3", size: 10, mtime: 1) == nil)
    }

    @Test func migratesDatabasesFromBeforeSeenColumn() throws {
        let dir = try TempDir.make()
        var db: OpaquePointer?
        #expect(sqlite3_open(dir.appendingPathComponent("parity.sqlite").path, &db) == SQLITE_OK)
        sqlite3_exec(db, "CREATE TABLE file_cache(path TEXT PRIMARY KEY, size INTEGER, mtime REAL, inspection BLOB)", nil, nil, nil)
        let blob = try JSONEncoder().encode(inspection)
        var stmt: OpaquePointer?
        sqlite3_prepare_v2(db, "INSERT INTO file_cache VALUES('/old.CR3', 10, 1, ?)", -1, &stmt, nil)
        _ = blob.withUnsafeBytes { sqlite3_bind_blob(stmt, 1, $0.baseAddress, Int32(blob.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
        #expect(sqlite3_step(stmt) == SQLITE_DONE)
        sqlite3_finalize(stmt)
        sqlite3_close(db)

        let store = try IndexStore(directory: dir)
        #expect(store.cachedInspection(path: "/old.CR3", size: 10, mtime: 1) == inspection)
        store.storeInspections([("/new.CR3", 10, 1, inspection)])
        #expect(try IndexStore(directory: dir).fileCacheCount == 2)
    }
}

// MARK: - Backups

@Suite struct BackupDestinationTests {
    @Test func duplicatesByIDAreDropped() {
        let a = BackupDestination(primarySessionID: "/s", backupURL: URL(fileURLWithPath: "/Volumes/X/s"), volumeName: "X")
        let renamed = BackupDestination(primarySessionID: "/s", backupURL: URL(fileURLWithPath: "/Volumes/X/s"), volumeName: "Shuttle")
        let other = BackupDestination(primarySessionID: "/s", backupURL: URL(fileURLWithPath: "/Volumes/Y/s"), volumeName: "Y")
        #expect([a, renamed, other].uniquedByID() == [a, other])
    }
}
