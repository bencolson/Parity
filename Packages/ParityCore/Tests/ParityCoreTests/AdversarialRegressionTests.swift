import Foundation
import Testing
@testable import ParityCore

@Suite("Adversarial Review Regressions")
struct AdversarialRegressionTests {

    // MARK: - #56 Empty session, non-CR3 RAWs, Trash vs proxyStub

    @Test func emptySessionCardWithValidCR3IsNeverSafeToFormat() throws {
        let tmp = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fm = FileManager.default

        let cardRoot = tmp.appendingPathComponent("Card", isDirectory: true)
        let dcim = cardRoot.appendingPathComponent("DCIM/100EOSR5", isDirectory: true)
        try fm.createDirectory(at: dcim, withIntermediateDirectories: true)
        let raw = SyntheticCR3.make(.init(dateTimeOriginal: "2026:05:01 10:00:00", fileNumber: 1000001))
        try raw.write(to: dcim.appendingPathComponent("IMG_0001.CR3"))

        let card = CardRef(id: "card-empty-session", volumeURL: cardRoot, name: "EOS_DIGITAL", capacity: nil, isRemovable: true)
        let files = CardScanner.scan(card)
        let emptyProject = ProjectSnapshot(sessions: [], files: [])
        let report = Reconciler.reconcile(card: card, files: files, project: emptyProject)
        let gate = Reconciler.gate(report, resolutions: [:], requireHashVerification: false)

        #expect(!gate.isSafe)
        #expect(gate.blockers.contains { $0.contains("No frames in the active session") })
    }

    @Test func nonCanonRAWsAndNonDCIMCR3BlockSafeToFormat() throws {
        let tmp = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fm = FileManager.default

        let cardRoot = tmp.appendingPathComponent("SonyCard", isDirectory: true)
        let dcim = cardRoot.appendingPathComponent("DCIM/100MSDCF", isDirectory: true)
        let extra = cardRoot.appendingPathComponent("EXTRA", isDirectory: true)
        try fm.createDirectory(at: dcim, withIntermediateDirectories: true)
        try fm.createDirectory(at: extra, withIntermediateDirectories: true)
        try Data(repeating: 0xAB, count: 4096).write(to: dcim.appendingPathComponent("DSC00001.ARW"))
        try Data(repeating: 0xCD, count: 4096).write(to: dcim.appendingPathComponent("DSC00002.NEF"))
        try Data(repeating: 0xEF, count: 4096).write(to: extra.appendingPathComponent("STRAY.CR3"))

        let card = CardRef(id: "card-sony", volumeURL: cardRoot, name: "SONY", capacity: nil, isRemovable: true)
        let media = CardScanner.scanMedia(card)
        let exts = Set(media.map(\.ext))
        #expect(exts.contains("ARW"))
        #expect(exts.contains("NEF"))
        #expect(exts.contains("CR3"))

        let report = Reconciler.reconcile(card: card, files: [], project: ProjectSnapshot(sessions: [], files: []), otherMedia: media)
        #expect(!Reconciler.gate(report, resolutions: [:], requireHashVerification: false, flagNonCR3Media: true).isSafe)
    }

    @Test func intactCopyInTrashDoesNotHideActiveProxyStub() throws {
        let tmp = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fm = FileManager.default

        let sessionURL = tmp.appendingPathComponent("Shoot", isDirectory: true)
        try fm.createDirectory(at: sessionURL.appendingPathComponent("Capture"), withIntermediateDirectories: true)
        try fm.createDirectory(at: sessionURL.appendingPathComponent("Trash"), withIntermediateDirectories: true)
        try Data().write(to: sessionURL.appendingPathComponent("Shoot.cosessiondb"))

        let raw = SyntheticCR3.make(.init(dateTimeOriginal: "2026:05:01 10:00:00", fileNumber: 1000010, payloadSize: 64 << 10, seed: 10))
        let stub = SyntheticCR3.stub(of: raw)
        try stub.write(to: sessionURL.appendingPathComponent("Capture/A_0010.CR3"))
        try raw.write(to: sessionURL.appendingPathComponent("Trash/A_0010.CR3"))

        let cardRoot = tmp.appendingPathComponent("Card", isDirectory: true)
        let dcim = cardRoot.appendingPathComponent("DCIM/100EOSR5", isDirectory: true)
        try fm.createDirectory(at: dcim, withIntermediateDirectories: true)
        try raw.write(to: dcim.appendingPathComponent("IMG_0010.CR3"))

        let project = ProjectScanner.scan(sessions: [SessionRef(url: sessionURL)], store: nil)
        let card = CardRef(id: "card-trash-stub", volumeURL: cardRoot, name: "EOS", capacity: nil, isRemovable: true)
        let report = Reconciler.reconcile(card: card, files: CardScanner.scan(card), project: project)

        #expect(report.items.first?.verdict == .repair)
        #expect(!Reconciler.gate(report, resolutions: [:], requireHashVerification: false).isSafe)
    }

    // MARK: - #57 Self-healing must not overwrite intact backup when primary corrupts in place

    @Test func primaryBitRotDoesNotOverwriteIntactBackupCopy() throws {
        let tmp = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fm = FileManager.default

        let primary = tmp.appendingPathComponent("Primary/Shoot", isDirectory: true)
        let backup = tmp.appendingPathComponent("Backup/Shoot", isDirectory: true)
        try fm.createDirectory(at: primary.appendingPathComponent("Capture"), withIntermediateDirectories: true)
        try fm.createDirectory(at: backup, withIntermediateDirectories: true)
        let store = try IndexStore(directory: tmp.appendingPathComponent("Store", isDirectory: true))
        let audit = AuditLog(directory: tmp.appendingPathComponent("Audit", isDirectory: true))

        let raw = SyntheticCR3.make(.init(dateTimeOriginal: "2026:05:01 12:00:00", fileNumber: 1000050, payloadSize: 256 << 10, seed: 50))
        let primaryFile = primary.appendingPathComponent("Capture/A_0050.CR3")
        try raw.write(to: primaryFile)
        let old = Date().addingTimeInterval(-120)
        try fm.setAttributes([.modificationDate: old], ofItemAtPath: primaryFile.path)

        let session = SessionRef(url: primary)
        let dest = BackupDestination(primarySessionID: session.id, backupURL: backup, volumeName: "SSD", syncMode: .sync)

        let p1 = BackupPlanner.plan(primarySession: session, destination: dest, store: store, policy: BackupSyncPolicy(settleWindow: 0))
        #expect(BackupSyncer.execute(plan: p1, store: store, audit: audit).succeeded)

        let backupFile = backup.appendingPathComponent("Capture/A_0050.CR3")
        let originalHash = try XXHash64.hashFile(backupFile, noCache: true)

        // Corrupt PRIMARY in place while preserving size and mtime (ctime moves).
        var mutated = try Data(contentsOf: primaryFile)
        mutated[100_000] ^= 0xFF
        try mutated.write(to: primaryFile)
        try fm.setAttributes([.modificationDate: old], ofItemAtPath: primaryFile.path)

        let snap = ProjectScanner.scan(sessions: [session], store: store)
        let checked = BackupVerifier.check(primary: snap, destination: dest, store: store, verifyHash: true, settleWindow: 0)
        #expect(checked.hashMismatchCount == 1)

        // Next sync plan must NOT schedule an overwrite that destroys the intact backup.
        let p2 = BackupPlanner.plan(primarySession: session, destination: dest, store: store, policy: BackupSyncPolicy(settleWindow: 0))
        #expect(p2.copies.filter(\.isRepair).isEmpty)
        #expect(p2.preflightWarnings.contains { $0.contains("last verified checksum") })
        #expect(try XXHash64.hashFile(backupFile, noCache: true) == originalHash)
    }

