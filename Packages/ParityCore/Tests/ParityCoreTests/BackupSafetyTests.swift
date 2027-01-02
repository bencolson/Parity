import Foundation
import SQLite3
import Testing
@testable import ParityCore

/// Regression tests for copy-engine failure modes: resuming onto a changed source, skipped primaries
/// stripping their backups, truncated copies, staged renames, session-database corruption, and
/// third-party folder handling.
@Suite("Backup Safety")
struct BackupSafetyTests {

    private struct Fixture {
        let tmp: URL
        let primary: URL
        let backup: URL
        let store: IndexStore
        let session: SessionRef
        let dest: BackupDestination
    }

    private func makeFixture(_ name: String, volume: String = "DriveS") throws -> Fixture {
        let tmp = try TempDir.make()
        let primary = tmp.appendingPathComponent("Primary/\(name)", isDirectory: true)
        let backup = tmp.appendingPathComponent("Backup/\(name)", isDirectory: true)
        try FileManager.default.createDirectory(at: primary.appendingPathComponent("Capture"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true)
        let store = try IndexStore(directory: tmp.appendingPathComponent("Store", isDirectory: true))
        let session = SessionRef(url: primary)
        let dest = BackupDestination(primarySessionID: session.id, backupURL: backup, volumeName: volume, syncMode: .sync)
        return Fixture(tmp: tmp, primary: primary, backup: backup, store: store, session: session, dest: dest)
    }

    /// Files moved within the session between planning and copying: named plainly, logged, and copied next time.
    @Test func fileMovedDuringABackupIsExplainedAndCopiedNextTime() throws {
        let f = try makeFixture("ShootMoved")
        defer { try? FileManager.default.removeItem(at: f.tmp) }
        let fm = FileManager.default
        try fm.createDirectory(at: f.primary.appendingPathComponent("Output"), withIntermediateDirectories: true)
        let files = [("Output/BIG.psd", 5 << 20), ("Output/small.jpg", 20_000)]
        for (rel, size) in files {
            let url = f.primary.appendingPathComponent(rel)
            try pseudoRandom(size, seed: 7).write(to: url)
            try setMtime(url, Date().addingTimeInterval(-600))
        }
        let policy = BackupSyncPolicy(settleWindow: 0)
        let plan = BackupPlanner.plan(primarySession: f.session, destination: f.dest, store: f.store, policy: policy)
        for (rel, _) in files {
            try fm.moveItem(at: f.primary.appendingPathComponent(rel), to: f.primary.appendingPathComponent((rel as NSString).lastPathComponent))
        }

        let logs = f.tmp.appendingPathComponent("Audit", isDirectory: true)
        try fm.createDirectory(at: logs, withIntermediateDirectories: true)
        let r = BackupSyncer.execute(plan: plan, store: f.store, audit: AuditLog(directory: logs))
        let issues = r.errors.map { BackupIssue(volumeName: "D", error: $0) }.sorted { ($0.file ?? "") < ($1.file ?? "") }
        #expect(issues.map(\.file) == ["BIG.psd", "small.jpg"])
        #expect(issues.allSatisfy { $0.folder == "Output" && $0.reason.hasPrefix("Moved, renamed or deleted in the session") })
        let log = try String(contentsOf: logs.appendingPathComponent("audit.jsonl"), encoding: .utf8)
        #expect(log.components(separatedBy: "\"backup-error\"").count == 3)

        let next = BackupPlanner.plan(primarySession: f.session, destination: f.dest, store: f.store, policy: policy)
        let r2 = BackupSyncer.execute(plan: next, store: f.store, audit: nil)
        #expect(r2.succeeded && r2.copiedCount == 2)
        #expect(fm.fileExists(atPath: f.backup.appendingPathComponent("BIG.psd").path))
    }

    @Test func backupErrorsAreSplitForDisplay() {
        let a = BackupIssue(volumeName: "D", error: "Output/PSDs/A - 01.psd: Open A - 01.psd: Permission denied")
        #expect(a.file == "A - 01.psd" && a.folder == "Output/PSDs" && a.reason == "Open A - 01.psd: Permission denied")
        let top = BackupIssue(volumeName: "D", error: "A.psd: No space left on device")
        #expect(top.file == "A.psd" && top.folder == nil)
        let general = BackupIssue(volumeName: "D", error: "Create backup folder: Permission denied")
        #expect(general.file == nil && general.reason == "Create backup folder: Permission denied")
        #expect(BackupIssue(volumeName: "D", error: "Something else").reason == "Something else")
        #expect(BackupIssue.text([a, general]) == "D: Output/PSDs/A - 01.psd\n  Open A - 01.psd: Permission denied\nD: Create backup folder: Permission denied")
    }

    private func pseudoRandom(_ count: Int, seed: UInt64) -> Data {
        var bytes = Data(count: count)
        bytes.withUnsafeMutableBytes { ptr in
            let words = ptr.bindMemory(to: UInt64.self)
            var rng = seed
            for i in 0..<words.count {
                rng = rng &* 6364136223846793005 &+ 1442695040888963407
                words[i] = rng
            }
        }
        return bytes
    }

    private func setMtime(_ url: URL, _ date: Date) throws {
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }

    // MARK: 1. Crash recovery must not resume onto a changed source

    @Test func strideRecoveryRefusesPartialFromAnEarlierVersionOfTheSource() throws {
        let f = try makeFixture("ShootStride")
        defer { try? FileManager.default.removeItem(at: f.tmp) }
        let rel = "Capture/EXPORT.TIF"
        let src = f.primary.appendingPathComponent(rel)
        let size = 6 << 20
        try pseudoRandom(size, seed: 0xA1).write(to: src)
        try setMtime(src, Date().addingTimeInterval(-600))

        let policy = BackupSyncPolicy(settleWindow: 0, resumableThresholdBytes: 2 << 20, strideBytes: 2 << 20)
        final class Seen: @unchecked Sendable { let lock = NSLock(); var bytes: UInt64 = 0 }
        let seen = Seen()
        let r1 = BackupSyncer.execute(
            plan: BackupPlanner.plan(primarySession: f.session, destination: f.dest, store: f.store, policy: policy),
            store: f.store, audit: nil,
            shouldStop: { seen.lock.lock(); defer { seen.lock.unlock() }; return seen.bytes >= (4 << 20) },
            progress: { p in seen.lock.lock(); seen.bytes = p.bytesDone; seen.lock.unlock() }
        )
        #expect(r1.interrupted)
        #expect(!f.store.backupStrides(destinationID: f.dest.id, relativePath: rel).isEmpty)

        // Simulate a power loss (unclean checkpoint), then the user re-exports the file under the same
        // name and size. The old partial's strides still verify against the old bytes on disk.
        var unclean = try #require(f.store.backupPartials(destinationID: f.dest.id)[rel])
        unclean.cleanFlush = false
        unclean.hashState = nil
        f.store.recordBackupPartial(destinationID: f.dest.id, unclean)
        let newContent = pseudoRandom(size, seed: 0xB2)
        try newContent.write(to: src)
        try setMtime(src, Date().addingTimeInterval(-120))

        let p2 = BackupPlanner.plan(primarySession: f.session, destination: f.dest, store: f.store, policy: policy)
        #expect(p2.copies.first?.bytesRemaining == UInt64(size))
        let r2 = BackupSyncer.execute(plan: p2, store: f.store, audit: nil)
        #expect(r2.succeeded)
        #expect(r2.strideRecoveredCount == 0)
        #expect(r2.resumedZeroRereadCount == 0)
        let dst = f.backup.appendingPathComponent(rel)
        #expect(try XXHash64.hashFile(dst, noCache: false) == XXHash64.hash(newContent))
    }

    @Test func executorRefusesToResumeWhenTheSourceChangesAfterPlanning() throws {
        let f = try makeFixture("ShootStrideLate")
        defer { try? FileManager.default.removeItem(at: f.tmp) }
        let rel = "Capture/EXPORT.TIF"
        let src = f.primary.appendingPathComponent(rel)
        let size = 6 << 20
        try pseudoRandom(size, seed: 0xD4).write(to: src)
        try setMtime(src, Date().addingTimeInterval(-600))

        let policy = BackupSyncPolicy(settleWindow: 0, resumableThresholdBytes: 2 << 20, strideBytes: 2 << 20)
        final class Seen: @unchecked Sendable { let lock = NSLock(); var bytes: UInt64 = 0 }
        let seen = Seen()
        let r1 = BackupSyncer.execute(
            plan: BackupPlanner.plan(primarySession: f.session, destination: f.dest, store: f.store, policy: policy),
            store: f.store, audit: nil,
            shouldStop: { seen.lock.lock(); defer { seen.lock.unlock() }; return seen.bytes >= (4 << 20) },
            progress: { p in seen.lock.lock(); seen.bytes = p.bytesDone; seen.lock.unlock() }
        )
        #expect(r1.interrupted)
        var unclean = try #require(f.store.backupPartials(destinationID: f.dest.id)[rel])
        unclean.cleanFlush = false
        unclean.hashState = nil
        f.store.recordBackupPartial(destinationID: f.dest.id, unclean)

        // Planned while the partial still matches the source…
        let p2 = BackupPlanner.plan(primarySession: f.session, destination: f.dest, store: f.store, policy: policy)
        #expect(p2.copies.first.map { $0.bytesRemaining < UInt64(size) } == true)
        // …then the file is re-exported (same name, same size) before the copy starts.
        let newContent = pseudoRandom(size, seed: 0xE5)
        try newContent.write(to: src)
        try setMtime(src, Date().addingTimeInterval(-60))

        let r2 = BackupSyncer.execute(plan: p2, store: f.store, audit: nil)
        #expect(r2.strideRecoveredCount == 0)
        let dst = f.backup.appendingPathComponent(rel)
        #expect(try XXHash64.hashFile(dst, noCache: false) == XXHash64.hash(newContent))
        // The backup carries the mtime of the bytes it holds, not the planner's stale one.
        let dstMtime = try #require(FileManager.default.attributesOfItem(atPath: dst.path)[.modificationDate] as? Date)
        let srcMtime = try #require(FileManager.default.attributesOfItem(atPath: src.path)[.modificationDate] as? Date)
        #expect(abs(dstMtime.timeIntervalSince(srcMtime)) < 1)
    }

    @Test func freshResumableTransferClearsStridesFromEarlierAttempts() throws {
        let f = try makeFixture("ShootFresh")
        defer { try? FileManager.default.removeItem(at: f.tmp) }
        let rel = "Capture/CLIP.MOV"
        let src = f.primary.appendingPathComponent(rel)
        let content = pseudoRandom(5 << 20, seed: 0xC3)
        try content.write(to: src)
        try setMtime(src, Date().addingTimeInterval(-600))

        // Leftover stride from some earlier, unrelated attempt with no partial file on disk.
        f.store.recordBackupStride(destinationID: f.dest.id, BackupStrideRecord(
            relativePath: rel, strideIndex: 7, strideOffset: 14 << 20, strideLength: 2 << 20, xxh64: "deadbeefdeadbeef"
        ))
        let policy = BackupSyncPolicy(settleWindow: 0, resumableThresholdBytes: 2 << 20, strideBytes: 2 << 20)
        let r = BackupSyncer.execute(
            plan: BackupPlanner.plan(primarySession: f.session, destination: f.dest, store: f.store, policy: policy),
            store: f.store, audit: nil
        )
        #expect(r.succeeded)
        #expect(f.store.backupStrides(destinationID: f.dest.id, relativePath: rel).isEmpty)
        #expect(try XXHash64.hashFile(f.backup.appendingPathComponent(rel), noCache: false) == XXHash64.hash(content))
    }

    // MARK: 2. Skipped primary files keep their backup copies

    @Test func damagedSettlingAndFutureDatedPrimariesNeverStripTheBackup() throws {
        let f = try makeFixture("ShootSkip")
        defer { try? FileManager.default.removeItem(at: f.tmp) }
        let fm = FileManager.default
        let old = Date().addingTimeInterval(-600)

        let cr3 = SyntheticCR3.make(.init(dateTimeOriginal: "2026:04:01 09:00:00", fileNumber: 1000301, payloadSize: 64 << 10, seed: 301))
        let cr3URL = f.primary.appendingPathComponent("Capture/IMG_0301.CR3")
        try cr3.write(to: cr3URL)
        try setMtime(cr3URL, old)
        let cos = f.primary.appendingPathComponent("Capture/IMG_0301.CR3.cos")
        try Data("rating=3".utf8).write(to: cos)
        try setMtime(cos, old)

        // Deletion mode: a wrongly-orphaned backup file would be destroyed, not archived.
        let policy = BackupSyncPolicy(archiveRemovedFiles: false, settleWindow: 20)
        let r1 = BackupSyncer.execute(
            plan: BackupPlanner.plan(primarySession: f.session, destination: f.dest, store: f.store, policy: policy),
            store: f.store, audit: nil
        )
        #expect(r1.succeeded && r1.copiedCount == 2)

        // Primary CR3 gets truncated (damaged); sidecar is being rewritten right now (settling).
        try cr3.prefix(cr3.count / 2).write(to: cr3URL)
        try setMtime(cr3URL, old)
        try Data("rating=4".utf8).write(to: cos)

        let p2 = BackupPlanner.plan(primarySession: f.session, destination: f.dest, store: f.store, policy: policy)
        #expect(Set(p2.skipped.map(\.reason)) == [.damagedCR3, .settling])
        #expect(p2.archives.isEmpty)
        let r2 = BackupSyncer.execute(plan: p2, store: f.store, audit: nil)
        #expect(r2.succeeded && r2.deletedCount == 0)
        #expect(try Data(contentsOf: f.backup.appendingPathComponent("Capture/IMG_0301.CR3")) == cr3)
        #expect(fm.fileExists(atPath: f.backup.appendingPathComponent("Capture/IMG_0301.CR3.cos").path))

        // A file dated a day in the future (wrong camera clock) is not "being written": back it up.
        let future = f.primary.appendingPathComponent("Capture/FUTURE.txt")
        try Data("from the future".utf8).write(to: future)
        try setMtime(future, Date().addingTimeInterval(86_400))
        let p3 = BackupPlanner.plan(primarySession: f.session, destination: f.dest, store: f.store, policy: policy)
        #expect(p3.copies.contains { $0.relativePath == "Capture/FUTURE.txt" })
        #expect(!p3.skipped.contains { $0.relativePath == "Capture/FUTURE.txt" })
    }

    // MARK: 4. Source-side and destination I/O errors vs disconnects

    @Test func sourceReadErrorsAreNeverClassifiedAsBackupDisconnects() {
        // Hard disconnect errnos are always disconnects; EIO alone is not (a mounted drive
        // with a bad block must be verified via volume responsiveness rather than assumed gone).
        #expect(BackupIOErrors.isVolumeDisconnect(ParityError.io("Write x", ENXIO)))
        #expect(BackupIOErrors.isVolumeDisconnect(ParityError.io("Write x", ENODEV)))
        #expect(!BackupIOErrors.isVolumeDisconnect(ParityError.io("Write x", EIO)))
        #expect(BackupIOErrors.isIOError(ParityError.io("Write x", EIO)))
        #expect(!BackupIOErrors.isIOError(ParityError.sourceIO("Read x", EIO)))
        #expect(!BackupIOErrors.isVolumeDisconnect(ParityError.sourceIO("Read x", EIO)))
        #expect(BackupIOErrors.isTransient(ParityError.sourceIO("Read x", ETIMEDOUT)))
        #expect(BackupSyncer.asSourceError(ParityError.io("Read x", EIO)) as? ParityError == .sourceIO("Read x", EIO))
    }

    @Test func singleDestinationEIOOnMountedDriveCopiesRemainingFiles() throws {
        let f = try makeFixture("ShootSingleEIO")
        defer { try? FileManager.default.removeItem(at: f.tmp) }
        let old = Date().addingTimeInterval(-600)
        for i in 0..<6 {
            let u = f.primary.appendingPathComponent("Capture/frame_\(i).txt")
            try Data("frame \(i) payload".utf8).write(to: u)
            try setMtime(u, old)
        }

        let plan = BackupPlanner.plan(
            primarySession: f.session,
            destination: f.dest,
            store: f.store,
            policy: BackupSyncPolicy(settleWindow: 0)
        )
        #expect(plan.copies.count == 6)

        // Inject EIO on exactly one file while the backup volume remains mounted and responsive.
        let r = BackupSyncer.run(
            plan: plan,
            store: f.store,
            audit: nil,
            injectDestinationError: { rel in
                rel == "Capture/frame_2.txt" ? ParityError.io("Write frame_2.txt", EIO) : nil
            }
        )
        #expect(!r.disconnected)
        #expect(!r.driveFailing)
        #expect(r.copiedCount == 5)
        #expect(r.errors.count == 1)
        #expect(r.errors[0].contains("Capture/frame_2.txt"))
        for i in 0..<6 where i != 2 {
            #expect(FileManager.default.fileExists(atPath: f.backup.appendingPathComponent("Capture/frame_\(i).txt").path))
        }
    }

    @Test func destinationEIOWhenBackupFolderDisappearsStopsAsDisconnected() throws {
        let f = try makeFixture("ShootDisappearedEIO")
        defer { try? FileManager.default.removeItem(at: f.tmp) }
        let old = Date().addingTimeInterval(-600)
        for i in 0..<5 {
            let u = f.primary.appendingPathComponent("Capture/frame_\(i).txt")
            try Data("frame \(i) payload".utf8).write(to: u)
            try setMtime(u, old)
        }

        let plan = BackupPlanner.plan(
            primarySession: f.session,
            destination: f.dest,
            store: f.store,
            policy: BackupSyncPolicy(settleWindow: 0)
        )

        // Simulate the backup drive vanishing right when the first write hits EIO.
        let r = BackupSyncer.run(
            plan: plan,
            store: f.store,
            audit: nil,
            injectDestinationError: { rel in
                try? FileManager.default.removeItem(at: f.backup)
                return ParityError.io("Write \(rel)", EIO)
            }
        )
        #expect(r.disconnected)
        #expect(!r.driveFailing)
        #expect(r.copiedCount == 0)
    }

    @Test func repeatedConsecutiveEIOsStopEarlyWithFailingDriveWarning() throws {
        let f = try makeFixture("ShootRepeatedEIO")
        defer { try? FileManager.default.removeItem(at: f.tmp) }
        let old = Date().addingTimeInterval(-600)
        for i in 0..<20 {
            let u = f.primary.appendingPathComponent("Capture/frame_\(String(format: "%02d", i)).txt")
            try Data("frame \(i) payload".utf8).write(to: u)
            try setMtime(u, old)
        }

        var policy = BackupSyncPolicy(settleWindow: 0)
        policy.tuning = IoTuningOverrides(smallFileWorkers: 1)
        let plan = BackupPlanner.plan(
            primarySession: f.session,
            destination: f.dest,
            store: f.store,
            policy: policy
        )

        // Every file hits EIO while the drive remains mounted; the run should trip after
        // ConsecutiveIOErrorTracker.defaultLimit (5) errors rather than hammering all 20 files.
        let r = BackupSyncer.run(
            plan: plan,
            store: f.store,
            audit: nil,
            injectDestinationError: { rel in
                ParityError.io("Write \(rel)", EIO)
            }
        )
        #expect(!r.disconnected)
        #expect(r.driveFailing)
        #expect(!r.succeeded)
        #expect(r.copiedCount == 0)
        let fileErrors = r.errors.filter { $0.hasPrefix("Capture/") }
        #expect(fileErrors.count == ConsecutiveIOErrorTracker.defaultLimit)
        #expect(r.errors.contains { $0.contains("may be failing") })
    }

    @Test func consecutiveIOErrorTrackerResetsOnSuccess() {
        let tracker = ConsecutiveIOErrorTracker(limit: 5)
        let eio = ParityError.io("Write x", EIO)
        let sourceEio = ParityError.sourceIO("Read x", EIO)

        for _ in 0..<4 {
            #expect(!tracker.recordFailure(eio))
        }
        // Source-side EIO doesn't advance the destination failure streak.
        #expect(!tracker.recordFailure(sourceEio))
        #expect(!tracker.tripped)

        // A single successful destination write resets the streak.
        tracker.recordSuccess()
        for _ in 0..<4 {
            #expect(!tracker.recordFailure(eio))
        }
        #expect(!tracker.tripped)
        #expect(tracker.recordFailure(eio))
        #expect(tracker.tripped)
    }

    @Test func unreadablePrimaryFileFailsAloneWhileTheRestBackUp() throws {
        let f = try makeFixture("ShootUnreadable")
        defer { try? FileManager.default.removeItem(at: f.tmp) }
        let old = Date().addingTimeInterval(-600)
        for i in 0..<5 {
            let u = f.primary.appendingPathComponent("Capture/note\(i).txt")
            try Data("note \(i)".utf8).write(to: u)
            try setMtime(u, old)
        }
        let locked = f.primary.appendingPathComponent("Capture/note2.txt")
        chmod(locked.path, 0)
        defer { chmod(locked.path, 0o644) }

        let r = BackupSyncer.execute(
            plan: BackupPlanner.plan(primarySession: f.session, destination: f.dest, store: f.store, policy: BackupSyncPolicy(settleWindow: 0)),
            store: f.store, audit: nil
        )
        #expect(!r.disconnected)
        #expect(r.copiedCount == 4)
        #expect(r.errors.count == 1)
    }

    // MARK: 5. Read-back verification evicts the staged file first

    @Test func evictFromCacheSucceedsOnAFreshlyWrittenFile() throws {
        let tmp = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let url = tmp.appendingPathComponent("blob")
        try pseudoRandom(1 << 20, seed: 9).write(to: url)
        let fd = open(url.path, O_RDONLY)
        #expect(fd >= 0)
        defer { close(fd) }
        try PosixIOHints.flushDescriptor(fd, strict: false)
        #expect(PosixIOHints.evictFromCache(fd: fd, size: 1 << 20))
        #expect(PosixIOHints.evictFromCache(fd: fd, size: 0))
    }

    // MARK: 6. Staged renames are recovered, never deleted

    @Test func leftoverStagedRenameIsMovedBackOrArchivedNotDeleted() throws {
        let f = try makeFixture("ShootStaged")
        defer { try? FileManager.default.removeItem(at: f.tmp) }
        let fm = FileManager.default
        let old = Date().addingTimeInterval(-600)

        #expect(BackupExclusions.stagedMoveOriginalName(".A_0001.CR3.1a2b3c4d.parity-stage") == "A_0001.CR3")
        #expect(BackupExclusions.stagedMoveOriginalName(".notes.txt.1a2b3c4d.parity-stage") == "notes.txt")
        #expect(BackupExclusions.stagedMoveOriginalName("notes.txt") == nil)

        // Primary has B.txt; the backup only holds it staged aside from an interrupted rename pass.
        let content = Data(repeating: 0x5A, count: 200_000)
        let srcB = f.primary.appendingPathComponent("Capture/B.txt")
        try content.write(to: srcB)
        try setMtime(srcB, old)
        let stagedB = f.backup.appendingPathComponent("Capture/.B.txt.0badf00d.parity-stage")
        try fm.createDirectory(at: stagedB.deletingLastPathComponent(), withIntermediateDirectories: true)
        try content.write(to: stagedB)
        // A staged file the primary no longer has at all.
        let stagedGone = f.backup.appendingPathComponent("Capture/.GONE.txt.0badf00d.parity-stage")
        try Data("only copy".utf8).write(to: stagedGone)

        let policy = BackupSyncPolicy(archiveRemovedFiles: true, settleWindow: 0)
        let plan = BackupPlanner.plan(primarySession: f.session, destination: f.dest, store: f.store, policy: policy)
        #expect(plan.staleTempFiles.isEmpty)
        #expect(plan.copies.isEmpty)
        #expect(plan.moves.count == 1 && plan.moves.first?.toRelativePath == "Capture/B.txt")
        #expect(plan.archives.map(\.archiveRelativePath) == ["Capture/GONE.txt"])

        let r = BackupSyncer.execute(plan: plan, store: f.store, audit: nil)
        #expect(r.succeeded)
        #expect(try Data(contentsOf: f.backup.appendingPathComponent("Capture/B.txt")) == content)
        let archive = try #require(r.archiveFolderURL)
        #expect(try String(contentsOf: archive.appendingPathComponent("Capture/GONE.txt"), encoding: .utf8) == "only copy")
        #expect(!fm.fileExists(atPath: stagedB.path) && !fm.fileExists(atPath: stagedGone.path))
    }

    // MARK: 7. Session database: integrity check + bounded history

    private func makeDB(_ url: URL, rows: Int, label: String) throws {
        var db: OpaquePointer?
        #expect(sqlite3_open(url.path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        #expect(sqlite3_exec(db, "CREATE TABLE IF NOT EXISTS images(name TEXT);", nil, nil, nil) == SQLITE_OK)
        #expect(sqlite3_exec(db, "BEGIN;", nil, nil, nil) == SQLITE_OK)
        for i in 0..<rows {
            #expect(sqlite3_exec(db, "INSERT INTO images VALUES('\(label)-\(i)-\(String(repeating: "x", count: 200))');", nil, nil, nil) == SQLITE_OK)
        }
        #expect(sqlite3_exec(db, "COMMIT;", nil, nil, nil) == SQLITE_OK)
    }

    private func rowCount(_ url: URL) -> Int {
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return -1 }
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT count(*) FROM images;", -1, &stmt, nil) == SQLITE_OK else { return -1 }
        defer { sqlite3_finalize(stmt) }
        return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int(stmt, 0)) : -1
    }

    @Test func corruptPrimarySessionDatabaseNeverReplacesTheBackup() throws {
        let f = try makeFixture("ShootDB")
        defer { try? FileManager.default.removeItem(at: f.tmp) }
        let db = f.primary.appendingPathComponent("ShootDB.cosessiondb")
        try makeDB(db, rows: 400, label: "good")
        try setMtime(db, Date().addingTimeInterval(-600))
        let policy = BackupSyncPolicy(settleWindow: 0)

        let r1 = BackupSyncer.execute(
            plan: BackupPlanner.plan(primarySession: f.session, destination: f.dest, store: f.store, policy: policy),
            store: f.store, audit: nil
        )
        #expect(r1.succeeded)
        let backupDB = f.backup.appendingPathComponent("ShootDB.cosessiondb")
        #expect(rowCount(backupDB) == 400)

        // Smash the b-tree header of page 2 (a table page) on the primary.
        let fh = try FileHandle(forUpdating: db)
        try fh.seek(toOffset: 4096)
        try fh.write(contentsOf: Data(repeating: 0xEE, count: 64))
        try fh.close()
        try setMtime(db, Date().addingTimeInterval(-60))

        let r2 = BackupSyncer.execute(
            plan: BackupPlanner.plan(primarySession: f.session, destination: f.dest, store: f.store, policy: policy),
            store: f.store, audit: nil
        )
        #expect(!r2.succeeded)
        #expect(r2.errors.contains { $0.contains("integrity") })
        #expect(rowCount(backupDB) == 400)
    }

    @Test func replacedSessionDatabasesAreKeptInABoundedHistory() throws {
        let f = try makeFixture("ShootHist")
        defer { try? FileManager.default.removeItem(at: f.tmp) }
        let fm = FileManager.default
        let db = f.primary.appendingPathComponent("ShootHist.cosessiondb")
        let policy = BackupSyncPolicy(archiveReplacedFiles: true, settleWindow: 0, sessionDatabaseHistoryCount: 2)

        for round in 0..<4 {
            try makeDB(db, rows: 1, label: "r\(round)")
            try setMtime(db, Date().addingTimeInterval(Double(-600 + round * 60)))
            let r = BackupSyncer.execute(
                plan: BackupPlanner.plan(primarySession: f.session, destination: f.dest, store: f.store, policy: policy),
                store: f.store, audit: nil
            )
            #expect(r.succeeded)
        }
        let historyDir = f.backup
            .appendingPathComponent(BackupExclusions.archiveFolderName)
            .appendingPathComponent(BackupExclusions.sessionDatabaseHistoryFolderName)
        let kept = try fm.contentsOfDirectory(atPath: historyDir.path).filter { $0.hasSuffix(".cosessiondb") }.sorted()
        #expect(kept.count == 2)
        // The two newest replaced versions hold 2 and 3 rows (rounds 1 and 2); the live backup holds 4.
        #expect(kept.map { rowCount(historyDir.appendingPathComponent($0)) }.sorted() == [2, 3])
        #expect(rowCount(f.backup.appendingPathComponent("ShootHist.cosessiondb")) == 4)
    }

    // MARK: 8. Truncation, changed files, third-party folder names

    @Test func fileThatGrowsAfterPlanningIsReportedNotTruncated() throws {
        let f = try makeFixture("ShootGrow")
        defer { try? FileManager.default.removeItem(at: f.tmp) }
        let small = f.primary.appendingPathComponent("Capture/notes.txt")
        try Data("short".utf8).write(to: small)
        try setMtime(small, Date().addingTimeInterval(-600))

        let policy = BackupSyncPolicy(settleWindow: 0)
        let plan = BackupPlanner.plan(primarySession: f.session, destination: f.dest, store: f.store, policy: policy)
        try Data("short, then a lot longer".utf8).write(to: small)

        let r = BackupSyncer.execute(plan: plan, store: f.store, audit: nil)
        #expect(r.changedDuringCopy == ["Capture/notes.txt"])
        #expect(r.copiedCount == 0)
        #expect(!FileManager.default.fileExists(atPath: f.backup.appendingPathComponent("Capture/notes.txt").path))
    }

    @Test func fanoutNeverCommitsACopyTruncatedToThePlannedSize() throws {
        let tmp = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fm = FileManager.default
        let primary = tmp.appendingPathComponent("Primary/ShootFan", isDirectory: true)
        let backups = ["A", "B"].map { tmp.appendingPathComponent("Backup\($0)/ShootFan", isDirectory: true) }
        try fm.createDirectory(at: primary.appendingPathComponent("Capture"), withIntermediateDirectories: true)
        for b in backups { try fm.createDirectory(at: b, withIntermediateDirectories: true) }
        let store = try IndexStore(directory: tmp.appendingPathComponent("Store", isDirectory: true))
        let session = SessionRef(url: primary)

        let clip = primary.appendingPathComponent("Capture/CLIP.MOV")
        try pseudoRandom(3 << 20, seed: 0xF1).write(to: clip)
        try setMtime(clip, Date().addingTimeInterval(-600))
        let policy = BackupSyncPolicy(settleWindow: 0)
        let plans = backups.enumerated().map { i, b in
            BackupPlanner.plan(
                primarySession: session,
                destination: BackupDestination(primarySessionID: session.id, backupURL: b, volumeName: "Fan\(i)", syncMode: .sync),
                store: store, policy: policy
            )
        }
        // The clip grows between planning and copying.
        try pseudoRandom(4 << 20, seed: 0xF1).write(to: clip)

        let results = BackupSyncer.executeFanout(plans: plans, store: store, audit: nil)
        for (r, b) in zip(results, backups) {
            #expect(r.changedDuringCopy == ["Capture/CLIP.MOV"])
            #expect(r.copiedCount == 0)
            #expect(!fm.fileExists(atPath: b.appendingPathComponent("Capture/CLIP.MOV").path))
        }
    }

    @Test func fanoutWithPlansThatDisagreeOnSizeFallsBackPerDestination() throws {
        let tmp = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fm = FileManager.default
        let primary = tmp.appendingPathComponent("Primary/ShootSplit", isDirectory: true)
        let backups = ["A", "B"].map { tmp.appendingPathComponent("Backup\($0)/ShootSplit", isDirectory: true) }
        try fm.createDirectory(at: primary.appendingPathComponent("Capture"), withIntermediateDirectories: true)
        for b in backups { try fm.createDirectory(at: b, withIntermediateDirectories: true) }
        let store = try IndexStore(directory: tmp.appendingPathComponent("Store", isDirectory: true))
        let session = SessionRef(url: primary)
        let policy = BackupSyncPolicy(settleWindow: 0)
        func plan(_ i: Int) -> BackupSyncPlan {
            BackupPlanner.plan(
                primarySession: session,
                destination: BackupDestination(primarySessionID: session.id, backupURL: backups[i], volumeName: "Split\(i)", syncMode: .sync),
                store: store, policy: policy
            )
        }

        let clip = primary.appendingPathComponent("Capture/CLIP.MOV")
        try pseudoRandom(4 << 20, seed: 0xA7).write(to: clip)
        try setMtime(clip, Date().addingTimeInterval(-600))
        let planB = plan(1)
        // The clip shrinks between the two plan builds: plan B expects 4 MiB, plan A (and the disk) 3 MiB.
        // Plan A leads the fan-out group, so the shared read would be sized for A and handed to B too.
        let shrunk = pseudoRandom(3 << 20, seed: 0xB8)
        try shrunk.write(to: clip)
        try setMtime(clip, Date().addingTimeInterval(-300))
        let planA = plan(0)

        let results = BackupSyncer.executeFanout(plans: [planA, planB], store: store, audit: nil)
        #expect(results[0].succeeded && results[0].copiedCount == 1 && results[0].fanoutSharedCount == 0)
        #expect(try Data(contentsOf: backups[0].appendingPathComponent("Capture/CLIP.MOV")) == shrunk)
        #expect(results[1].changedDuringCopy == ["Capture/CLIP.MOV"])
        #expect(results[1].copiedCount == 0)
        #expect(!fm.fileExists(atPath: backups[1].appendingPathComponent("Capture/CLIP.MOV").path))
    }

    @Test func primaryFolderNamedLikeAThirdPartyArchiveSyncsOnceNotEveryRun() throws {
        let f = try makeFixture("ShootOwnArchive")
        defer { try? FileManager.default.removeItem(at: f.tmp) }
        let mine = f.primary.appendingPathComponent("_Archive/selects.txt")
        try FileManager.default.createDirectory(at: mine.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("photographer's own archive".utf8).write(to: mine)
        try setMtime(mine, Date().addingTimeInterval(-600))
        let policy = BackupSyncPolicy(settleWindow: 0)

        let r1 = BackupSyncer.execute(
            plan: BackupPlanner.plan(primarySession: f.session, destination: f.dest, store: f.store, policy: policy),
            store: f.store, audit: nil
        )
        #expect(r1.succeeded && r1.copiedCount == 1)
        let p2 = BackupPlanner.plan(primarySession: f.session, destination: f.dest, store: f.store, policy: policy)
        #expect(p2.isEmpty)

        // Deleting the file (folder still on the primary) makes it an ordinary orphan, archived like any other.
        try FileManager.default.removeItem(at: mine)
        let p3 = BackupPlanner.plan(primarySession: f.session, destination: f.dest, store: f.store, policy: policy)
        #expect(p3.archives.map(\.relativePath) == ["_Archive/selects.txt"])
    }

    // MARK: 9. Wrong-session guard & backup-only capture protection (#14)

    @Test func wrongSessionGuardClassifiesConfiguredAndExternalBackupCopiesOnly() throws {
        let tmp = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fm = FileManager.default

        let localMasterURL = tmp.appendingPathComponent("Local/ClientShoot", isDirectory: true)
        let configuredBackupURL = tmp.appendingPathComponent("ExternalA/ClientShoot", isDirectory: true)
        let unconfiguredCopyURL = tmp.appendingPathComponent("ExternalB/ClientShoot", isDirectory: true)
        let standaloneExternalURL = tmp.appendingPathComponent("ExternalB/SoloExternalShoot", isDirectory: true)
        for dir in [localMasterURL, configuredBackupURL, unconfiguredCopyURL, standaloneExternalURL] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let db = dir.appendingPathComponent("\(dir.lastPathComponent).cosessiondb")
            try Data("sqlite".utf8).write(to: db)
        }

        let localMaster = SessionRef(url: localMasterURL)
        let configuredBackup = SessionRef(url: configuredBackupURL)
        let unconfiguredCopy = SessionRef(url: unconfiguredCopyURL)
        let standaloneExternal = SessionRef(url: standaloneExternalURL)

        let dest = BackupDestination(primarySessionID: localMaster.id, backupURL: configuredBackupURL, volumeName: "ShuttleA", syncMode: .sync)
        let externalCheck: (URL) -> Bool = { $0.path.contains("/External") }

        // 1. Opening a configured backup destination is flagged and points to the expected master.
        let m1 = BackupSessionGuard.classify(
            openedSession: configuredBackup,
            configuredBackups: [dest],
            knownMasterSessions: [localMaster],
            externalVolumeCheck: externalCheck
        )
        #expect(m1?.reason == .configuredBackup)
        #expect(m1?.expectedMaster == localMaster)
        #expect(m1?.matchedDestination == dest)
        #expect(m1?.volumeName == "ShuttleA")

        // 2. Opening an unconfigured external copy of a known local master is flagged.
        let m2 = BackupSessionGuard.classify(
            openedSession: unconfiguredCopy,
            configuredBackups: [],
            knownMasterSessions: [localMaster],
            externalVolumeCheck: externalCheck
        )
        #expect(m2?.reason == .externalCopyOfMaster)
        #expect(m2?.expectedMaster == localMaster)

        // 3. Opening the real local master is never flagged.
        let m3 = BackupSessionGuard.classify(
            openedSession: localMaster,
            configuredBackups: [dest],
            knownMasterSessions: [localMaster],
            externalVolumeCheck: externalCheck
        )
        #expect(m3 == nil)

        // 4. Opening a standalone external master (with no matching local master) is not falsely flagged.
        let m4 = BackupSessionGuard.classify(
            openedSession: standaloneExternal,
            configuredBackups: [dest],
            knownMasterSessions: [localMaster],
            externalVolumeCheck: externalCheck
        )
        #expect(m4 == nil)

        // 5. sessionDatabaseURL locates the .cosessiondb file.
        #expect(BackupSessionGuard.sessionDatabaseURL(in: localMasterURL)?.lastPathComponent == "ClientShoot.cosessiondb")

        // 6. Namesake external session with completely disjoint captures is NOT misclassified as a backup copy.
        let disjointExternalURL = tmp.appendingPathComponent("ExternalC/ClientShoot", isDirectory: true)
        try fm.createDirectory(at: localMasterURL.appendingPathComponent("Capture"), withIntermediateDirectories: true)
        try fm.createDirectory(at: disjointExternalURL.appendingPathComponent("Capture"), withIntermediateDirectories: true)
        try Data("sqlite".utf8).write(to: disjointExternalURL.appendingPathComponent("ClientShoot.cosessiondb"))
        try Data("a".utf8).write(to: localMasterURL.appendingPathComponent("Capture/DAY1_0001.CR3"))
        try Data("b".utf8).write(to: disjointExternalURL.appendingPathComponent("Capture/DAY2_9001.CR3"))
        let m5 = BackupSessionGuard.classify(
            openedSession: SessionRef(url: disjointExternalURL),
            configuredBackups: [],
            knownMasterSessions: [localMaster],
            externalVolumeCheck: externalCheck
        )
        #expect(m5 == nil)

        // 7. External copy sharing captures with one of two same-named local masters picks the overlapping master.
        let otherLocalURL = tmp.appendingPathComponent("LocalOther/ClientShoot", isDirectory: true)
        try fm.createDirectory(at: otherLocalURL.appendingPathComponent("Capture"), withIntermediateDirectories: true)
        try Data("sqlite".utf8).write(to: otherLocalURL.appendingPathComponent("ClientShoot.cosessiondb"))
        try Data("b".utf8).write(to: otherLocalURL.appendingPathComponent("Capture/DAY2_9001.CR3"))
        let m6 = BackupSessionGuard.classify(
            openedSession: SessionRef(url: disjointExternalURL),
            configuredBackups: [],
            knownMasterSessions: [localMaster, SessionRef(url: otherLocalURL)],
            externalVolumeCheck: externalCheck
        )
        #expect(m6?.reason == .externalCopyOfMaster)
        #expect(m6?.expectedMaster == SessionRef(url: otherLocalURL))
    }

    @Test func skippedPrimaryCR3AtDifferentPathPreventsFalseBackupOnlyFlag() throws {
        let f = try makeFixture("ShootSkippedPrimary")
        defer { try? FileManager.default.removeItem(at: f.tmp) }
        let fm = FileManager.default

        let raw = SyntheticCR3.make(.init(dateTimeOriginal: "2026:05:04 13:00:00", fileNumber: 1000801, payloadSize: 64 << 10, seed: 801))
        try fm.createDirectory(at: f.primary.appendingPathComponent("Selects"), withIntermediateDirectories: true)
        try fm.createDirectory(at: f.backup.appendingPathComponent("Capture"), withIntermediateDirectories: true)

        // Frame moved to Selects/ on primary and is still within settleWindow (fresh mtime),
        // while the backup still has it at Capture/IMG_0801.CR3.
        let primarySelect = f.primary.appendingPathComponent("Selects/IMG_0801.CR3")
        let backupCapture = f.backup.appendingPathComponent("Capture/IMG_0801.CR3")
        try raw.write(to: primarySelect)
        try raw.write(to: backupCapture)

        let plan = BackupPlanner.plan(
            primarySession: f.session,
            destination: f.dest,
            store: f.store,
            policy: BackupSyncPolicy(settleWindow: 60),
            now: Date()
        )
        #expect(plan.skipped.contains { $0.relativePath == "Selects/IMG_0801.CR3" && $0.reason == .settling })
        #expect(!plan.requiresBackupOnlyConfirmation)
        #expect(plan.backupOnlyCaptureArchives.isEmpty)
    }

    @Test func backupOnlyCapturesDetectedAndHeldAcrossExecuteAndFanout() throws {
        let tmp = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fm = FileManager.default

        let primary = tmp.appendingPathComponent("Primary/ShootGuard", isDirectory: true)
        let backupA = tmp.appendingPathComponent("BackupA/ShootGuard", isDirectory: true)
        let backupB = tmp.appendingPathComponent("BackupB/ShootGuard", isDirectory: true)
        try fm.createDirectory(at: primary.appendingPathComponent("Capture"), withIntermediateDirectories: true)
        try fm.createDirectory(at: backupA.appendingPathComponent("Capture"), withIntermediateDirectories: true)
        try fm.createDirectory(at: backupB.appendingPathComponent("Capture"), withIntermediateDirectories: true)
        let store = try IndexStore(directory: tmp.appendingPathComponent("Store", isDirectory: true))
        let session = SessionRef(url: primary)
        let destA = BackupDestination(primarySessionID: session.id, backupURL: backupA, volumeName: "DriveA", syncMode: .sync)
        let destB = BackupDestination(primarySessionID: session.id, backupURL: backupB, volumeName: "DriveB", syncMode: .sync)

        // One shared master frame + one frame shot ONLY onto DriveA.
        let masterCR3 = SyntheticCR3.make(.init(dateTimeOriginal: "2026:05:01 10:00:01", fileNumber: 1000501, payloadSize: 64 << 10, seed: 501))
        let backupOnlyCR3 = SyntheticCR3.make(.init(dateTimeOriginal: "2026:05:01 10:00:05", fileNumber: 1000502, payloadSize: 64 << 10, seed: 502))
        let masterURL = primary.appendingPathComponent("Capture/IMG_0501.CR3")
        let strayURL = backupA.appendingPathComponent("Capture/IMG_0502.CR3")
        let strayTxt = backupA.appendingPathComponent("Capture/notes.txt")
        try masterCR3.write(to: masterURL)
        try backupOnlyCR3.write(to: strayURL)
        try Data("plain note".utf8).write(to: strayTxt)
        try setMtime(masterURL, Date().addingTimeInterval(-300))

        // BackupVerifier flags the backup-only CR3 (and ignores plain text files).
        let snap = ProjectScanner.scan(sessions: [session], store: store)
        let statusA = BackupVerifier.check(primary: snap, destination: destA, store: store)
        #expect(statusA.backupOnlyCount == 1)
        #expect(statusA.backupOnlyCaptures.first?.relativePath == "Capture/IMG_0502.CR3")

        // Planner flags requiresBackupOnlyConfirmation for DriveA, while DriveB is unaffected.
        let policy = BackupSyncPolicy(settleWindow: 0)
        let planA = BackupPlanner.plan(primarySession: session, destination: destA, store: store, policy: policy)
        let planB = BackupPlanner.plan(primarySession: session, destination: destB, store: store, policy: policy)
        #expect(planA.requiresBackupOnlyConfirmation)
        #expect(planA.backupOnlyCaptureArchives.map(\.relativePath) == ["Capture/IMG_0502.CR3"])
        #expect(!planB.requiresBackupOnlyConfirmation)

        // Single-destination execute holds removals/archives for DriveA while still copying the
        // brand-new master capture so new frames aren't stranded behind a backup-only hold (#129).
        let blocked = BackupSyncer.execute(plan: planA, store: store, audit: nil)
        #expect(blocked.backupOnlyBlocked && !blocked.succeeded)
        #expect(blocked.archivedCount == 0 && blocked.deletedCount == 0)
        #expect(fm.fileExists(atPath: strayURL.path))
        #expect(fm.fileExists(atPath: backupA.appendingPathComponent("Capture/IMG_0501.CR3").path))

        // Fanout keeps DriveA's backup-only capture untouched while letting DriveB sync normally.
        let freshPlanA = BackupPlanner.plan(primarySession: session, destination: destA, store: store, policy: policy)
        let fanout = BackupSyncer.executeFanout(plans: [freshPlanA, planB], store: store, audit: nil)
        let resA = try #require(fanout.first { $0.destination.id == destA.id })
        let resB = try #require(fanout.first { $0.destination.id == destB.id })
        #expect(resA.backupOnlyBlocked && !resA.succeeded)
        #expect(resB.succeeded && resB.copiedCount == 1)
        #expect(fm.fileExists(atPath: strayURL.path))
        #expect(fm.fileExists(atPath: backupB.appendingPathComponent("Capture/IMG_0501.CR3").path))
    }

    @Test func primaryTrashedCR3IsNotFlaggedAsBackupOnly() throws {
        let f = try makeFixture("ShootTrashCheck")
        defer { try? FileManager.default.removeItem(at: f.tmp) }
        let fm = FileManager.default

        let cr3 = SyntheticCR3.make(.init(dateTimeOriginal: "2026:05:02 11:00:00", fileNumber: 1000601, payloadSize: 64 << 10, seed: 601))
        try fm.createDirectory(at: f.primary.appendingPathComponent("Trash"), withIntermediateDirectories: true)
        try fm.createDirectory(at: f.backup.appendingPathComponent("Capture"), withIntermediateDirectories: true)
        try cr3.write(to: f.primary.appendingPathComponent("Trash/IMG_0601.CR3"))
        try cr3.write(to: f.backup.appendingPathComponent("Capture/IMG_0601.CR3"))
        try setMtime(f.primary.appendingPathComponent("Trash/IMG_0601.CR3"), Date().addingTimeInterval(-300))

        let snap = ProjectScanner.scan(sessions: [f.session], store: f.store)
        let status = BackupVerifier.check(primary: snap, destination: f.dest, store: f.store)
        #expect(status.backupOnlyCaptures.isEmpty)

        // Sync planner matches it as a move into Trash rather than a backup-only capture.
        let plan = BackupPlanner.plan(primarySession: f.session, destination: f.dest, store: f.store, policy: BackupSyncPolicy(settleWindow: 0))
        #expect(!plan.requiresBackupOnlyConfirmation)
        #expect(plan.moves.count == 1)
        #expect(plan.moves.first?.toRelativePath == "Trash/IMG_0601.CR3")
    }

    @Test func recoverBackupOnlyCapturesCopiesCR3AndSidecarsVerifiedAndIdempotently() throws {
        let f = try makeFixture("ShootRecover")
        defer { try? FileManager.default.removeItem(at: f.tmp) }
        let fm = FileManager.default

        let backupLook = f.backup.appendingPathComponent("Capture/Look2", isDirectory: true)
        let backupSettings = backupLook.appendingPathComponent("CaptureOne/Settings160", isDirectory: true)
        try fm.createDirectory(at: backupSettings, withIntermediateDirectories: true)

        let raw = SyntheticCR3.make(.init(dateTimeOriginal: "2026:05:03 12:00:00", fileNumber: 1000701, payloadSize: 64 << 10, seed: 701))
        let backupCR3 = backupLook.appendingPathComponent("IMG_0701.CR3")
        let backupCos = backupSettings.appendingPathComponent("IMG_0701.CR3.cos")
        try raw.write(to: backupCR3)
        try Data("<cos>rating=5</cos>".utf8).write(to: backupCos)

        let snap = ProjectScanner.scan(sessions: [f.session], store: f.store)
        let status = BackupVerifier.check(primary: snap, destination: f.dest, store: f.store)
        #expect(status.backupOnlyCount == 1)

        let op = Operator(store: f.store, audit: AuditLog(directory: f.tmp.appendingPathComponent("Audit", isDirectory: true)))
        let r1 = op.recoverBackupOnlyCaptures(status.backupOnlyCaptures, into: f.primary)
        #expect(r1.errors.isEmpty)
        #expect(r1.recovered.count == 1)
        #expect(r1.sidecarsCopied == 1)

        let masterCR3 = f.primary.appendingPathComponent("Capture/Look2/IMG_0701.CR3")
        let masterCos = f.primary.appendingPathComponent("Capture/Look2/CaptureOne/Settings160/IMG_0701.CR3.cos")
        #expect(try XXHash64.hashFile(masterCR3, noCache: false) == XXHash64.hash(raw))
        #expect(try String(contentsOf: masterCos, encoding: .utf8) == "<cos>rating=5</cos>")
        // Backup copy remains untouched.
        #expect(fm.fileExists(atPath: backupCR3.path))

        // Re-running is idempotent and does not duplicate the file.
        let r2 = op.recoverBackupOnlyCaptures(status.backupOnlyCaptures, into: f.primary)
        #expect(r2.errors.isEmpty && r2.recovered.isEmpty && r2.alreadyPresent.count == 1)

        // Verification and sync planning now see zero backup-only captures.
        let snapAfter = ProjectScanner.scan(sessions: [f.session], store: f.store)
        let statusAfter = BackupVerifier.check(primary: snapAfter, destination: f.dest, store: f.store)
        #expect(statusAfter.backupOnlyCaptures.isEmpty)
    }

    // MARK: 10. Trial Sync substantial-change holds & exact-path approval (#12)

    @Test func substantialChangeHoldsTriggerOnOverwritesArchivesAndMovesButNotNewCopies() throws {
        let f = try makeFixture("ShootSubstantial")
        defer { try? FileManager.default.removeItem(at: f.tmp) }
        let fm = FileManager.default
        let old = Date().addingTimeInterval(-600)

        let outDir = f.primary.appendingPathComponent("Output", isDirectory: true)
        try fm.createDirectory(at: outDir, withIntermediateDirectories: true)

        // 1. 15 brand-new files should NOT trigger any substantial-change hold (routine shooting/exports).
        for i in 0..<15 {
            let file = outDir.appendingPathComponent("item_\(i).txt")
            try Data("v1-\(i)".utf8).write(to: file)
            try setMtime(file, old)
        }
        let policy = BackupSyncPolicy(
            settleWindow: 0,
            bulkRemovalThresholdRatio: 0.5,
            bulkRemovalMinCount: 10,
            substantialOverwriteMinCount: 5,
            substantialArchiveMinCount: 4,
            substantialMoveMinCount: 6
        )
        let initialPlan = BackupPlanner.plan(primarySession: f.session, destination: f.dest, store: f.store, policy: policy)
        #expect(initialPlan.copies.count == 15)
        #expect(!initialPlan.requiresConfirmation)
        #expect(initialPlan.holdReasons.isEmpty)
        let r0 = BackupSyncer.execute(plan: initialPlan, store: f.store, audit: nil)
        #expect(r0.succeeded && r0.copiedCount == 15)

        // 2. Overwriting 5 existing non-DB files trips `.substantialOverwrites`.
        let newer = Date().addingTimeInterval(-60)
        for i in 0..<5 {
            let file = outDir.appendingPathComponent("item_\(i).txt")
            try Data("v2-updated-\(i)".utf8).write(to: file)
            try setMtime(file, newer)
        }
        let overwritePlan = BackupPlanner.plan(primarySession: f.session, destination: f.dest, store: f.store, policy: policy)
        #expect(overwritePlan.requiresSubstantialChangeConfirmation)
        #expect(overwritePlan.holdReasons.contains(.substantialOverwrites(count: 5)))
        let blockedOverwrite = BackupSyncer.execute(plan: overwritePlan, store: f.store, audit: nil)
        #expect(blockedOverwrite.confirmationBlocked && !blockedOverwrite.succeeded)
        let approvedOverwrite = BackupSyncer.execute(plan: overwritePlan, store: f.store, audit: nil, approval: BackupSyncApproval(plan: overwritePlan))
        #expect(approvedOverwrite.succeeded && approvedOverwrite.copiedCount == 5)

        // 3. Moving 6 files trips `.substantialRestructure`.
        let movedDir = f.primary.appendingPathComponent("Output/Sub", isDirectory: true)
        try fm.createDirectory(at: movedDir, withIntermediateDirectories: true)
        for i in 0..<6 {
            try fm.moveItem(
                at: outDir.appendingPathComponent("item_\(i).txt"),
                to: movedDir.appendingPathComponent("item_\(i).txt")
            )
        }
        let movePlan = BackupPlanner.plan(primarySession: f.session, destination: f.dest, store: f.store, policy: policy)
        #expect(movePlan.moves.count == 6)
        #expect(movePlan.holdReasons.contains(.substantialRestructure(moveCount: 6)))
        let blockedMove = BackupSyncer.execute(plan: movePlan, store: f.store, audit: nil)
        #expect(blockedMove.confirmationBlocked && !blockedMove.succeeded)
        let approvedMove = BackupSyncer.execute(plan: movePlan, store: f.store, audit: nil, approval: BackupSyncApproval(plan: movePlan))
        #expect(approvedMove.succeeded && approvedMove.movedCount == 6)

        // 4. Removing 4 out of 15 files (26.7% < 50% bulk ratio, but >= 4 substantialArchiveMinCount) trips `.substantialArchives`.
        for i in 6..<10 {
            try fm.removeItem(at: outDir.appendingPathComponent("item_\(i).txt"))
        }
        let archivePlan = BackupPlanner.plan(primarySession: f.session, destination: f.dest, store: f.store, policy: policy)
        #expect(!archivePlan.requiresBulkRemovalConfirmation)
        #expect(archivePlan.holdReasons.contains(.substantialArchives(count: 4)))
        let blockedArchive = BackupSyncer.execute(plan: archivePlan, store: f.store, audit: nil)
        #expect(blockedArchive.confirmationBlocked && !blockedArchive.succeeded)
        let approvedArchive = BackupSyncer.execute(plan: archivePlan, store: f.store, audit: nil, approval: BackupSyncApproval(plan: archivePlan))
        #expect(approvedArchive.succeeded && approvedArchive.archivedCount == 4)
    }

    @Test func backupSyncApprovalValidatesExactPathsAndReholdsOnNewChanges() throws {
        let tmp = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fm = FileManager.default
        let old = Date().addingTimeInterval(-600)
        let newer = Date().addingTimeInterval(-60)

        let primary = tmp.appendingPathComponent("Primary/ShootApproval", isDirectory: true)
        let backupA = tmp.appendingPathComponent("BackupA/ShootApproval", isDirectory: true)
        let backupB = tmp.appendingPathComponent("BackupB/ShootApproval", isDirectory: true)
        let outDir = primary.appendingPathComponent("Output", isDirectory: true)
        try fm.createDirectory(at: outDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: backupA, withIntermediateDirectories: true)
        try fm.createDirectory(at: backupB, withIntermediateDirectories: true)

        let store = try IndexStore(directory: tmp.appendingPathComponent("Store", isDirectory: true))
        let session = SessionRef(url: primary)
        let destA = BackupDestination(primarySessionID: session.id, backupURL: backupA, volumeName: "DriveA", syncMode: .sync)
        let destB = BackupDestination(primarySessionID: session.id, backupURL: backupB, volumeName: "DriveB", syncMode: .sync)
        let policy = BackupSyncPolicy(settleWindow: 0, substantialOverwriteMinCount: 3)

        for i in 0..<5 {
            let file = outDir.appendingPathComponent("doc_\(i).txt")
            try Data("orig-\(i)".utf8).write(to: file)
            try setMtime(file, old)
        }
        // Seed both backups.
        for dest in [destA, destB] {
            let seed = BackupSyncer.execute(plan: BackupPlanner.plan(primarySession: session, destination: dest, store: store, policy: policy), store: store, audit: nil)
            #expect(seed.succeeded && seed.copiedCount == 5)
        }

        // Modify 3 files -> trips substantialOverwrites.
        for i in 0..<3 {
            let file = outDir.appendingPathComponent("doc_\(i).txt")
            try Data("rev2-\(i)".utf8).write(to: file)
            try setMtime(file, newer)
        }
        let reviewedA = BackupPlanner.plan(primarySession: session, destination: destA, store: store, policy: policy)
        let reviewedB = BackupPlanner.plan(primarySession: session, destination: destB, store: store, policy: policy)
        let approvalA = BackupSyncApproval(plan: reviewedA)
        let approvalB = BackupSyncApproval(plan: reviewedB)
        #expect(approvalA.approves(reviewedA))

        // Before running, a 4th unreviewed file changes on primary!
        let unreviewed = outDir.appendingPathComponent("doc_3.txt")
        try Data("rev2-unreviewed".utf8).write(to: unreviewed)
        try setMtime(unreviewed, newer)

        let freshA = BackupPlanner.plan(primarySession: session, destination: destA, store: store, policy: policy)
        let freshB = BackupPlanner.plan(primarySession: session, destination: destB, store: store, policy: policy)
        #expect(!approvalA.approves(freshA))

        // Both single execute and fanout must re-hold when the stale approval doesn't cover doc_3.txt.
        let singleRes = BackupSyncer.execute(plan: freshA, store: store, audit: nil, approval: approvalA)
        #expect(singleRes.confirmationBlocked && !singleRes.succeeded)

        let fanoutRes = BackupSyncer.executeFanout(
            plans: [freshA, freshB],
            store: store,
            audit: nil,
            approvalsByDestination: [destA.id: approvalA, destB.id: approvalB]
        )
        #expect(fanoutRes.allSatisfy { $0.confirmationBlocked && !$0.succeeded })

        // Re-approving the fresh plans allows fanout to complete cleanly.
        let freshFanout = BackupSyncer.executeFanout(
            plans: [freshA, freshB],
            store: store,
            audit: nil,
            approvalsByDestination: [destA.id: BackupSyncApproval(plan: freshA), destB.id: BackupSyncApproval(plan: freshB)]
        )
        #expect(freshFanout.allSatisfy { $0.succeeded && $0.copiedCount == 4 })
    }

    @Test func approvalRejectsSubThresholdUnreviewedArchivesAndSourceChangedMoves() throws {
        let f = try makeFixture("ShootStrictApproval")
        defer { try? FileManager.default.removeItem(at: f.tmp) }
        let fm = FileManager.default
        let old = Date().addingTimeInterval(-600)
        let newer = Date().addingTimeInterval(-60)

        let outDir = f.primary.appendingPathComponent("Output", isDirectory: true)
        try fm.createDirectory(at: outDir, withIntermediateDirectories: true)
        for i in 0..<6 {
            let file = outDir.appendingPathComponent("f_\(i).txt")
            try Data("content-\(i)-\(String(repeating: "x", count: i * 5))".utf8).write(to: file)
            try setMtime(file, old)
        }
        let policy = BackupSyncPolicy(
            settleWindow: 0,
            bulkRemovalThresholdRatio: 0.9,
            bulkRemovalMinCount: 10,
            substantialOverwriteMinCount: 3,
            substantialArchiveMinCount: 10,
            substantialMoveMinCount: 10
        )
        let seed = BackupSyncer.execute(plan: BackupPlanner.plan(primarySession: f.session, destination: f.dest, store: f.store, policy: policy), store: f.store, audit: nil)
        #expect(seed.succeeded && seed.copiedCount == 6)

        // 1. Approve 3 overwrites; then delete 1 file (sub-threshold archive = 1 < 10) after review.
        for i in 0..<3 {
            let file = outDir.appendingPathComponent("f_\(i).txt")
            try Data("updated-\(i)".utf8).write(to: file)
            try setMtime(file, newer)
        }
        let reviewed = BackupPlanner.plan(primarySession: f.session, destination: f.dest, store: f.store, policy: policy)
        let approval = BackupSyncApproval(plan: reviewed)
        #expect(approval.approves(reviewed))

        try fm.removeItem(at: outDir.appendingPathComponent("f_5.txt"))
        let withExtraArchive = BackupPlanner.plan(primarySession: f.session, destination: f.dest, store: f.store, policy: policy)
        #expect(withExtraArchive.archives.count == 1)
        #expect(!approval.approves(withExtraArchive))
        let blocked = BackupSyncer.execute(plan: withExtraArchive, store: f.store, audit: nil, approval: approval)
        #expect(blocked.confirmationBlocked && !blocked.succeeded)

        // 2. Move approval must key on (from -> to), rejecting a different source moving to the same destination path.
        let moveApproval = BackupSyncApproval(movePairs: [.init(from: "Output/f_3.txt", to: "Output/renamed.txt")])
        try fm.moveItem(at: outDir.appendingPathComponent("f_4.txt"), to: outDir.appendingPathComponent("renamed.txt"))
        let reshuffled = BackupPlanner.plan(primarySession: f.session, destination: f.dest, store: f.store, policy: policy)
        #expect(reshuffled.moves.contains { $0.fromRelativePath == "Output/f_4.txt" && $0.toRelativePath == "Output/renamed.txt" })
        #expect(!moveApproval.approvesMoves(reshuffled))
        #expect(!moveApproval.approves(reshuffled))
    }
}
