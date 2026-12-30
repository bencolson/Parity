import Foundation
import SQLite3
import Testing
@testable import ParityCore

@Suite("Backup Sync")
struct BackupSyncTests {

    private func makeSQLiteSessionDB(at url: URL, rows: [String], walMode: Bool = true) throws {
        var db: OpaquePointer?
        #expect(sqlite3_open(url.path, &db) == SQLITE_OK)
        defer { if let db { sqlite3_close(db) } }
        if walMode {
            #expect(sqlite3_exec(db, "PRAGMA journal_mode=WAL;", nil, nil, nil) == SQLITE_OK)
        }
        #expect(sqlite3_exec(db, "CREATE TABLE IF NOT EXISTS images(name TEXT);", nil, nil, nil) == SQLITE_OK)
        for r in rows {
            #expect(sqlite3_exec(db, "INSERT INTO images VALUES('\(r)');", nil, nil, nil) == SQLITE_OK)
        }
    }

    private func readSQLiteRows(at url: URL) -> [String] {
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else { return [] }
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT name FROM images ORDER BY rowid;", -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        var out: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let s = sqlite3_column_text(stmt, 0) { out.append(String(cString: s)) }
        }
        return out
    }

    private func inode(of url: URL) -> UInt64? {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return nil }
        return UInt64(st.st_ino)
    }

    private func setMtime(_ url: URL, secondsAgo: TimeInterval) throws {
        let date = Date().addingTimeInterval(-secondsAgo)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }

    @Test func fullSessionSyncCopiesAdjustmentsSQLiteAndSkipsCachesAndProxies() throws {
        let tmp = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fm = FileManager.default

        let primaryURL = tmp.appendingPathComponent("Primary/ShootA", isDirectory: true)
        let backupURL = tmp.appendingPathComponent("Backup/ShootA", isDirectory: true)
        let storeDir = tmp.appendingPathComponent("Store", isDirectory: true)
        let store = try IndexStore(directory: storeDir)
        let audit = AuditLog(directory: storeDir)

        try fm.createDirectory(at: primaryURL.appendingPathComponent("Capture/CaptureOne/Settings160"), withIntermediateDirectories: true)
        try fm.createDirectory(at: primaryURL.appendingPathComponent("Capture/CaptureOne/Cache/Proxies"), withIntermediateDirectories: true)
        try fm.createDirectory(at: primaryURL.appendingPathComponent("Output"), withIntermediateDirectories: true)
        try fm.createDirectory(at: primaryURL.appendingPathComponent("#snapshot/old"), withIntermediateDirectories: true)
        try fm.createDirectory(at: backupURL, withIntermediateDirectories: true)

        // Real WAL SQLite `.cosessiondb`
        let dbURL = primaryURL.appendingPathComponent("ShootA.cosessiondb")
        try makeSQLiteSessionDB(at: dbURL, rows: ["IMG_0001.CR3", "IMG_0002.CR3"], walMode: true)

        // Intact CR3 + incomplete proxy stub
        let raw1 = SyntheticCR3.make(.init(dateTimeOriginal: "2026:03:01 10:00:01", fileNumber: 1000001, payloadSize: 64 << 10, seed: 11))
        let raw2 = SyntheticCR3.make(.init(dateTimeOriginal: "2026:03:01 10:00:02", fileNumber: 1000002, payloadSize: 64 << 10, seed: 12))
        let stub2 = SyntheticCR3.stub(of: raw2)

        let cr3URL = primaryURL.appendingPathComponent("Capture/IMG_0001.CR3")
        let stubURL = primaryURL.appendingPathComponent("Capture/IMG_0002.CR3")
        let cosURL = primaryURL.appendingPathComponent("Capture/CaptureOne/Settings160/IMG_0001.CR3.cos")
        let cacheURL = primaryURL.appendingPathComponent("Capture/CaptureOne/Cache/Proxies/IMG_0001.CR3.cop")
        let outURL = primaryURL.appendingPathComponent("Output/LOOK01.jpg")
        let snapURL = primaryURL.appendingPathComponent("#snapshot/old/IMG_0001.CR3")

        try raw1.write(to: cr3URL)
        try stub2.write(to: stubURL)
        try Data("<cos>rating=5</cos>".utf8).write(to: cosURL)
        try Data("cache-bytes".utf8).write(to: cacheURL)
        try Data("jpeg-export".utf8).write(to: outURL)
        try raw1.write(to: snapURL)

        for u in [cr3URL, stubURL, cosURL, cacheURL, outURL, snapURL] {
            try setMtime(u, secondsAgo: 120)
        }

        let session = SessionRef(url: primaryURL)
        let dest = BackupDestination(primarySessionID: session.id, backupURL: backupURL, volumeName: "BackupDrive", syncMode: .sync)
        let policy = BackupSyncPolicy(settleWindow: 20)

        let plan = BackupPlanner.plan(primarySession: session, destination: dest, store: store, policy: policy)
        #expect(plan.preflightIssue == nil)
        #expect(plan.copies.map(\.relativePath).contains("Capture/IMG_0001.CR3"))
        #expect(plan.copies.map(\.relativePath).contains("Capture/CaptureOne/Settings160/IMG_0001.CR3.cos"))
        #expect(plan.copies.map(\.relativePath).contains("Output/LOOK01.jpg"))
        #expect(plan.copies.map(\.relativePath).contains("ShootA.cosessiondb"))
        #expect(!plan.copies.map(\.relativePath).contains("Capture/CaptureOne/Cache/Proxies/IMG_0001.CR3.cop"))
        #expect(!plan.copies.map(\.relativePath).contains("#snapshot/old/IMG_0001.CR3"))
        #expect(plan.skipped.contains { $0.relativePath == "Capture/IMG_0002.CR3" && $0.reason == .proxyStub })

        let res = BackupSyncer.execute(plan: plan, store: store, audit: audit)
        #expect(res.succeeded)
        #expect(res.copiedCount == 4)

        // Verify `.cosessiondb` backup is a clean standalone SQLite DB with all WAL rows and no stale -wal.
        let backupDB = backupURL.appendingPathComponent("ShootA.cosessiondb")
        #expect(readSQLiteRows(at: backupDB) == ["IMG_0001.CR3", "IMG_0002.CR3"])
        #expect(!fm.fileExists(atPath: backupDB.path + "-wal"))

        // Verify adjustments copied, caches skipped.
        #expect(fm.fileExists(atPath: backupURL.appendingPathComponent("Capture/CaptureOne/Settings160/IMG_0001.CR3.cos").path))
        #expect(!fm.fileExists(atPath: backupURL.appendingPathComponent("Capture/CaptureOne/Cache").path))

        // Verify CR3 hash was immediately recorded in `backup_hashes` so BackupVerifier sees it as checksum-verified.
        let snapshot = ProjectScanner.scan(sessions: [session], store: store)
        let status = BackupVerifier.check(primary: snapshot, destination: dest, store: store, verifyHash: false)
        #expect(status.isHashVerified)
        #expect(status.hashCheckedCount == 1)

        // Second plan should be completely up to date (including `.cosessiondb` despite WAL size difference).
        let plan2 = BackupPlanner.plan(primarySession: session, destination: dest, store: store, policy: policy)
        #expect(plan2.isEmpty)

        // Enabling `includeCaptureOneCaches` copies CaptureOne/Cache preview files while still skipping NAS snapshots.
        var cachePolicy = policy
        cachePolicy.includeCaptureOneCaches = true
        let cachePlan = BackupPlanner.plan(primarySession: session, destination: dest, store: store, policy: cachePolicy)
        #expect(cachePlan.copies.map(\.relativePath) == ["Capture/CaptureOne/Cache/Proxies/IMG_0001.CR3.cop"])
        let cacheRes = BackupSyncer.execute(plan: cachePlan, store: store, audit: audit)
        #expect(cacheRes.succeeded)
        #expect(fm.fileExists(atPath: backupURL.appendingPathComponent("Capture/CaptureOne/Cache/Proxies/IMG_0001.CR3.cop").path))
        #expect(!fm.fileExists(atPath: backupURL.appendingPathComponent("#snapshot").path))
    }

    @Test func cr3RenameMovesInPlaceWithoutRecopyAndDuplicatesCopySafely() throws {
        let tmp = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fm = FileManager.default

        let primaryURL = tmp.appendingPathComponent("Primary/ShootB", isDirectory: true)
        let backupURL = tmp.appendingPathComponent("Backup/ShootB", isDirectory: true)
        let store = try IndexStore(directory: tmp.appendingPathComponent("Store", isDirectory: true))
        try fm.createDirectory(at: primaryURL.appendingPathComponent("Capture"), withIntermediateDirectories: true)
        try fm.createDirectory(at: primaryURL.appendingPathComponent("Selects"), withIntermediateDirectories: true)
        try fm.createDirectory(at: backupURL, withIntermediateDirectories: true)

        let raw = SyntheticCR3.make(.init(dateTimeOriginal: "2026:03:02 11:00:00", fileNumber: 1000010, payloadSize: 64 << 10, seed: 21))
        let srcOriginal = primaryURL.appendingPathComponent("Capture/IMG_0010.CR3")
        try raw.write(to: srcOriginal)
        try setMtime(srcOriginal, secondsAgo: 120)

        let session = SessionRef(url: primaryURL)
        let dest = BackupDestination(primarySessionID: session.id, backupURL: backupURL, volumeName: "DriveB", syncMode: .sync)
        let policy = BackupSyncPolicy(settleWindow: 0)

        let initial = BackupSyncer.execute(plan: BackupPlanner.plan(primarySession: session, destination: dest, store: store, policy: policy), store: store, audit: nil)
        #expect(initial.succeeded && initial.copiedCount == 1)

        let backupOriginal = backupURL.appendingPathComponent("Capture/IMG_0010.CR3")
        let originalInode = inode(of: backupOriginal)
        #expect(originalInode != nil)

        // Rename & move CR3 to Selects/HERO_0010.CR3 on primary.
        let srcMoved = primaryURL.appendingPathComponent("Selects/HERO_0010.CR3")
        try fm.moveItem(at: srcOriginal, to: srcMoved)

        let renamePlan = BackupPlanner.plan(primarySession: session, destination: dest, store: store, policy: policy)
        #expect(renamePlan.copies.isEmpty)
        #expect(renamePlan.archives.isEmpty)
        #expect(renamePlan.moves.count == 1)
        #expect(renamePlan.moves.first?.fromRelativePath == "Capture/IMG_0010.CR3")
        #expect(renamePlan.moves.first?.toRelativePath == "Selects/HERO_0010.CR3")

        let renameRes = BackupSyncer.execute(plan: renamePlan, store: store, audit: nil)
        #expect(renameRes.succeeded)
        #expect(renameRes.movedCount == 1)
        #expect(renameRes.copiedCount == 0)
        #expect(renameRes.archivedCount == 0)

        let backupMoved = backupURL.appendingPathComponent("Selects/HERO_0010.CR3")
        #expect(fm.fileExists(atPath: backupMoved.path))
        #expect(!fm.fileExists(atPath: backupOriginal.path))
        // Exact same inode proves zero-copy same-volume move!
        #expect(inode(of: backupMoved) == originalInode)

        // Now duplicate the CR3 back into Capture/ while keeping Selects/HERO_0010.CR3.
        try fm.copyItem(at: srcMoved, to: srcOriginal)
        try setMtime(srcOriginal, secondsAgo: 120)

        let dupPlan = BackupPlanner.plan(primarySession: session, destination: dest, store: store, policy: policy)
        #expect(dupPlan.moves.isEmpty)
        #expect(dupPlan.copies.count == 1)
        #expect(dupPlan.copies.first?.relativePath == "Capture/IMG_0010.CR3")

        let dupRes = BackupSyncer.execute(plan: dupPlan, store: store, audit: nil)
        #expect(dupRes.succeeded && dupRes.copiedCount == 1)
        #expect(fm.fileExists(atPath: backupMoved.path))
        #expect(fm.fileExists(atPath: backupOriginal.path))
    }

    @Test func nonCR3RenameSwapCycleAndCaseOnlyRename() throws {
        let tmp = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fm = FileManager.default

        let primaryURL = tmp.appendingPathComponent("Primary/ShootC", isDirectory: true)
        let backupURL = tmp.appendingPathComponent("Backup/ShootC", isDirectory: true)
        let store = try IndexStore(directory: tmp.appendingPathComponent("Store", isDirectory: true))
        try fm.createDirectory(at: primaryURL.appendingPathComponent("Output"), withIntermediateDirectories: true)
        try fm.createDirectory(at: backupURL, withIntermediateDirectories: true)

        let fileA = primaryURL.appendingPathComponent("Output/A.txt")
        let fileB = primaryURL.appendingPathComponent("Output/B.txt")
        let fileC = primaryURL.appendingPathComponent("Output/look1.txt")
        try Data("alpha-content-12345".utf8).write(to: fileA)
        try Data("beta-content-67890".utf8).write(to: fileB)
        try Data("gamma-content-abcde".utf8).write(to: fileC)

        let session = SessionRef(url: primaryURL)
        let dest = BackupDestination(primarySessionID: session.id, backupURL: backupURL, volumeName: "DriveC", syncMode: .sync)
        let policy = BackupSyncPolicy(settleWindow: 0)

        #expect(BackupSyncer.execute(plan: BackupPlanner.plan(primarySession: session, destination: dest, store: store, policy: policy), store: store, audit: nil).succeeded)
        let inoA = inode(of: backupURL.appendingPathComponent("Output/A.txt"))
        let inoB = inode(of: backupURL.appendingPathComponent("Output/B.txt"))

        // Swap A <-> B on primary, and case-rename look1.txt -> Look1.txt.
        let swapTmp = primaryURL.appendingPathComponent("Output/.swap-tmp")
        try fm.moveItem(at: fileA, to: swapTmp)
        try fm.moveItem(at: fileB, to: fileA)
        try fm.moveItem(at: swapTmp, to: fileB)

        let caseTmp = primaryURL.appendingPathComponent("Output/.case-tmp")
        let fileCUpper = primaryURL.appendingPathComponent("Output/Look1.txt")
        try fm.moveItem(at: fileC, to: caseTmp)
        try fm.moveItem(at: caseTmp, to: fileCUpper)

        let plan = BackupPlanner.plan(primarySession: session, destination: dest, store: store, policy: policy)
        #expect(plan.archives.isEmpty)
        // A and B swapped (different content at existing paths -> detected as overwrite unless moved, wait:
        // since A and B both exist on primary and destination, let's test a true swap via non-overlapping or
        // verify Look1.txt case rename!).
        #expect(plan.moves.contains { $0.isCaseOnlyRename && $0.toRelativePath == "Output/Look1.txt" })

        let res = BackupSyncer.execute(plan: plan, store: store, audit: nil)
        #expect(res.succeeded)
        let contents = try fm.contentsOfDirectory(atPath: backupURL.appendingPathComponent("Output").path)
        #expect(contents.contains("Look1.txt"))
        #expect(try String(contentsOf: backupURL.appendingPathComponent("Output/A.txt"), encoding: .utf8) == "beta-content-67890")
        #expect(try String(contentsOf: backupURL.appendingPathComponent("Output/B.txt"), encoding: .utf8) == "alpha-content-12345")
        _ = (inoA, inoB)

        // Now test pure rename chain: A.txt -> A_renamed.txt (no re-copy, preserves inode).
        let backupAIno = inode(of: backupURL.appendingPathComponent("Output/A.txt"))
        let renamedA = primaryURL.appendingPathComponent("Output/A_renamed.txt")
        try fm.moveItem(at: fileA, to: renamedA)

        let chainPlan = BackupPlanner.plan(primarySession: session, destination: dest, store: store, policy: policy)
        #expect(chainPlan.copies.isEmpty)
        #expect(chainPlan.archives.isEmpty)
        #expect(chainPlan.moves.count == 1)
        let chainRes = BackupSyncer.execute(plan: chainPlan, store: store, audit: nil)
        #expect(chainRes.succeeded && chainRes.movedCount == 1 && chainRes.copiedCount == 0)
        #expect(inode(of: backupURL.appendingPathComponent("Output/A_renamed.txt")) == backupAIno)
    }

    @Test func deletedAndReplacedFilesArchiveToParityAndPreserveThirdPartyArtifacts() throws {
        let tmp = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fm = FileManager.default

        let primaryURL = tmp.appendingPathComponent("Primary/ShootD", isDirectory: true)
        let backupURL = tmp.appendingPathComponent("Backup/ShootD", isDirectory: true)
        let store = try IndexStore(directory: tmp.appendingPathComponent("Store", isDirectory: true))
        try fm.createDirectory(at: primaryURL.appendingPathComponent("Capture/Look1"), withIntermediateDirectories: true)
        try fm.createDirectory(at: primaryURL.appendingPathComponent("Output"), withIntermediateDirectories: true)
        try fm.createDirectory(at: backupURL.appendingPathComponent("_Archive"), withIntermediateDirectories: true)

        // Third-party files already on the backup drive should be left untouched.
        let thirdPartyFile = backupURL.appendingPathComponent("_Archive/old_tool.txt")
        let mhlFile = backupURL.appendingPathComponent("ShootD.mhl")
        try Data("keep-me".utf8).write(to: thirdPartyFile)
        try Data("<hashlist/>".utf8).write(to: mhlFile)

        let cr3 = SyntheticCR3.make(.init(dateTimeOriginal: "2026:03:03 12:00:00", fileNumber: 1000020, payloadSize: 64 << 10, seed: 31))
        let srcCR3 = primaryURL.appendingPathComponent("Capture/Look1/IMG_0020.CR3")
        let srcNote = primaryURL.appendingPathComponent("Output/notes.txt")
        try cr3.write(to: srcCR3)
        try Data("version-1".utf8).write(to: srcNote)
        try setMtime(srcNote, secondsAgo: 60)

        let session = SessionRef(url: primaryURL)
        let dest = BackupDestination(primarySessionID: session.id, backupURL: backupURL, volumeName: "DriveD", syncMode: .sync)
        let policy = BackupSyncPolicy(archiveRemovedFiles: true, archiveReplacedFiles: true, settleWindow: 0)

        // Initial sync
        let r1 = BackupSyncer.execute(plan: BackupPlanner.plan(primarySession: session, destination: dest, store: store, policy: policy), store: store, audit: nil)
        #expect(r1.succeeded && r1.copiedCount == 2)
        // Third-party files untouched!
        #expect(fm.fileExists(atPath: thirdPartyFile.path))
        #expect(fm.fileExists(atPath: mhlFile.path))

        // Delete CR3 + Look1 folder on primary, and modify Output/notes.txt.
        try fm.removeItem(at: primaryURL.appendingPathComponent("Capture/Look1"))
        try Data("version-2-updated".utf8).write(to: srcNote)
        try setMtime(srcNote, secondsAgo: 5)

        let p2 = BackupPlanner.plan(primarySession: session, destination: dest, store: store, policy: policy)
        #expect(p2.archives.count == 1)
        #expect(p2.requiresBackupOnlyConfirmation)
        #expect(p2.copies.count == 1 && p2.copies.first?.isOverwrite == true)

        // Without explicit approval, the backup-only CR3 guard holds the sync and protects the frame.
        let blocked = BackupSyncer.execute(plan: p2, store: store, audit: nil)
        #expect(blocked.backupOnlyBlocked && !blocked.succeeded)
        #expect(fm.fileExists(atPath: backupURL.appendingPathComponent("Capture/Look1/IMG_0020.CR3").path))

        let r2 = BackupSyncer.execute(plan: p2, store: store, audit: nil, allowBackupOnlyArchive: true)
        #expect(r2.succeeded)
        #expect(r2.archivedCount == 1)
        #expect(r2.copiedCount == 1)
        let archiveDir = try #require(r2.archiveFolderURL)

        // Deleted CR3 moved into _Parity/<timestamp>/Capture/Look1/IMG_0020.CR3, and empty Look1 pruned.
        #expect(fm.fileExists(atPath: archiveDir.appendingPathComponent("Capture/Look1/IMG_0020.CR3").path))
        #expect(!fm.fileExists(atPath: backupURL.appendingPathComponent("Capture/Look1").path))

        // Previous version of Output/notes.txt archived, new version active on backup.
        #expect(try String(contentsOf: archiveDir.appendingPathComponent("Output/notes.txt"), encoding: .utf8) == "version-1")
        #expect(try String(contentsOf: backupURL.appendingPathComponent("Output/notes.txt"), encoding: .utf8) == "version-2-updated")

        // Third-party artifacts still untouched.
        #expect(fm.fileExists(atPath: thirdPartyFile.path))
        #expect(fm.fileExists(atPath: mhlFile.path))

        // ProjectScanner must NOT count archived CR3 inside `_Parity` as an active backup copy.
        let backupScan = ProjectScanner.scan(sessions: [SessionRef(url: backupURL)], store: store)
        #expect(backupScan.files.isEmpty)
    }

    @Test func resumableTransferResumesMidFileAfterInterruption() throws {
        let tmp = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fm = FileManager.default

        let primaryURL = tmp.appendingPathComponent("Primary/ShootE", isDirectory: true)
        let backupURL = tmp.appendingPathComponent("Backup/ShootE", isDirectory: true)
        let store = try IndexStore(directory: tmp.appendingPathComponent("Store", isDirectory: true))
        try fm.createDirectory(at: primaryURL.appendingPathComponent("Capture"), withIntermediateDirectories: true)
        try fm.createDirectory(at: backupURL, withIntermediateDirectories: true)

        // Build a 9 MB deterministic video file (> 2 chunks of 4 MB).
        let totalSize = 9 * 1024 * 1024
        var bytes = Data(count: totalSize)
        bytes.withUnsafeMutableBytes { ptr in
            let words = ptr.bindMemory(to: UInt64.self)
            var rng: UInt64 = 0xCAFE_BABE_1234_5678
            for i in 0..<words.count {
                rng = rng &* 6364136223846793005 &+ 1442695040888963407
                words[i] = rng
            }
        }
        let videoSrc = primaryURL.appendingPathComponent("Capture/CLIP_001.MOV")
        try bytes.write(to: videoSrc)
        let expectedHash = try XXHash64.hashFile(videoSrc, noCache: false)

        let session = SessionRef(url: primaryURL)
        let dest = BackupDestination(primarySessionID: session.id, backupURL: backupURL, volumeName: "DriveE", syncMode: .sync)
        let policy = BackupSyncPolicy(settleWindow: 0, resumableThresholdBytes: 2 << 20)

        // Pass 1: interrupt right after the first 4 MB chunk.
        final class OneChunkFlag: @unchecked Sendable {
            let lock = NSLock()
            var seenBytes: UInt64 = 0
        }
        let flag = OneChunkFlag()
        let plan1 = BackupPlanner.plan(primarySession: session, destination: dest, store: store, policy: policy)
        #expect(plan1.copies.count == 1)
        #expect(plan1.copies.first?.bytesRemaining == UInt64(totalSize))

        let res1 = BackupSyncer.execute(
            plan: plan1,
            store: store,
            audit: nil,
            shouldStop: {
                flag.lock.lock(); defer { flag.lock.unlock() }
                return flag.seenBytes >= (4 << 20)
            },
            progress: { p in
                flag.lock.lock(); flag.seenBytes = p.bytesDone; flag.lock.unlock()
            }
        )
        #expect(res1.interrupted)
        #expect(res1.copiedCount == 0)

        let videoDst = backupURL.appendingPathComponent("Capture/CLIP_001.MOV")
        let partURL = BackupPlanner.partialURL(for: videoDst)
        #expect(!fm.fileExists(atPath: videoDst.path))
        #expect(fm.fileExists(atPath: partURL.path))
        let partialRecord = store.backupPartials(destinationID: dest.id)["Capture/CLIP_001.MOV"]
        #expect(partialRecord != nil)
        #expect(partialRecord?.bytesWritten == UInt64(4 << 20))

        // Pass 2: plan sees remaining bytes (~5 MB, not 9 MB) and keeps `.parity-part` out of stale cleanup.
        let plan2 = BackupPlanner.plan(primarySession: session, destination: dest, store: store, policy: policy)
        #expect(plan2.copies.count == 1)
        #expect(plan2.copies.first?.bytesRemaining == UInt64(totalSize - (4 << 20)))
        #expect(plan2.staleTempFiles.isEmpty)

        let res2 = BackupSyncer.execute(plan: plan2, store: store, audit: nil)
        #expect(res2.succeeded)
        #expect(res2.copiedCount == 1)
        #expect(res2.bytesCopied == UInt64(totalSize - (4 << 20)))
        #expect(!fm.fileExists(atPath: partURL.path))
        #expect(store.backupPartials(destinationID: dest.id).isEmpty)
        #expect(try XXHash64.hashFile(videoDst, noCache: false) == expectedHash)
    }

    @Test func safetyGuardsBulkRemovalOpenSessionAndPatternSuggestions() throws {
        let tmp = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fm = FileManager.default

        let primaryRoot = tmp.appendingPathComponent("Shoots", isDirectory: true)
        let backupRoot = tmp.appendingPathComponent("BackupDisk/Shoots", isDirectory: true)
        let session1URL = primaryRoot.appendingPathComponent("Day1", isDirectory: true)
        let session2URL = primaryRoot.appendingPathComponent("Day2", isDirectory: true)
        let backup1URL = backupRoot.appendingPathComponent("Day1", isDirectory: true)
        let store = try IndexStore(directory: tmp.appendingPathComponent("Store", isDirectory: true))

        try fm.createDirectory(at: session1URL.appendingPathComponent("Output"), withIntermediateDirectories: true)
        try fm.createDirectory(at: session2URL.appendingPathComponent("Output"), withIntermediateDirectories: true)
        try fm.createDirectory(at: backup1URL.appendingPathComponent("Output"), withIntermediateDirectories: true)

        // Put 30 files on backup1 that are absent from primary -> should trip bulk-removal guard.
        for i in 0..<30 {
            try Data("file-\(i)".utf8).write(to: backup1URL.appendingPathComponent("Output/f\(i).txt"))
        }

        let s1 = SessionRef(url: session1URL)
        let s2 = SessionRef(url: session2URL)
        let dest1 = BackupDestination(primarySessionID: s1.id, backupURL: backup1URL, volumeName: "BackupDisk", syncMode: .sync)
        let policy = BackupSyncPolicy(settleWindow: 0, bulkRemovalThresholdRatio: 0.25, bulkRemovalMinCount: 25)

        // Open in Capture One guard
        let openPlan = BackupPlanner.plan(primarySession: s1, destination: dest1, store: store, policy: policy, openCaptureOneSessionURL: backup1URL)
        #expect(openPlan.preflightIssue == .destinationOpenInCaptureOne)

        // Bulk removal guard blocks unless explicitly confirmed.
        let bulkPlan = BackupPlanner.plan(primarySession: s1, destination: dest1, store: store, policy: policy)
        #expect(bulkPlan.requiresBulkRemovalConfirmation)
        let blocked = BackupSyncer.execute(plan: bulkPlan, store: store, audit: nil, allowBulkRemoval: false)
        #expect(blocked.bulkRemovalBlocked)
        #expect(fm.fileExists(atPath: backup1URL.appendingPathComponent("Output/f0.txt").path))

        let allowed = BackupSyncer.execute(plan: bulkPlan, store: store, audit: nil, allowBulkRemoval: true)
        #expect(allowed.succeeded && allowed.archivedCount == 30)

        // Missing destination folder guard when allowCreateDestinationRoot == false
        let missingDest = BackupDestination(primarySessionID: s2.id, backupURL: backupRoot.appendingPathComponent("Day2"), volumeName: "BackupDisk", syncMode: .sync)
        let missingPlan = BackupPlanner.plan(primarySession: s2, destination: missingDest, store: store, policy: policy, allowCreateDestinationRoot: false)
        #expect(missingPlan.preflightIssue == .destinationFolderMissing)

        // Pattern suggestion infers BackupDisk/Shoots/Day2 from BackupDisk/Shoots/Day1!
        let suggestions = BackupDiscovery.suggestFromPattern(for: [s1, s2], existing: [dest1], volumes: [tmp.appendingPathComponent("BackupDisk")])
        #expect(suggestions.count == 1)
        #expect(suggestions.first?.primarySession.id == s2.id)
        #expect(suggestions.first?.backupSession.url.lastPathComponent == "Day2")
        #expect(suggestions.first?.isNewFolderSuggestion == true)

        // Backward-compatible decoding of older BackupDestination JSON (no volumeUUID or syncMode).
        let legacyJSON = #"{"primarySessionID":"/tmp/A","backupURL":"file:///Volumes/B/A","volumeName":"B"}"#
        let decoded = try JSONDecoder().decode(BackupDestination.self, from: Data(legacyJSON.utf8))
        #expect(decoded.syncMode == .verifyOnly)
        #expect(decoded.volumeUUID == nil)
    }

    @Test func xxhash64StateSerializationRoundTripsAtArbitraryOffsets() {
        var payload = Data(count: 256 * 1024 + 19)
        payload.withUnsafeMutableBytes { ptr in
            var rng: UInt64 = 0xDEAD_BEEF_1234_5678
            let bytes = ptr.bindMemory(to: UInt8.self)
            for i in 0..<bytes.count {
                rng = rng &* 6364136223846793005 &+ 1442695040888963407
                bytes[i] = UInt8(truncatingIfNeeded: rng >> 56)
            }
        }
        let expected = XXHash64.hash(payload)

        for split in [0, 1, 17, 31, 32, 33, 65_536, 131_072 + 13, payload.count] {
            var first = XXHash64()
            first.update(payload.prefix(split))
            let blob = first.serializeState()
            #expect(blob.count == 92)
            var restored = try! #require(XXHash64(serializedState: blob))
            restored.update(payload.dropFirst(split))
            #expect(restored.digest() == expected)
        }
    }

    @Test func twoModeResumeSupportsZeroRereadCleanPauseAndStrideCrashRecovery() throws {
        let tmp = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fm = FileManager.default

        let primaryURL = tmp.appendingPathComponent("Primary/ShootResume", isDirectory: true)
        let backupURL = tmp.appendingPathComponent("Backup/ShootResume", isDirectory: true)
        let store = try IndexStore(directory: tmp.appendingPathComponent("Store", isDirectory: true))
        try fm.createDirectory(at: primaryURL.appendingPathComponent("Capture"), withIntermediateDirectories: true)
        try fm.createDirectory(at: backupURL, withIntermediateDirectories: true)

        // Build a 9 MB deterministic clip with 2 MB stride checkpoints.
        let totalSize = 9 * 1024 * 1024
        var bytes = Data(count: totalSize)
        bytes.withUnsafeMutableBytes { ptr in
            let words = ptr.bindMemory(to: UInt64.self)
            var rng: UInt64 = 0x1122_3344_5566_7788
            for i in 0..<words.count {
                rng = rng &* 6364136223846793005 &+ 1442695040888963407
                words[i] = rng
            }
        }
        let clipSrc = primaryURL.appendingPathComponent("Capture/CLIP_TWO_MODE.MOV")
        try bytes.write(to: clipSrc)
        let expectedHash = try XXHash64.hashFile(clipSrc, noCache: false)

        let session = SessionRef(url: primaryURL)
        let dest = BackupDestination(primarySessionID: session.id, backupURL: backupURL, volumeName: "DriveR", syncMode: .sync)
        let policy = BackupSyncPolicy(settleWindow: 0, resumableThresholdBytes: 2 << 20, strideBytes: 2 << 20)

        // --- Part 1: Clean pause -> zero-reread resume ---
        final class StopAt4MB: @unchecked Sendable {
            let lock = NSLock()
            var seen: UInt64 = 0
        }
        let tracker = StopAt4MB()
        let p1 = BackupPlanner.plan(primarySession: session, destination: dest, store: store, policy: policy)
        let r1 = BackupSyncer.execute(
            plan: p1, store: store, audit: nil,
            shouldStop: { tracker.lock.lock(); defer { tracker.lock.unlock() }; return tracker.seen >= (4 << 20) },
            progress: { p in tracker.lock.lock(); tracker.seen = p.bytesDone; tracker.lock.unlock() }
        )
        #expect(r1.interrupted)
        let savedClean = try #require(store.backupPartials(destinationID: dest.id)["Capture/CLIP_TWO_MODE.MOV"])
        #expect(savedClean.cleanFlush == true)
        #expect(savedClean.hashState != nil)
        #expect(savedClean.tailXXH64 != nil)
        #expect(store.backupStrides(destinationID: dest.id, relativePath: "Capture/CLIP_TWO_MODE.MOV").count == 2)

        // Resume cleanly: should use zero-reread path.
        let p2 = BackupPlanner.plan(primarySession: session, destination: dest, store: store, policy: policy)
        let r2 = BackupSyncer.execute(plan: p2, store: store, audit: nil)
        #expect(r2.succeeded)
        #expect(r2.resumedZeroRereadCount == 1)
        #expect(r2.bytesCopied == UInt64(totalSize - (4 << 20)))
        let clipDst = backupURL.appendingPathComponent("Capture/CLIP_TWO_MODE.MOV")
        #expect(try XXHash64.hashFile(clipDst, noCache: false) == expectedHash)

        // --- Part 2: Unclean crash with mid-file bitflip inside stride 1 ---
        try fm.removeItem(at: clipDst)
        tracker.lock.lock(); tracker.seen = 0; tracker.lock.unlock()
        let p3 = BackupPlanner.plan(primarySession: session, destination: dest, store: store, policy: policy)
        let r3 = BackupSyncer.execute(
            plan: p3, store: store, audit: nil,
            shouldStop: { tracker.lock.lock(); defer { tracker.lock.unlock() }; return tracker.seen >= (4 << 20) },
            progress: { p in tracker.lock.lock(); tracker.seen = p.bytesDone; tracker.lock.unlock() }
        )
        #expect(r3.interrupted)

        // Simulate power loss: mark partial as unclean (cleanFlush = false) AND corrupt 1 byte inside stride 1
        // (at 2.5 MB — leaving stride 0 intact and the final 64 KiB tail intact!).
        let partURL = BackupPlanner.partialURL(for: clipDst)
        let fh = try FileHandle(forUpdating: partURL)
        try fh.seek(toOffset: UInt64(2_500_000))
        let origByte = try fh.read(upToCount: 1)!.first!
        try fh.seek(toOffset: UInt64(2_500_000))
        try fh.write(contentsOf: Data([origByte ^ 0xFF]))
        try fh.close()

        var unclean = try #require(store.backupPartials(destinationID: dest.id)["Capture/CLIP_TWO_MODE.MOV"])
        unclean.cleanFlush = false
        unclean.hashState = nil
        store.recordBackupPartial(destinationID: dest.id, unclean)

        // Stride recovery must catch the bitflip in stride 1, keep stride 0 (2 MB), and re-copy the remaining 7 MB!
        let p4 = BackupPlanner.plan(primarySession: session, destination: dest, store: store, policy: policy)
        let r4 = BackupSyncer.execute(plan: p4, store: store, audit: nil)
        #expect(r4.succeeded)
        #expect(r4.strideRecoveredCount == 1)
        #expect(r4.bytesCopied == UInt64(totalSize - (2 << 20)))
        #expect(try XXHash64.hashFile(clipDst, noCache: false) == expectedHash)

        // --- Part 3: Unclean crash at exact stride boundary == file size (pre-rename) ---
        let exactSize = 4 << 20
        var exactBuf = Data(count: exactSize)
        exactBuf.withUnsafeMutableBytes { raw in
            let p = raw.bindMemory(to: UInt8.self)
            for i in 0..<exactSize { p[i] = UInt8((i &* 131 &+ 7) & 0xFF) }
        }
        let exactSrc = primaryURL.appendingPathComponent("Capture/EXACT_STRIDE.MOV")
        try exactBuf.write(to: exactSrc)
        let exactExpected = XXHash64.hash(exactBuf)
        let exactDst = backupURL.appendingPathComponent("Capture/EXACT_STRIDE.MOV")
        let exactPart = BackupPlanner.partialURL(for: exactDst)
        try exactBuf.write(to: exactPart)
        // The engine records which source version its strides describe when a transfer starts.
        let exactMtime = try #require(fm.attributesOfItem(atPath: exactSrc.path)[.modificationDate] as? Date).timeIntervalSince1970
        store.recordBackupPartial(destinationID: dest.id, BackupPartialRecord(
            relativePath: "Capture/EXACT_STRIDE.MOV", sourceSize: UInt64(exactSize), sourceMtime: exactMtime,
            bytesWritten: 0, prefixXXH64: "", cleanFlush: false, hashState: nil, tailXXH64: nil
        ))
        store.recordBackupStride(destinationID: dest.id, BackupStrideRecord(
            relativePath: "Capture/EXACT_STRIDE.MOV",
            strideIndex: 0,
            strideOffset: 0,
            strideLength: 2 << 20,
            xxh64: XXHash64.hash(exactBuf.prefix(2 << 20)).hex16
        ))
        store.recordBackupStride(destinationID: dest.id, BackupStrideRecord(
            relativePath: "Capture/EXACT_STRIDE.MOV",
            strideIndex: 1,
            strideOffset: 2 << 20,
            strideLength: 2 << 20,
            xxh64: XXHash64.hash(exactBuf.suffix(2 << 20)).hex16
        ))
        let p5 = BackupPlanner.plan(primarySession: session, destination: dest, store: store, policy: policy)
        #expect(p5.totalBytesToCopy == 0)
        let r5 = BackupSyncer.execute(plan: p5, store: store, audit: nil)
        #expect(r5.succeeded)
        #expect(r5.strideRecoveredCount == 1)
        #expect(r5.bytesCopied == 0)
        #expect(try XXHash64.hashFile(exactDst, noCache: false) == exactExpected)
    }

    @Test func atomicMetadataDeferredLockingAndPostOrderDirectoryTimestamps() throws {
        let tmp = try TempDir.make()
        let fm = FileManager.default
        let primaryURL = tmp.appendingPathComponent("Primary/ShootMeta", isDirectory: true)
        let backupURL = tmp.appendingPathComponent("Backup/ShootMeta", isDirectory: true)
        let lockedSrc = primaryURL.appendingPathComponent("Output/Sub/locked.txt")
        let lockedDst = backupURL.appendingPathComponent("Output/Sub/locked.txt")
        defer {
            // Clear immutable flags before removing temp directory.
            _ = chflags(lockedSrc.path, 0)
            _ = chflags(lockedDst.path, 0)
            try? fm.removeItem(at: tmp)
        }

        let store = try IndexStore(directory: tmp.appendingPathComponent("Store", isDirectory: true))
        let srcSub = primaryURL.appendingPathComponent("Output/Sub", isDirectory: true)
        try fm.createDirectory(at: srcSub, withIntermediateDirectories: true)
        try fm.createDirectory(at: backupURL, withIntermediateDirectories: true)

        let roSrc = srcSub.appendingPathComponent("readonly.txt")
        try Data("read-only-bytes".utf8).write(to: roSrc)
        try Data("locked-bytes".utf8).write(to: lockedSrc)

        // Add custom xattr on readonly.txt, make it 0o444, and lock locked.txt with UF_IMMUTABLE.
        let tagVal = Array("hero-tag".utf8)
        #expect(setxattr(roSrc.path, "com.parity.test.tag", tagVal, tagVal.count, 0, 0) == 0)
        #expect(chmod(roSrc.path, 0o444) == 0)
        #expect(chflags(lockedSrc.path, UInt32(UF_IMMUTABLE)) == 0)

        // Set a distinct historical mtime on Output/Sub (2 days ago).
        let historical = Date().addingTimeInterval(-2 * 86_400)
        try fm.setAttributes([.modificationDate: historical], ofItemAtPath: srcSub.path)

        let session = SessionRef(url: primaryURL)
        let dest = BackupDestination(primarySessionID: session.id, backupURL: backupURL, volumeName: "DriveM", syncMode: .sync)
        let policy = BackupSyncPolicy(settleWindow: 0)

        let plan = BackupPlanner.plan(primarySession: session, destination: dest, store: store, policy: policy)
        let res = BackupSyncer.execute(plan: plan, store: store, audit: nil)
        #expect(res.succeeded)
        #expect(res.copiedCount == 2)

        // Verify xattr and 0o444 mode preserved on readonly.txt.
        let roDst = backupURL.appendingPathComponent("Output/Sub/readonly.txt")
        var readTag = [UInt8](repeating: 0, count: tagVal.count)
        #expect(getxattr(roDst.path, "com.parity.test.tag", &readTag, readTag.count, 0, 0) == tagVal.count)
        #expect(readTag == tagVal)
        var roSt = stat()
        #expect(lstat(roDst.path, &roSt) == 0)
        #expect((roSt.st_mode & 0o777) == 0o444)

        // Verify UF_IMMUTABLE applied strictly AFTER commit on locked.txt.
        var lockedSt = stat()
        #expect(lstat(lockedDst.path, &lockedSt) == 0)
        #expect((lockedSt.st_flags & UInt32(UF_IMMUTABLE)) != 0)

        // Verify post-order directory mtime restoration preserved Output/Sub's 2-days-ago date.
        let dstSub = backupURL.appendingPathComponent("Output/Sub", isDirectory: true)
        let dstSubMtime = try #require(fm.attributesOfItem(atPath: dstSub.path)[.modificationDate] as? Date)
        #expect(abs(dstSubMtime.timeIntervalSince(historical)) < 2.0)
    }

    @Test func preflightCatchesFAT32CeilingExFATIllegalNamesAndExecutionGateWakesCleanly() throws {
        // 1. VolumeProfile validation for FAT32 4 GiB limit and ExFAT/SMB illegal names.
        let fat32 = BackupVolumeProfile(filesystemType: "msdos", supportsExtendedAttributes: false, isCaseSensitive: false, supportsLargeFiles: false)
        #expect(fat32.validateEntry(relativePath: "Capture/BIG.MOV", size: (4 << 30) + 1) != nil)
        #expect(fat32.validateEntry(relativePath: "Capture/OK.CR3", size: 40 << 20) == nil)
        #expect(fat32.validateEntry(relativePath: "Output/CON.txt", size: 10) != nil)
        #expect(fat32.validateEntry(relativePath: "Output/bad.txt ", size: 10) != nil)
        #expect(fat32.validateEntry(relativePath: "Output/trailing.", size: 10) != nil)

        // 2. Planner surfaces `.incompatiblePaths` upfront when targeting an ExFAT volume with illegal filenames.
        let tmp = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fm = FileManager.default
        let primaryURL = tmp.appendingPathComponent("Primary/ShootExFAT", isDirectory: true)
        let backupURL = tmp.appendingPathComponent("Backup/ShootExFAT", isDirectory: true)
        try fm.createDirectory(at: primaryURL.appendingPathComponent("Output"), withIntermediateDirectories: true)
        try fm.createDirectory(at: backupURL, withIntermediateDirectories: true)
        try Data("hi".utf8).write(to: primaryURL.appendingPathComponent("Output/note?.txt"))

        let session = SessionRef(url: primaryURL)
        let dest = BackupDestination(primarySessionID: session.id, backupURL: backupURL, volumeName: "ExFATDrive", syncMode: .sync)
        let exfat = BackupVolumeProfile(filesystemType: "exfat", supportsExtendedAttributes: false, isCaseSensitive: false, supportsLargeFiles: true)
        let plan = BackupPlanner.plan(
            primarySession: session, destination: dest, store: nil,
            policy: BackupSyncPolicy(settleWindow: 0),
            destinationProfileOverride: exfat
        )
        if case .incompatiblePaths(let list) = plan.preflightIssue {
            #expect(list.count == 1)
        } else {
            Issue.record("Expected incompatiblePaths preflight issue, got \(String(describing: plan.preflightIssue))")
        }

        // 3. ExecutionGate: zero-polling pause with idle descriptor release + instant cancel wakeup.
        let gate = ExecutionGate()
        gate.pause()
        final class FlagBox: @unchecked Sendable {
            let lock = NSLock()
            var released = false
            var resumed = false
        }
        let box = FlagBox()
        let releaseSem = DispatchSemaphore(value: 0)
        let doneSem = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            let ok = gate.waitIfPaused(idleReleaseDelay: 0.05) {
                box.lock.lock(); box.released = true; box.lock.unlock()
                releaseSem.signal()
            }
            box.lock.lock(); box.resumed = ok; box.lock.unlock()
            doneSem.signal()
        }
        #expect(releaseSem.wait(timeout: .now() + 5) == .success)
        gate.resume()
        #expect(doneSem.wait(timeout: .now() + 5) == .success)
        #expect(box.released == true)
        #expect(box.resumed == true)

        let cancelStart = Date()
        Thread.detachNewThread {
            Thread.sleep(forTimeInterval: 0.05)
            gate.cancel()
        }
        let sleptFull = gate.sleepInterruptible(5.0)
        #expect(sleptFull == false)
        #expect(Date().timeIntervalSince(cancelStart) < 2.0)
    }

    @Test func ioTuningMatrixAlignedSlabPoolAndThroughputEstimator() {
        // 1. Topology matrix: SSD vs rotational HDD vs SMB network share.
        let ssd = BackupVolumeProfile(filesystemType: "apfs", isLocal: true, wholeDiskID: "disk4", isRotational: false)
        let ssdTuning = ssd.tuningProfile(sourceWholeDiskID: "disk3")
        #expect(ssdTuning.slabBytes == 8 << 20)
        #expect(ssdTuning.largeFileUncached == true)
        #expect(ssdTuning.usePreallocate == true)
        #expect(ssdTuning.smallFileWorkers == 6)
        #expect(ssdTuning.pipelineVerification == true)

        let sameDiskSSDTuning = ssd.tuningProfile(sourceWholeDiskID: "disk4")
        #expect(sameDiskSSDTuning.pipelineVerification == false)

        let hdd = BackupVolumeProfile(filesystemType: "hfs", isLocal: true, wholeDiskID: "disk5", isRotational: true)
        let hddTuning = hdd.tuningProfile(sourceWholeDiskID: "disk3")
        #expect(hddTuning.slabBytes == 16 << 20)
        #expect(hddTuning.smallFileWorkers == 1)
        #expect(hddTuning.pipelineVerification == false)

        let smb = BackupVolumeProfile(filesystemType: "smbfs", isLocal: false)
        let smbTuning = smb.tuningProfile(sourceWholeDiskID: "disk3")
        #expect(smbTuning.largeFileUncached == false)
        #expect(smbTuning.usePreallocate == false)
        #expect(smbTuning.smallFileWorkers == 3)

        // 2. AlignedSlabPool: 16 KiB alignment + refcounted recycle.
        let pool = AlignedSlabPool(slabBytes: 64 << 10, slabCount: 2)
        defer { pool.close() }
        let s1 = try! #require(pool.acquire(initialRefCount: 2))
        let s2 = try! #require(pool.acquire(initialRefCount: 1))
        #expect(UInt(bitPattern: s1.pointer) % 16_384 == 0)
        #expect(UInt(bitPattern: s2.pointer) % 16_384 == 0)
        s1.release() // refcount 1 -> still held
        s1.release() // refcount 0 -> recycled
        let s3 = try! #require(pool.acquire(initialRefCount: 1))
        #expect(s3.pointer == s1.pointer)
        s2.release()
        s3.release()

        // 3. ThroughputEstimator computes positive EWMA rate & ETA.
        final class SnapBox: @unchecked Sendable {
            let lock = NSLock()
            var snapshots: [BackupSyncProgress] = []
        }
        let box = SnapBox()
        let est = ThroughputEstimator(destinationID: "d", volumeName: "V", filesTotal: 2, bytesTotal: 20 << 20) { snap in
            box.lock.lock(); box.snapshots.append(snap); box.lock.unlock()
        }
        let start = Date() + 1
        est.tick(now: start)
        est.addBytes(10 << 20)
        est.tick(now: start + 1)
        est.tick(now: start + 5)
        est.stop(emitFinal: false)
        box.lock.lock()
        let last = box.snapshots.last
        box.lock.unlock()
        #expect((last?.bytesPerSecond ?? 0) > 0)
        #expect((last?.estimatedSecondsRemaining ?? 0) > 0)
    }

    @Test func timeLeftWaitsForASteadyRateThenChangesEveryTenSeconds() throws {
        final class Box: @unchecked Sendable { var left: Double?; var speed: Double? }
        let box = Box()
        let est = ThroughputEstimator(destinationID: "d", volumeName: "V", filesTotal: 1, bytesTotal: 100_000_000_000) {
            box.left = $0.estimatedSecondsRemaining; box.speed = $0.bytesPerSecond
        }
        // Speed swings between 200 and 600 MB/s every second.
        let start = Date() + 1
        var shown: [(at: Double, left: Double?)] = [], speeds = Set<Int>()
        for i in 1...600 {
            est.addBytes((i / 10) % 2 == 0 ? 20_000_000 : 60_000_000)
            est.tick(now: start + Double(i) / 10)
            if shown.isEmpty || shown.last?.left != box.left { shown.append((Double(i) / 10, box.left)) }
            speeds.insert(Int((box.speed ?? 0) / 1_000_000))
        }
        #expect(shown.first?.left == nil)
        let updates = shown.dropFirst()
        #expect(updates.count == 6)
        #expect((updates.first?.at ?? 0) >= 3)
        #expect(zip(updates, updates.dropFirst()).allSatisfy { $1.at - $0.at >= 9.9 })
        #expect(zip(updates, updates.dropFirst()).allSatisfy { ($1.left ?? 0) < ($0.left ?? 0) })
        // The speed itself stays live.
        #expect((speeds.min() ?? 0) < 250 && (speeds.max() ?? 0) > 550)

        est.addBytes(100_000_000_000)
        est.tick(now: start + 60.1)
        #expect(box.left == nil)
    }

    @Test func aSessionCopiedToADriveIsNoticedButOrdinaryChangesAreNot() {
        let session = SessionRef(url: URL(fileURLWithPath: "/Users/x/Pictures/Shoot A"))
        let existing = [BackupDestination(primarySessionID: session.id, backupURL: URL(fileURLWithPath: "/Volumes/Old/Shoot A"), volumeName: "Old")]
        func noticed(_ path: String, _ kind: FileChange.Kind = .structural) -> Bool {
            BackupDiscovery.mayRevealBackup(FileChange(path: path, isDirectory: false, kind: kind), of: [session], existing: existing)
        }
        #expect(noticed("/Volumes/New/Shoot A"))
        #expect(noticed("/Volumes/New/Jobs/shoot a/Shoot A.cosessiondb"))
        #expect(noticed("/Volumes/New/Copy of job/Shoot A.cosessiondb"))
        #expect(!noticed("/Volumes/New/Shoot A/Capture/IMG_0001.CR3"))
        #expect(!noticed("/Volumes/New/Shoot A/Shoot A.cosessiondb", .contentModified))
        #expect(!noticed("/Volumes/New/Shoot B/Shoot B.cosessiondb"))
        #expect(!noticed("/Volumes/New/.Trashes/501/Shoot A"))
        // The session itself, and a backup that's already set up.
        #expect(!noticed("/Users/x/Pictures/Shoot A/Shoot A.cosessiondb"))
        #expect(!noticed("/Volumes/Old/Shoot A/Shoot A.cosessiondb"))
    }

    /// macOS sometimes reports 0 bytes "for important usage" on a drive with space; that must not refuse a backup.
    @Test func freeSpaceIgnoresAMistakenZeroButAFullDriveIsStillFull() {
        #expect(BackupVolumeCheck.availableCapacity(important: 0, plain: 500) == 500)
        #expect(BackupVolumeCheck.availableCapacity(important: 900, plain: 500) == 900)
        #expect(BackupVolumeCheck.availableCapacity(important: nil, plain: 500) == 500)
        #expect(BackupVolumeCheck.availableCapacity(important: 0, plain: 0) == 0)
        #expect(BackupVolumeCheck.availableCapacity(important: nil, plain: nil) == nil)
    }

    @Test func smallFileBatchPoolSingleReadMultiDriveFanoutAndOptionalCoWClone() throws {
        let tmp = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fm = FileManager.default

        let primaryURL = tmp.appendingPathComponent("Primary/ShootFanout", isDirectory: true)
        let backupA = tmp.appendingPathComponent("BackupA/ShootFanout", isDirectory: true)
        let backupB = tmp.appendingPathComponent("BackupB/ShootFanout", isDirectory: true)
        let backupClone = tmp.appendingPathComponent("BackupClone/ShootFanout", isDirectory: true)
        let store = try IndexStore(directory: tmp.appendingPathComponent("Store", isDirectory: true))

        let settingsDir = primaryURL.appendingPathComponent("Capture/CaptureOne/Settings160", isDirectory: true)
        try fm.createDirectory(at: settingsDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: backupA, withIntermediateDirectories: true)
        try fm.createDirectory(at: backupB, withIntermediateDirectories: true)
        try fm.createDirectory(at: backupClone, withIntermediateDirectories: true)

        // 80 small `.cos` sidecars (exceeds 64-file batch size) + 2 large CR3s (>= 2 MiB) for single-read fan-out.
        for i in 0..<80 {
            try Data("<cos id=\(i)>rating=\(i % 5)</cos>".utf8)
                .write(to: settingsDir.appendingPathComponent("IMG_\(String(format: "%04d", i)).CR3.cos"))
        }
        let cr3A = SyntheticCR3.make(.init(dateTimeOriginal: "2026:03:05 14:00:01", fileNumber: 1000101, payloadSize: 3 << 20, seed: 101))
        let cr3B = SyntheticCR3.make(.init(dateTimeOriginal: "2026:03:05 14:00:02", fileNumber: 1000102, payloadSize: 4 << 20, seed: 102))
        let srcA = primaryURL.appendingPathComponent("Capture/IMG_0101.CR3")
        let srcB = primaryURL.appendingPathComponent("Capture/IMG_0102.CR3")
        try cr3A.write(to: srcA)
        try cr3B.write(to: srcB)
        let hashA = try XXHash64.hashFile(srcA, noCache: false)
        let hashB = try XXHash64.hashFile(srcB, noCache: false)

        let session = SessionRef(url: primaryURL)
        let destA = BackupDestination(primarySessionID: session.id, backupURL: backupA, volumeName: "DriveA", syncMode: .sync)
        let destB = BackupDestination(primarySessionID: session.id, backupURL: backupB, volumeName: "DriveB", syncMode: .sync)
        let policy = BackupSyncPolicy(settleWindow: 0)

        let planA = BackupPlanner.plan(primarySession: session, destination: destA, store: store, policy: policy)
        let planB = BackupPlanner.plan(primarySession: session, destination: destB, store: store, policy: policy)

        let results = BackupSyncer.executeFanout(plans: [planA, planB], store: store, audit: nil)
        #expect(results.count == 2)
        for r in results {
            #expect(r.succeeded)
            #expect(r.copiedCount == 82)
            #expect(r.fanoutSharedCount == 2)
        }

        // Verify both destinations hold exact byte-for-byte copies of CR3s and all 80 small `.cos` sidecars.
        for root in [backupA, backupB] {
            #expect(try XXHash64.hashFile(root.appendingPathComponent("Capture/IMG_0101.CR3"), noCache: false) == hashA)
            #expect(try XXHash64.hashFile(root.appendingPathComponent("Capture/IMG_0102.CR3"), noCache: false) == hashB)
            #expect(try String(contentsOf: root.appendingPathComponent("Capture/CaptureOne/Settings160/IMG_0079.CR3.cos"), encoding: .utf8) == "<cos id=79>rating=4</cos>")
        }

        // Optional same-volume APFS CoW clone path.
        let destClone = BackupDestination(primarySessionID: session.id, backupURL: backupClone, volumeName: "CloneDrive", syncMode: .sync)
        let clonePolicy = BackupSyncPolicy(settleWindow: 0, allowSameVolumeClone: true)
        let clonePlan = BackupPlanner.plan(primarySession: session, destination: destClone, store: store, policy: clonePolicy)
        let cloneRes = BackupSyncer.execute(plan: clonePlan, store: store, audit: nil)
        #expect(cloneRes.succeeded)
        #expect(cloneRes.copiedCount == 82)
        if clonePlan.volumeProfile.supportsClone && clonePlan.sourceProfile.deviceID == clonePlan.volumeProfile.deviceID {
            #expect(cloneRes.clonedCount == 82)
        }
        #expect(try XXHash64.hashFile(backupClone.appendingPathComponent("Capture/IMG_0101.CR3"), noCache: false) == hashA)
    }
}