    @Test func otherShootCardCanBeConfirmedWhileEmptySessionCannot() throws {
        let tmp = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fm = FileManager.default

        let sessionURL = tmp.appendingPathComponent("ShootMay", isDirectory: true)
        try fm.createDirectory(at: sessionURL.appendingPathComponent("Capture"), withIntermediateDirectories: true)
        try Data().write(to: sessionURL.appendingPathComponent("ShootMay.cosessiondb"))
        let mayFrame = SyntheticCR3.make(.init(dateTimeOriginal: "2026:05:10 10:00:00", fileNumber: 1000001, seed: 1))
        try mayFrame.write(to: sessionURL.appendingPathComponent("Capture/A_0001.CR3"))

        let cardRoot = tmp.appendingPathComponent("OldCard", isDirectory: true)
        let dcim = cardRoot.appendingPathComponent("DCIM/100EOSR5", isDirectory: true)
        try fm.createDirectory(at: dcim, withIntermediateDirectories: true)
        let aprilFrame = SyntheticCR3.make(.init(dateTimeOriginal: "2026:04:01 10:00:00", fileNumber: 1000099, seed: 99))
        try aprilFrame.write(to: dcim.appendingPathComponent("IMG_0099.CR3"))

        let card = CardRef(id: "card-other-shoot", volumeURL: cardRoot, name: "EOS", capacity: nil, isRemovable: true)
        let files = CardScanner.scan(card)
        let project = ProjectScanner.scan(sessions: [SessionRef(url: sessionURL)], store: nil)
        let report = Reconciler.reconcile(card: card, files: files, project: project)

        // Blocked before explicit confirmation.
        #expect(!Reconciler.gate(report, resolutions: [:], requireHashVerification: false).isSafe)

        // Confirmed as another shoot -> Safe to Format.
        let key = try #require(report.items(.ignored).first).resolutionKey(cardID: card.id)
        #expect(Reconciler.gate(report, resolutions: [key: [.acknowledged]], requireHashVerification: false).isSafe)

        // Empty session stays hard-blocked even if acknowledged.
        let emptyReport = Reconciler.reconcile(card: card, files: files, project: ProjectSnapshot(sessions: [], files: []))
        #expect(!Reconciler.gate(emptyReport, resolutions: [key: [.acknowledged]], requireHashVerification: false).isSafe)
    }

    @Test func thirdPartyBackupMismatchHeldWithoutKnownHashAndRepairedAfterVerify() throws {
        let tmp = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fm = FileManager.default

        let primary = tmp.appendingPathComponent("Primary/Shoot", isDirectory: true)
        let backup = tmp.appendingPathComponent("Backup/Shoot", isDirectory: true)
        try fm.createDirectory(at: primary.appendingPathComponent("Capture"), withIntermediateDirectories: true)
        try fm.createDirectory(at: backup.appendingPathComponent("Capture"), withIntermediateDirectories: true)
        let store = try IndexStore(directory: tmp.appendingPathComponent("Store", isDirectory: true))
        let audit = AuditLog(directory: tmp.appendingPathComponent("Audit", isDirectory: true))

        let raw = SyntheticCR3.make(.init(dateTimeOriginal: "2026:05:01 12:30:00", fileNumber: 1000055, payloadSize: 256 << 10, seed: 55))
        let pFile = primary.appendingPathComponent("Capture/A_0055.CR3")
        let bFile = backup.appendingPathComponent("Capture/A_0055.CR3")
        let old = Date().addingTimeInterval(-120)

        let session = SessionRef(url: primary)
        let dest = BackupDestination(primarySessionID: session.id, backupURL: backup, volumeName: "SSD", syncMode: .sync)

        // Case A: Third-party copy already differs on first check (no manifest & no prior match) -> must hold, not auto-repair.
        try raw.write(to: pFile)
        var bad = raw
        bad[100_000] ^= 0xFF
        try bad.write(to: bFile)
        try fm.setAttributes([.modificationDate: old], ofItemAtPath: pFile.path)
        try fm.setAttributes([.modificationDate: old], ofItemAtPath: bFile.path)

        let snapA = ProjectScanner.scan(sessions: [session], store: store)
        let checkA = BackupVerifier.check(primary: snapA, destination: dest, store: store, verifyHash: true, settleWindow: 0)
        #expect(checkA.hashMismatchCount == 1)
        let planA = BackupPlanner.plan(primarySession: session, destination: dest, store: store, policy: BackupSyncPolicy(settleWindow: 0))
        #expect(planA.copies.filter(\.isRepair).isEmpty)
        #expect(planA.preflightWarnings.contains { $0.contains("no prior verified checksum") })

        // Case B: Restore identical third-party copy, verify once (saves known-good hash), then alter backup -> auto-repairs.
        Thread.sleep(forTimeInterval: 0.02)
        try raw.write(to: bFile)
        try fm.setAttributes([.modificationDate: old], ofItemAtPath: bFile.path)
        let checkGood = BackupVerifier.check(primary: snapA, destination: dest, store: store, verifyHash: true, settleWindow: 0)
        #expect(checkGood.hashMismatchCount == 0)
        #expect(checkGood.hashCheckedCount == 1)

        Thread.sleep(forTimeInterval: 0.02)
        try bad.write(to: bFile)
        try fm.setAttributes([.modificationDate: old], ofItemAtPath: bFile.path)
        let checkB = BackupVerifier.check(primary: snapA, destination: dest, store: store, verifyHash: true, settleWindow: 0)
        #expect(checkB.hashMismatchCount == 1)

        let planB = BackupPlanner.plan(primarySession: session, destination: dest, store: store, policy: BackupSyncPolicy(settleWindow: 0))
        #expect(planB.copies.filter(\.isRepair).count == 1)
        let resB = BackupSyncer.execute(plan: planB, store: store, audit: audit)
        #expect(resB.succeeded)
        #expect(resB.repairedCount == 1)
        #expect(try Data(contentsOf: bFile) == raw)
    }

    // MARK: - #58 Unreadable primary subfolder warns and preserves backup instead of failing whole plan

    @Test func unreadablePrimarySubfolderWarnsPreservesBackupAndSyncsOtherFolders() throws {
        guard geteuid() != 0 else { return } // root bypasses chmod 000
        let tmp = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fm = FileManager.default

        let primary = tmp.appendingPathComponent("Primary/Shoot", isDirectory: true)
        let backup = tmp.appendingPathComponent("Backup/Shoot", isDirectory: true)
        let lockedPrimary = primary.appendingPathComponent("Locked", isDirectory: true)
        let lockedBackup = backup.appendingPathComponent("Locked", isDirectory: true)
        try fm.createDirectory(at: primary.appendingPathComponent("Capture"), withIntermediateDirectories: true)
        try fm.createDirectory(at: lockedPrimary, withIntermediateDirectories: true)
        try fm.createDirectory(at: lockedBackup, withIntermediateDirectories: true)

        let old = Date().addingTimeInterval(-120)
        let okFile = primary.appendingPathComponent("Capture/ok.jpg")
        try Data("ok".utf8).write(to: okFile)
        try fm.setAttributes([.modificationDate: old], ofItemAtPath: okFile.path)
        try Data("secret".utf8).write(to: lockedPrimary.appendingPathComponent("secret.jpg"))
        try Data("secret".utf8).write(to: lockedBackup.appendingPathComponent("secret.jpg"))

        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: lockedPrimary.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: lockedPrimary.path) }

        let session = SessionRef(url: primary)
        let dest = BackupDestination(primarySessionID: session.id, backupURL: backup, volumeName: "SSD", syncMode: .sync)
        let plan = BackupPlanner.plan(primarySession: session, destination: dest, store: nil, policy: BackupSyncPolicy(settleWindow: 0))

        #expect(plan.preflightIssue == nil)
        #expect(plan.preflightWarnings.contains { $0.contains("Locked") })
        #expect(plan.copies.map(\.relativePath) == ["Capture/ok.jpg"])
        #expect(plan.archives.isEmpty)
    }

    // MARK: - #59 Resumable checkpoint ctime prevents Frankenstein corruption

    @Test func resumableCheckpointRefusesSameSizeSameMtimePrimaryRewrite() throws {
        let tmp = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fm = FileManager.default

        let primary = tmp.appendingPathComponent("Primary/Shoot", isDirectory: true)
        let backup = tmp.appendingPathComponent("Backup/Shoot", isDirectory: true)
        try fm.createDirectory(at: primary.appendingPathComponent("Capture"), withIntermediateDirectories: true)
        try fm.createDirectory(at: backup.appendingPathComponent("Capture"), withIntermediateDirectories: true)
        let store = try IndexStore(directory: tmp.appendingPathComponent("Store", isDirectory: true))
        let audit = AuditLog(directory: tmp.appendingPathComponent("Audit", isDirectory: true))

        // 10 MiB file (>= 4 MiB resumable threshold).
        let size = 10 << 20
        let v1 = Data(repeating: 0x11, count: size)
        let srcURL = primary.appendingPathComponent("Capture/clip.mov")
        try v1.write(to: srcURL)
        let fixedDate = Date().addingTimeInterval(-120)
        try fm.setAttributes([.modificationDate: fixedDate], ofItemAtPath: srcURL.path)

        let session = SessionRef(url: primary)
        let dest = BackupDestination(primarySessionID: session.id, backupURL: backup, volumeName: "SSD", syncMode: .sync)

        // Seed a clean-flush checkpoint from v1 (recording v1's ctime).
        let v1Stamp = try #require(FileStamp.of(srcURL))
        let partURL = BackupPlanner.partialURL(for: backup.appendingPathComponent("Capture/clip.mov"))
        let half = size / 2
        let v1Half = v1.prefix(half)
        try v1Half.write(to: partURL)
        var h = XXHash64()
        h.update(v1Half)
        store.recordBackupPartial(destinationID: dest.id, BackupPartialRecord(
            relativePath: "Capture/clip.mov",
            sourceSize: UInt64(size),
            sourceMtime: v1Stamp.mtime,
            sourceCtime: v1Stamp.ctime,
            bytesWritten: UInt64(half),
            prefixXXH64: h.digest().hex16,
            cleanFlush: true,
            hashState: h.serializeState(),
            tailXXH64: XXHash64.hash(v1Half.suffix(65_536)).hex16
        ))

        // Rewrite primary with v2 (same size, restored mtime, NEW ctime).
        Thread.sleep(forTimeInterval: 0.02)
        let v2 = Data(repeating: 0x22, count: size)
        try v2.write(to: srcURL)
        try fm.setAttributes([.modificationDate: fixedDate], ofItemAtPath: srcURL.path)

        let plan = BackupPlanner.plan(primarySession: session, destination: dest, store: store, policy: BackupSyncPolicy(settleWindow: 0))
        let result = BackupSyncer.execute(plan: plan, store: store, audit: audit)
        #expect(result.succeeded)
        #expect(result.resumedZeroRereadCount == 0)
        // Backup must match v2 completely, NOT v1[0..half] + v2[half..end].
        let backedUp = try Data(contentsOf: backup.appendingPathComponent("Capture/clip.mov"))
        #expect(backedUp == v2)
    }

    // MARK: - #60 Renamed primary proxy stub must NOT mask intact backup-only CR3

    @Test func renamedPrimaryStubStillProtectsIntactBackupOnlyCopy() throws {
        let tmp = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fm = FileManager.default

        let primary = tmp.appendingPathComponent("Primary/Shoot", isDirectory: true)
        let backup = tmp.appendingPathComponent("Backup/Shoot", isDirectory: true)
        try fm.createDirectory(at: primary.appendingPathComponent("Capture"), withIntermediateDirectories: true)
        try fm.createDirectory(at: backup.appendingPathComponent("Capture"), withIntermediateDirectories: true)
        let store = try IndexStore(directory: tmp.appendingPathComponent("Store", isDirectory: true))

        let raw = SyntheticCR3.make(.init(dateTimeOriginal: "2026:05:01 13:00:00", fileNumber: 1000060, payloadSize: 64 << 10, seed: 60))
        let stub = SyntheticCR3.stub(of: raw)
        let old = Date().addingTimeInterval(-120)
        let primaryStub = primary.appendingPathComponent("Capture/Renamed_0060.CR3")
        let backupIntact = backup.appendingPathComponent("Capture/Orig_0060.CR3")
        try stub.write(to: primaryStub)
        try raw.write(to: backupIntact)
        try fm.setAttributes([.modificationDate: old], ofItemAtPath: primaryStub.path)
        try fm.setAttributes([.modificationDate: old], ofItemAtPath: backupIntact.path)

        let session = SessionRef(url: primary)
        let dest = BackupDestination(primarySessionID: session.id, backupURL: backup, volumeName: "SSD", syncMode: .sync)
        let plan = BackupPlanner.plan(primarySession: session, destination: dest, store: store, policy: BackupSyncPolicy(settleWindow: 0))

        #expect(plan.requiresBackupOnlyConfirmation)
        #expect(plan.backupOnlyCaptureArchives.map(\.relativePath) == ["Capture/Orig_0060.CR3"])
    }

    @Test func settlingPrimaryStubStillProtectsIntactBackupOnlyCopy() throws {
        let tmp = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fm = FileManager.default

        let primary = tmp.appendingPathComponent("Primary/Shoot", isDirectory: true)
        let backup = tmp.appendingPathComponent("Backup/Shoot", isDirectory: true)
        try fm.createDirectory(at: primary.appendingPathComponent("Capture"), withIntermediateDirectories: true)
        try fm.createDirectory(at: backup.appendingPathComponent("Capture"), withIntermediateDirectories: true)
        let store = try IndexStore(directory: tmp.appendingPathComponent("Store", isDirectory: true))

        let raw = SyntheticCR3.make(.init(dateTimeOriginal: "2026:05:01 13:05:00", fileNumber: 1000061, payloadSize: 64 << 10, seed: 61))
        let stub = SyntheticCR3.stub(of: raw)
        let primaryStub = primary.appendingPathComponent("Capture/Renamed_0061.CR3")
        let backupIntact = backup.appendingPathComponent("Capture/Orig_0061.CR3")
        try stub.write(to: primaryStub) // mtime = now -> hits settling branch
        try raw.write(to: backupIntact)
        try fm.setAttributes([.modificationDate: Date().addingTimeInterval(-120)], ofItemAtPath: backupIntact.path)

        let session = SessionRef(url: primary)
        let dest = BackupDestination(primarySessionID: session.id, backupURL: backup, volumeName: "SSD", syncMode: .sync)
        let plan = BackupPlanner.plan(primarySession: session, destination: dest, store: store, policy: BackupSyncPolicy(settleWindow: 60))

        #expect(plan.skipped.contains { $0.relativePath == "Capture/Renamed_0061.CR3" && $0.reason == .settling })
        #expect(plan.requiresBackupOnlyConfirmation)
        #expect(plan.backupOnlyCaptureArchives.map(\.relativePath) == ["Capture/Orig_0061.CR3"])
    }

    // MARK: - #65 AlignedSlabPool deallocates cleanly after close()

    @Test func alignedSlabPoolBreaksRetainCycleOnClose() {
        weak var weakPool: AlignedSlabPool?
        do {
            let pool = AlignedSlabPool(slabBytes: 64 << 10, slabCount: 2)
            weakPool = pool
            let s1 = pool.acquire()
            #expect(s1 != nil)
            s1?.release()
            pool.close()
        }
        #expect(weakPool == nil)
    }

    // MARK: - #66 Phase 1 upward chain renumber (001→002→003→004) succeeds without EEXIST

    @Test func upwardChainRenumberSucceedsCleanly() throws {
        let tmp = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fm = FileManager.default

        let primary = tmp.appendingPathComponent("Primary/Shoot", isDirectory: true)
        let backup = tmp.appendingPathComponent("Backup/Shoot", isDirectory: true)
        try fm.createDirectory(at: primary.appendingPathComponent("Capture"), withIntermediateDirectories: true)
        try fm.createDirectory(at: backup.appendingPathComponent("Capture"), withIntermediateDirectories: true)
        let store = try IndexStore(directory: tmp.appendingPathComponent("Store", isDirectory: true))
        let audit = AuditLog(directory: tmp.appendingPathComponent("Audit", isDirectory: true))

        let old = Date().addingTimeInterval(-120)
        let frames = (1...3).map { i in
            SyntheticCR3.make(.init(dateTimeOriginal: "2026:05:01 14:00:0\(i)", fileNumber: UInt32(1000000 + i), payloadSize: 64 << 10, seed: UInt64(i)))
        }
        // Backup has 001, 002, 003; Primary shifted them upward to 002, 003, 004.
        for (i, data) in frames.enumerated() {
            let bURL = backup.appendingPathComponent("Capture/Shot_00\(i + 1).CR3")
            let pURL = primary.appendingPathComponent("Capture/Shot_00\(i + 2).CR3")
            try data.write(to: bURL)
            try data.write(to: pURL)
            try fm.setAttributes([.modificationDate: old], ofItemAtPath: bURL.path)
            try fm.setAttributes([.modificationDate: old], ofItemAtPath: pURL.path)
        }

        let session = SessionRef(url: primary)
        let dest = BackupDestination(primarySessionID: session.id, backupURL: backup, volumeName: "SSD", syncMode: .sync)
        let moves = (0..<3).map { i in
            BackupSyncPlan.MoveItem(
                fromRelativePath: "Capture/Shot_00\(i + 1).CR3",
                toRelativePath: "Capture/Shot_00\(i + 2).CR3",
                sourceURL: primary.appendingPathComponent("Capture/Shot_00\(i + 2).CR3"),
                fromDestinationURL: backup.appendingPathComponent("Capture/Shot_00\(i + 1).CR3"),
                toDestinationURL: backup.appendingPathComponent("Capture/Shot_00\(i + 2).CR3"),
                size: UInt64(frames[i].count),
                sourceMtime: old.timeIntervalSince1970,
                sourceInode: nil,
                frameKey: nil,
                isCaseOnlyRename: false
            )
        }
        let plan = BackupSyncPlan(
            destination: dest, primaryRoot: primary, backupRoot: backup,
            policy: BackupSyncPolicy(settleWindow: 0),
            sourceProfile: BackupVolumeProfile(), volumeProfile: BackupVolumeProfile(),
            preflightIssue: nil, preflightWarnings: [],
            copies: [], moves: moves, archives: [], skipped: [], staleTempFiles: [],
            destinationFileCount: 3, destinationCaseSensitive: false,
            totalBytesToCopy: 0, netAdditionalBytesNeeded: 0, availableDestinationBytes: nil,
            requiresBulkRemovalConfirmation: false, plannedAt: Date()
        )
        #expect(plan.moves.count == 3)

        let res = BackupSyncer.execute(plan: plan, store: store, audit: audit)
        #expect(res.succeeded)
        #expect(res.movedCount == 3)
        #expect(res.errors.isEmpty)
        for (i, data) in frames.enumerated() {
            let got = try Data(contentsOf: backup.appendingPathComponent("Capture/Shot_00\(i + 2).CR3"))
            #expect(got == data)
        }
        #expect(!fm.fileExists(atPath: backup.appendingPathComponent("Capture/Shot_001.CR3").path))
        let captureContents = try fm.contentsOfDirectory(atPath: backup.appendingPathComponent("Capture").path)
        #expect(!captureContents.contains { $0.hasSuffix(".parity-stage") })
    }

    @Test func caseOnlyFolderRenameConvergesInOneSync() throws {
        let tmp = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: tmp) }
        // Only meaningful on a case-insensitive filesystem (default macOS APFS).
        let probe = BackupVolumeProfile.probe(at: tmp)
        guard !probe.isCaseSensitive else { return }

        let fm = FileManager.default
        let primary = tmp.appendingPathComponent("Primary/Shoot", isDirectory: true)
        let backup = tmp.appendingPathComponent("Backup/Shoot", isDirectory: true)
        try fm.createDirectory(at: primary.appendingPathComponent("Output/Day1"), withIntermediateDirectories: true)
        try fm.createDirectory(at: backup.appendingPathComponent("Output/day1"), withIntermediateDirectories: true)
        let store = try IndexStore(directory: tmp.appendingPathComponent("Store", isDirectory: true))
        let audit = AuditLog(directory: tmp.appendingPathComponent("Audit", isDirectory: true))

        let old = Date().addingTimeInterval(-120)
        let payload = Data("exported-image".utf8)
        let pFile = primary.appendingPathComponent("Output/Day1/a.jpg")
        let bFile = backup.appendingPathComponent("Output/day1/a.jpg")
        try payload.write(to: pFile)
        try payload.write(to: bFile)
        try fm.setAttributes([.modificationDate: old], ofItemAtPath: pFile.path)
        try fm.setAttributes([.modificationDate: old], ofItemAtPath: bFile.path)

        let session = SessionRef(url: primary)
        let dest = BackupDestination(primarySessionID: session.id, backupURL: backup, volumeName: "SSD", syncMode: .sync)

        let p1 = BackupPlanner.plan(primarySession: session, destination: dest, store: store, policy: BackupSyncPolicy(settleWindow: 0))
        #expect(p1.moves.count == 1)
        #expect(p1.moves[0].isCaseOnlyRename)

        let res1 = BackupSyncer.execute(plan: p1, store: store, audit: audit)
        #expect(res1.succeeded)
        #expect(res1.movedCount == 1)

        let dirs = try fm.contentsOfDirectory(atPath: backup.appendingPathComponent("Output").path)
        #expect(dirs.contains("Day1"))
        #expect(!dirs.contains("day1"))

        let p2 = BackupPlanner.plan(primarySession: session, destination: dest, store: store, policy: BackupSyncPolicy(settleWindow: 0))
        #expect(p2.moves.isEmpty)
        #expect(p2.copies.isEmpty)
        #expect(p2.archives.isEmpty)
    }

    // MARK: - #70 Symlink escape on backup destination is rejected

    @Test func symlinkDirectoryEscapeOnBackupIsRejected() throws {
        let tmp = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fm = FileManager.default

        let primary = tmp.appendingPathComponent("Primary/Shoot", isDirectory: true)
        let backup = tmp.appendingPathComponent("Backup/Shoot", isDirectory: true)
        let outside = tmp.appendingPathComponent("Outside", isDirectory: true)
        try fm.createDirectory(at: primary.appendingPathComponent("Output"), withIntermediateDirectories: true)
        try fm.createDirectory(at: backup, withIntermediateDirectories: true)
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: backup.appendingPathComponent("Output"), withDestinationURL: outside)

        let src = primary.appendingPathComponent("Output/export.jpg")
        try Data("secret".utf8).write(to: src)
        try fm.setAttributes([.modificationDate: Date().addingTimeInterval(-120)], ofItemAtPath: src.path)

        let store = try IndexStore(directory: tmp.appendingPathComponent("Store", isDirectory: true))
        let audit = AuditLog(directory: tmp.appendingPathComponent("Audit", isDirectory: true))
        let session = SessionRef(url: primary)
        let dest = BackupDestination(primarySessionID: session.id, backupURL: backup, volumeName: "SSD", syncMode: .sync)

        let plan = BackupPlanner.plan(primarySession: session, destination: dest, store: store, policy: BackupSyncPolicy(settleWindow: 0))
        let res = BackupSyncer.execute(plan: plan, store: store, audit: audit)
        #expect(!res.errors.isEmpty)
        #expect(!fm.fileExists(atPath: outside.appendingPathComponent("export.jpg").path))
    }

    // MARK: - #71 BackupSyncApproval rejects Archive→Delete policy flip

    @Test func approvalRejectsArchiveToPermanentDeleteFlip() throws {
        let tmp = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fm = FileManager.default

        let primary = tmp.appendingPathComponent("Primary/Shoot", isDirectory: true)
        let backup = tmp.appendingPathComponent("Backup/Shoot", isDirectory: true)
        try fm.createDirectory(at: primary, withIntermediateDirectories: true)
        try fm.createDirectory(at: backup, withIntermediateDirectories: true)
        try Data("old".utf8).write(to: backup.appendingPathComponent("notes.txt"))

        let session = SessionRef(url: primary)
        let dest = BackupDestination(primarySessionID: session.id, backupURL: backup, volumeName: "SSD", syncMode: .sync)

        let archivePlan = BackupPlanner.plan(
            primarySession: session, destination: dest, store: nil,
            policy: BackupSyncPolicy(archiveRemovedFiles: true, settleWindow: 0)
        )
        let approval = BackupSyncApproval(plan: archivePlan)

        let deletePlan = BackupPlanner.plan(
            primarySession: session, destination: dest, store: nil,
            policy: BackupSyncPolicy(archiveRemovedFiles: false, settleWindow: 0)
        )
        #expect(!approval.approves(deletePlan))
    }

    // MARK: - #72 Body without serial still blocks stubsNotOnCard & finds neighbor folder

    @Test func bodyWithoutSerialStillBlocksStubsNotOnCardAndPlansNeighbor() throws {
        let tmp = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fm = FileManager.default

        let sessionURL = tmp.appendingPathComponent("Shoot", isDirectory: true)
        let lookDir = sessionURL.appendingPathComponent("Capture/LookA", isDirectory: true)
        try fm.createDirectory(at: lookDir, withIntermediateDirectories: true)
        try Data().write(to: sessionURL.appendingPathComponent("Shoot.cosessiondb"))

        let f1 = SyntheticCR3.make(.init(dateTimeOriginal: "2026:05:01 15:00:00", serial: "", fileNumber: 1000001, seed: 1))
        let f2 = SyntheticCR3.make(.init(dateTimeOriginal: "2026:05:01 15:00:05", serial: "", fileNumber: 1000002, seed: 2))
        let f3 = SyntheticCR3.make(.init(dateTimeOriginal: "2026:05:01 15:00:10", serial: "", fileNumber: 1000003, seed: 3))
        let f4 = SyntheticCR3.make(.init(dateTimeOriginal: "2026:05:01 15:00:15", serial: "", fileNumber: 1000004, seed: 4))
        try f1.write(to: lookDir.appendingPathComponent("A_0001.CR3"))
        try SyntheticCR3.stub(of: f2).write(to: lookDir.appendingPathComponent("A_0002.CR3"))
        try f4.write(to: lookDir.appendingPathComponent("A_0004.CR3"))

        // Card holds f1, f3 (missing), and f4 — NOT f2 (which is a stub in session within f1..f4 span).
        let cardRoot = tmp.appendingPathComponent("Card", isDirectory: true)
        let dcim = cardRoot.appendingPathComponent("DCIM/100EOSR5", isDirectory: true)
        try fm.createDirectory(at: dcim, withIntermediateDirectories: true)
        try f1.write(to: dcim.appendingPathComponent("IMG_0001.CR3"))
        try f3.write(to: dcim.appendingPathComponent("IMG_0003.CR3"))
        try f4.write(to: dcim.appendingPathComponent("IMG_0004.CR3"))

        let project = ProjectScanner.scan(sessions: [SessionRef(url: sessionURL)], store: nil)
        let card = CardRef(id: "card-noserial", volumeURL: cardRoot, name: "EOS", capacity: nil, isRemovable: true)
        let report = Reconciler.reconcile(card: card, files: CardScanner.scan(card), project: project)

        #expect(report.stubsNotOnCard.count == 1)
        let missing = try #require(report.items(.missing).first)
        #expect(missing.plan?.neighborFolder == "Capture/LookA")
    }

    @Test func cr3ZeroFilledTailFlaggedCorruptWhileIsolatedZeroBlockStaysIntact() throws {
        let tmp = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: tmp) }

        let intact = SyntheticCR3.make(.init(dateTimeOriginal: "2026:05:01 15:30:00", fileNumber: 1000072, payloadSize: 2 << 20, seed: 72))

        // Variant A: zero the last 4% (only the 0.98 sample hits in the initial 10-point pass, then neighbor probe confirms zero run).
        var tailZeroed = intact
        let tailLen = tailZeroed.count / 25
        tailZeroed.replaceSubrange((tailZeroed.count - tailLen)..<tailZeroed.count, with: Data(count: tailLen))
        let tailURL = tmp.appendingPathComponent("tail_zero.CR3")
        try tailZeroed.write(to: tailURL)
        #expect(try CR3Inspector.inspect(url: tailURL).health == .corrupt)

        // Variant B: zero only a single isolated 4 KB block at the 50% sample offset -> stays intact.
        var oneBlockZeroed = intact
        let midOff = Int((UInt64(Double(oneBlockZeroed.count) * 0.5)) & ~4095)
        oneBlockZeroed.replaceSubrange(midOff..<(midOff + 4096), with: Data(count: 4096))
        let oneBlockURL = tmp.appendingPathComponent("one_zero_block.CR3")
        try oneBlockZeroed.write(to: oneBlockURL)
        #expect(try CR3Inspector.inspect(url: oneBlockURL).health == .intact)
    }

    // MARK: - #74 WrapNotes non-CR3 mismatch never prints "intact ()" & applyingLiveDestinations drops removed

    @Test func wrapNotesReportsNonCR3MismatchAndLiveDestinationsFiltersRemoved() {
        let destA = BackupDestination(primarySessionID: "/S", backupURL: URL(fileURLWithPath: "/Volumes/A/S"), volumeName: "DriveA")
        let destB = BackupDestination(primarySessionID: "/S", backupURL: URL(fileURLWithPath: "/Volumes/B/S"), volumeName: "DriveB")
        var stA = BackupStatus(
            destination: destA, isConnected: true, primaryCR3Count: 10, matchedCount: 10,
            missingCount: 0, damagedCount: 0, hashCheckedCount: 10, hashMismatchCount: 0, checkedAt: Date()
        )
        stA.fileMismatchPaths = ["Capture/clip.mov"]
        let stB = BackupStatus(
            destination: destB, isConnected: true, primaryCR3Count: 10, matchedCount: 10,
            missingCount: 0, damagedCount: 0, hashCheckedCount: 10, hashMismatchCount: 0, checkedAt: Date()
        )

        let notes = WrapNotes.format(
            project: ProjectSnapshot(sessions: [SessionRef(url: URL(fileURLWithPath: "/S"))], files: []),
            days: [], gaps: [], resolutions: [:], backups: [stA]
        )
        #expect(!notes.contains("intact ()"))
        #expect(notes.contains("1 other file checksum mismatch"))

        // Removing destB from live destinations must drop stB instead of resurrecting it.
        let filtered = [stA, stB].applyingLiveDestinations([destA])
        #expect(filtered.map(\.id) == [destA.id])
    }

    // MARK: - #75 TimelineBuilder splits CardRequest across mounted card

    @Test func timelineSplitsCardRequestAcrossMountedCard() {
        let base = Date(timeIntervalSince1970: 1_777_600_000)
        let session = SessionRef(url: URL(fileURLWithPath: "/tmp/Shoot"))
        func makeFile(_ sec: Int) -> SessionFile {
            var m = CaptureMetadata()
            m.model = "Canon EOS R5"
            m.bodySerial = "123456789"
            m.dateTimeOriginal = String(format: "2026:05:01 10:00:%02d", sec)
            let ins = Inspection(header: .cr3, size: 1000, metadata: m, structureOK: true, zeroSamples: 0, samples: 1, revision: 1)
            return SessionFile(url: URL(fileURLWithPath: "/tmp/Shoot/Capture/A_\(sec).CR3"),
                               session: session, bucket: .capture, relativeFolder: "Capture",
                               size: 1000, created: base.addingTimeInterval(Double(sec)),
                               modified: base.addingTimeInterval(Double(sec)), inspection: ins)
        }
        let f1 = makeFile(1)
        let f2 = makeFile(2) // on currently mounted card
        let f3 = makeFile(3)
        let project = ProjectSnapshot(sessions: [session], files: [f1, f2, f3])
        let built = TimelineBuilder.build(project, seen: [], available: [f2.key!.description])
        #expect(built.requests.count == 2)
    }

    // MARK: - #76 IoTuningOverrides preserves skipsVerification

    @Test func tuningOverridesPreserveSkipsVerification() {
        var base = IoTuningProfile()
        base.skipsVerification = true
        let applied = IoTuningOverrides(slabBytes: 4 << 20).applied(to: base)
        #expect(applied.skipsVerification)
    }

    @Test func backupFolderDoesNotSelectAnotherShootsSession() throws {
        let tmp = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fm = FileManager.default

        let otherShoot = tmp.appendingPathComponent("OtherShoot", isDirectory: true)
        try fm.createDirectory(at: otherShoot, withIntermediateDirectories: true)
        try Data().write(to: otherShoot.appendingPathComponent("OtherShoot.cosessiondb"))

        let myShoot = SessionRef(url: tmp.appendingPathComponent("MyShoot", isDirectory: true))
        let picked = BackupDiscovery.backupFolder(for: myShoot, in: otherShoot)
        #expect(picked.standardizedFileURL == otherShoot.appendingPathComponent("MyShoot", isDirectory: true).standardizedFileURL)
    }

    // MARK: - #79 Scoped .verified, per-session .skipped, and mtime in CardMediaFile.resolutionKey

    @Test func verifiedResolutionInvalidatesOnSessionRewriteAndSessionSwitch() throws {
        let tmp = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fm = FileManager.default

        let sessionA = tmp.appendingPathComponent("ShootA", isDirectory: true)
        let sessionB = tmp.appendingPathComponent("ShootB", isDirectory: true)
        try fm.createDirectory(at: sessionA.appendingPathComponent("Capture"), withIntermediateDirectories: true)
        try fm.createDirectory(at: sessionB.appendingPathComponent("Capture"), withIntermediateDirectories: true)
        try Data().write(to: sessionA.appendingPathComponent("ShootA.cosessiondb"))
        try Data().write(to: sessionB.appendingPathComponent("ShootB.cosessiondb"))

        let raw = SyntheticCR3.make(.init(dateTimeOriginal: "2026:05:10 10:00:00", fileNumber: 1000079, payloadSize: 64 << 10, seed: 79))
        let fixedDate = Date().addingTimeInterval(-120)
        let fileA = sessionA.appendingPathComponent("Capture/A_0079.CR3")
        let fileB = sessionB.appendingPathComponent("Capture/A_0079.CR3")
        try raw.write(to: fileA)
        try raw.write(to: fileB)
        try fm.setAttributes([.modificationDate: fixedDate], ofItemAtPath: fileA.path)
        try fm.setAttributes([.modificationDate: fixedDate], ofItemAtPath: fileB.path)

        let cardRoot = tmp.appendingPathComponent("Card", isDirectory: true)
        let dcim = cardRoot.appendingPathComponent("DCIM/100EOSR5", isDirectory: true)
        try fm.createDirectory(at: dcim, withIntermediateDirectories: true)
        try raw.write(to: dcim.appendingPathComponent("IMG_0079.CR3"))

        let store = try IndexStore(directory: tmp.appendingPathComponent("Store", isDirectory: true))
        let op = Operator(store: store, audit: AuditLog(directory: tmp.appendingPathComponent("Audit", isDirectory: true)))
        let card = CardRef(id: "card-79", volumeURL: cardRoot, name: "EOS", capacity: nil, isRemovable: true)
        let cardFiles = CardScanner.scan(card)

        // Verify against ShootA -> Safe to Format with hash verification enabled.
        let projA1 = ProjectScanner.scan(sessions: [SessionRef(url: sessionA)], store: store)
        let repA1 = Reconciler.reconcile(card: card, files: cardFiles, project: projA1)
        #expect(!Reconciler.gate(repA1, resolutions: store.resolutions(), requireHashVerification: true).isSafe)
        let itemA = try #require(repA1.items(.intact).first)
        #expect(try op.verify(itemA, cardID: card.id))
        #expect(Reconciler.gate(repA1, resolutions: store.resolutions(), requireHashVerification: true).isSafe)

        // Switching to ShootB (different session) must require re-verification.
        let projB = ProjectScanner.scan(sessions: [SessionRef(url: sessionB)], store: store)
        let repB = Reconciler.reconcile(card: card, files: cardFiles, project: projB)
        #expect(!Reconciler.gate(repB, resolutions: store.resolutions(), requireHashVerification: true).isSafe)

        // Rewriting ShootA's copy in place (same size, restored mtime, NEW ctime) must invalidate .verified.
        Thread.sleep(forTimeInterval: 0.02)
        var modified = raw
        modified[modified.count - 128] ^= 0xFF
        try modified.write(to: fileA)
        try fm.setAttributes([.modificationDate: fixedDate], ofItemAtPath: fileA.path)

        let projA2 = ProjectScanner.scan(sessions: [SessionRef(url: sessionA)], store: store)
        let repA2 = Reconciler.reconcile(card: card, files: cardFiles, project: projA2)
        #expect(!Reconciler.gate(repA2, resolutions: store.resolutions(), requireHashVerification: true).isSafe)
    }

    @Test func skippedMissingFramesAreScopedPerSessionAndZeroByteMediaKeysIncludeMtime() throws {
        let tmp = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fm = FileManager.default

        let sessionA = tmp.appendingPathComponent("ShootA", isDirectory: true)
        let sessionB = tmp.appendingPathComponent("ShootB", isDirectory: true)
        try fm.createDirectory(at: sessionA.appendingPathComponent("Capture"), withIntermediateDirectories: true)
        try fm.createDirectory(at: sessionB.appendingPathComponent("Capture"), withIntermediateDirectories: true)
        try Data().write(to: sessionA.appendingPathComponent("ShootA.cosessiondb"))
        try Data().write(to: sessionB.appendingPathComponent("ShootB.cosessiondb"))

        let anchor = SyntheticCR3.make(.init(dateTimeOriginal: "2026:05:10 10:00:00", fileNumber: 1000001, seed: 1))
        let missingRaw = SyntheticCR3.make(.init(dateTimeOriginal: "2026:05:10 10:00:05", fileNumber: 1000002, seed: 2))
        try anchor.write(to: sessionA.appendingPathComponent("Capture/A_0001.CR3"))
        try anchor.write(to: sessionB.appendingPathComponent("Capture/B_0001.CR3"))

        let cardRoot = tmp.appendingPathComponent("Card", isDirectory: true)
        let dcim = cardRoot.appendingPathComponent("DCIM/100EOSR5", isDirectory: true)
        try fm.createDirectory(at: dcim, withIntermediateDirectories: true)
        try anchor.write(to: dcim.appendingPathComponent("IMG_0001.CR3"))
        try missingRaw.write(to: dcim.appendingPathComponent("IMG_0002.CR3"))

        let card = CardRef(id: "card-skip-scope", volumeURL: cardRoot, name: "EOS", capacity: nil, isRemovable: true)
        let cardFiles = CardScanner.scan(card)

        let projA = ProjectScanner.scan(sessions: [SessionRef(url: sessionA)], store: nil)
        let repA = Reconciler.reconcile(card: card, files: cardFiles, project: projA)
        let missA = try #require(repA.items(.missing).first)
        let skipKeyA = missA.resolutionKey(for: .skipped, cardID: card.id)
        let resA: [String: Set<ResolutionAction>] = [skipKeyA: [.skipped]]

        // Safe in ShootA once skipped, but still blocks in ShootB.
        #expect(Reconciler.gate(repA, resolutions: resA, requireHashVerification: false).isSafe)
        let projB = ProjectScanner.scan(sessions: [SessionRef(url: sessionB)], store: nil)
        let repB = Reconciler.reconcile(card: card, files: cardFiles, project: projB)
        #expect(!Reconciler.gate(repB, resolutions: resA, requireHashVerification: false).isSafe)

        // Zero-byte non-CR3 media files with different mtimes get distinct resolution keys.
        let m1 = CardMediaFile(url: cardRoot.appendingPathComponent("CLIP.MP4"), relativePath: "CLIP.MP4",
                               ext: "MP4", size: 0, modified: Date(timeIntervalSince1970: 1_700_000_000), category: .video)
        let m2 = CardMediaFile(url: cardRoot.appendingPathComponent("CLIP.MP4"), relativePath: "CLIP.MP4",
                               ext: "MP4", size: 0, modified: Date(timeIntervalSince1970: 1_700_000_120), category: .video)
        #expect(m1.resolutionKey(cardID: card.id) != m2.resolutionKey(cardID: card.id))
    }

    // MARK: - ShotSequence constant vs varying unresolved bit 0

    @Test func shotSequenceBridgesConstantUnresolvedBit0AndBlocksVaryingUnresolvedBit0() {
        let keyBytes: [UInt8] = [0xA5, 0x5A, 0x12, 0x34, 0x56, 0x78, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
        func makeMeta(shot: UInt32, sec: Int) -> CaptureMetadata {
            var m = CaptureMetadata()
            m.model = "Canon EOS R5"
            m.bodySerial = "999"
            m.dateTimeOriginal = String(format: "2026:05:10 10:00:%02d", sec)
            m.subSecTimeOriginal = "00"
            let t = m.cameraTime!
            let v = UInt64(shot & 0x1FFFF) | UInt64(t) << 17
            var plain = (0..<6).map { UInt8(truncatingIfNeeded: v >> UInt64($0 * 8)) }
            plain += [UInt8](repeating: 0, count: 10)
            let id = Data(zip(plain, keyBytes).map { $0 ^ $1 })
            m.shotCounter = .canonImageID(id, cameraTime: t)
            return m
        }

        // Case 1: Constant bit 0 (even shots 0, 2, 4, 6) -> bit 0 has no votes but is constant across the line,
        // so ShotSequence bridges through it and measures exact distance = 2 (and rejects an odd out-of-line shot).
        let evenMetas = [0, 2, 4, 6].enumerated().map { makeMeta(shot: UInt32($1), sec: $0 * 5) }
        let evenSeq = ShotSequence(evenMetas)
        #expect(evenSeq.distance(from: evenMetas[0], to: evenMetas[1]) == 2)
        #expect(evenSeq.distance(from: evenMetas[1], to: evenMetas[2]) == 2)
        #expect(evenSeq.position(makeMeta(shot: 1, sec: 2)) == nil)

        // Case 2: Varying unresolved bit 0 (0, 3, 4, 7: adjacent XORs are 0b11, 0b111, 0b11 so bit 0 never gets
        // a highest-bit vote, yet varies across frames) -> position() must return nil to avoid fake gaps.
        let varyingMetas = [0, 3, 4, 7].enumerated().map { makeMeta(shot: UInt32($1), sec: $0 * 5) }
        let varyingSeq = ShotSequence(varyingMetas)
        #expect(varyingSeq.position(varyingMetas[0]) == nil)
        #expect(varyingSeq.distance(from: varyingMetas[0], to: varyingMetas[2]) == nil)
    }
}
