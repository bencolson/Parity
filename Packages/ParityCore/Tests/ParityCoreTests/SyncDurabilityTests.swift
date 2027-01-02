import Foundation
import Testing
@testable import ParityCore

@Suite("Stale removals and flush reporting")
struct SyncDurabilityTests {
    @Test("A file restored to the session after planning keeps its backup copy, even with permanent deletion")
    func restoredFileKeepsBackup() throws {
        let tmp = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fm = FileManager.default

        let primaryURL = tmp.appendingPathComponent("Primary/Shoot", isDirectory: true)
        let backupURL = tmp.appendingPathComponent("Backup/Shoot", isDirectory: true)
        let store = try IndexStore(directory: tmp.appendingPathComponent("Store", isDirectory: true))
        try fm.createDirectory(at: primaryURL.appendingPathComponent("Output"), withIntermediateDirectories: true)
        try fm.createDirectory(at: backupURL, withIntermediateDirectories: true)

        let export = primaryURL.appendingPathComponent("Output/HERO.tif")
        let content = Data(repeating: 0x5A, count: 40_000)
        try content.write(to: export)

        let session = SessionRef(url: primaryURL)
        let dest = BackupDestination(primarySessionID: session.id, backupURL: backupURL, volumeName: "DriveA", syncMode: .sync)
        let policy = BackupSyncPolicy(archiveRemovedFiles: false, settleWindow: 0)
        let first = BackupSyncer.execute(plan: BackupPlanner.plan(primarySession: session, destination: dest, store: store, policy: policy),
                                         store: store, audit: nil)
        #expect(first.succeeded && first.copiedCount == 1)
        let backupCopy = backupURL.appendingPathComponent("Output/HERO.tif")
        #expect(fm.fileExists(atPath: backupCopy.path))

        // The export is deleted from the session, and the next sync plans to remove its backup copy…
        try fm.removeItem(at: export)
        let plan = BackupPlanner.plan(primarySession: session, destination: dest, store: store, policy: policy)
        #expect(plan.archives.contains { $0.relativePath == "Output/HERO.tif" })

        // …but it's restored before that plan runs.
        try content.write(to: export)
        let res = BackupSyncer.execute(plan: plan, store: store, audit: nil)
        #expect(res.keptReappearedCount == 1)
        #expect(res.deletedCount == 0)
        #expect(fm.fileExists(atPath: backupCopy.path), "The backup copy of a file that's back in the session must survive")
    }

    @Test("A flush the filesystem can't do is reported as unsupported, not as flushed")
    func unsupportedFlushIsReported() throws {
        let tmp = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let file = tmp.appendingPathComponent("staged.bin")
        try Data(repeating: 1, count: 4096).write(to: file)
        let fd = open(file.path, O_RDONLY)
        #expect(fd >= 0)
        defer { close(fd) }
        #expect(try PosixIOHints.flushDescriptor(fd, strict: false) == .flushed)

        // A pipe accepts no flush at all (EINVAL), standing in for a filesystem that can't be asked.
        var fds: [Int32] = [0, 0]
        #expect(pipe(&fds) == 0)
        defer { close(fds[0]); close(fds[1]) }
        #expect(try PosixIOHints.flushDescriptor(fds[1], strict: false) == .unsupported)
    }

    @Test("Renamed and edited file whose new copy fails keeps the old backup, with archiving on and off",
          arguments: [true, false])
    func copyErrorPostponesCleanup(archiveRemovedFiles: Bool) throws {
        let tmp = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fm = FileManager.default

        let primaryURL = tmp.appendingPathComponent("Primary/Shoot", isDirectory: true)
        let backupURL = tmp.appendingPathComponent("Backup/Shoot", isDirectory: true)
        let store = try IndexStore(directory: tmp.appendingPathComponent("Store", isDirectory: true))
        try fm.createDirectory(at: primaryURL.appendingPathComponent("Output"), withIntermediateDirectories: true)
        try fm.createDirectory(at: backupURL, withIntermediateDirectories: true)

        let oldPrimary = primaryURL.appendingPathComponent("Output/OLD.tif")
        try Data(repeating: 0x11, count: 40_000).write(to: oldPrimary)

        let session = SessionRef(url: primaryURL)
        let dest = BackupDestination(primarySessionID: session.id, backupURL: backupURL, volumeName: "DriveA", syncMode: .sync)
        let policy = BackupSyncPolicy(archiveRemovedFiles: archiveRemovedFiles, settleWindow: 0)
        let first = BackupSyncer.execute(
            plan: BackupPlanner.plan(primarySession: session, destination: dest, store: store, policy: policy),
            store: store, audit: nil
        )
        #expect(first.succeeded && first.copiedCount == 1)

        // Rename and edit: the planner plans "copy NEW.tif, archive/delete OLD.tif".
        try fm.removeItem(at: oldPrimary)
        let newPrimary = primaryURL.appendingPathComponent("Output/NEW.tif")
        try Data(repeating: 0x22, count: 45_000).write(to: newPrimary)

        let plan = BackupPlanner.plan(primarySession: session, destination: dest, store: store, policy: policy)
        #expect(plan.copies.contains { $0.relativePath == "Output/NEW.tif" })
        #expect(plan.archives.contains { $0.relativePath == "Output/OLD.tif" })

        // Make the new file unreadable after planning so Phase 2 copy fails.
        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: newPrimary.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: newPrimary.path) }

        let oldBackup = backupURL.appendingPathComponent("Output/OLD.tif")
        let failedRun = BackupSyncer.execute(plan: plan, store: store, audit: nil)
        #expect(!failedRun.errors.isEmpty)
        #expect(failedRun.cleanupPostponed)
        #expect(failedRun.archivedCount == 0 && failedRun.deletedCount == 0)
        #expect(fm.fileExists(atPath: oldBackup.path), "Old backup copy must survive when the new copy fails")

        // Once the file is readable again, the next clean run copies NEW.tif and cleans up OLD.tif.
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: newPrimary.path)
        let cleanRun = BackupSyncer.execute(
            plan: BackupPlanner.plan(primarySession: session, destination: dest, store: store, policy: policy),
            store: store, audit: nil
        )
        #expect(cleanRun.succeeded && !cleanRun.cleanupPostponed)
        #expect(cleanRun.copiedCount == 1)
        #expect((archiveRemovedFiles ? cleanRun.archivedCount : cleanRun.deletedCount) == 1)
        #expect(!fm.fileExists(atPath: oldBackup.path))
        #expect(fm.fileExists(atPath: backupURL.appendingPathComponent("Output/NEW.tif").path))
    }

    @Test("A source that changed mid-copy postpones Phase 3 cleanup")
    func changedDuringCopyPostponesCleanup() throws {
        let tmp = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fm = FileManager.default

        let primaryURL = tmp.appendingPathComponent("Primary/Shoot", isDirectory: true)
        let backupURL = tmp.appendingPathComponent("Backup/Shoot", isDirectory: true)
        let store = try IndexStore(directory: tmp.appendingPathComponent("Store", isDirectory: true))
        try fm.createDirectory(at: primaryURL.appendingPathComponent("Output"), withIntermediateDirectories: true)
        try fm.createDirectory(at: backupURL, withIntermediateDirectories: true)

        let oldFile = primaryURL.appendingPathComponent("Output/OLD.tif")
        try Data(repeating: 0x33, count: 20_000).write(to: oldFile)
        let session = SessionRef(url: primaryURL)
        let dest = BackupDestination(primarySessionID: session.id, backupURL: backupURL, volumeName: "DriveA", syncMode: .sync)
        let policy = BackupSyncPolicy(archiveRemovedFiles: false, settleWindow: 0)
        #expect(BackupSyncer.execute(
            plan: BackupPlanner.plan(primarySession: session, destination: dest, store: store, policy: policy),
            store: store, audit: nil
        ).succeeded)

        try fm.removeItem(at: oldFile)
        let changing = primaryURL.appendingPathComponent("Output/LIVE.tif")
        try Data(repeating: 0x44, count: 10_000).write(to: changing)
        let plan = BackupPlanner.plan(primarySession: session, destination: dest, store: store, policy: policy)
        // Grow LIVE.tif after planning so Phase 2 records it in changedDuringCopy.
        try Data(repeating: 0x44, count: 25_000).write(to: changing)

        let res = BackupSyncer.execute(plan: plan, store: store, audit: nil)
        #expect(res.changedDuringCopy == ["Output/LIVE.tif"])
        #expect(res.cleanupPostponed)
        #expect(res.deletedCount == 0)
        #expect(fm.fileExists(atPath: backupURL.appendingPathComponent("Output/OLD.tif").path))
    }

    @Test("Session folder disappearing before Phase 3 postpones all archiving and deletion")
    func sessionMissingBeforePhase3PostponesCleanup() throws {
        let tmp = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fm = FileManager.default

        let primaryURL = tmp.appendingPathComponent("Primary/Shoot", isDirectory: true)
        let backupURL = tmp.appendingPathComponent("Backup/Shoot", isDirectory: true)
        let store = try IndexStore(directory: tmp.appendingPathComponent("Store", isDirectory: true))
        try fm.createDirectory(at: primaryURL.appendingPathComponent("Output"), withIntermediateDirectories: true)
        try fm.createDirectory(at: backupURL, withIntermediateDirectories: true)

        let export = primaryURL.appendingPathComponent("Output/A.tif")
        try Data(repeating: 0x55, count: 30_000).write(to: export)
        let session = SessionRef(url: primaryURL)
        let dest = BackupDestination(primarySessionID: session.id, backupURL: backupURL, volumeName: "DriveA", syncMode: .sync)
        let policy = BackupSyncPolicy(archiveRemovedFiles: false, settleWindow: 0)
        #expect(BackupSyncer.execute(
            plan: BackupPlanner.plan(primarySession: session, destination: dest, store: store, policy: policy),
            store: store, audit: nil
        ).succeeded)

        try fm.removeItem(at: export)
        let plan = BackupPlanner.plan(primarySession: session, destination: dest, store: store, policy: policy)
        #expect(plan.archives.count == 1)

        // Simulate the session drive disappearing before Phase 3 runs.
        try fm.removeItem(at: primaryURL)

        let res = BackupSyncer.execute(plan: plan, store: store, audit: nil)
        #expect(res.cleanupPostponed)
        #expect(res.deletedCount == 0 && res.archivedCount == 0)
        #expect(fm.fileExists(atPath: backupURL.appendingPathComponent("Output/A.tif").path))
    }

    @Test("Session folder disappearing partway through Phase 3 stops remaining deletions")
    func sessionMissingDuringPhase3StopsCleanup() throws {
        let tmp = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fm = FileManager.default

        let primaryURL = tmp.appendingPathComponent("Primary/Shoot", isDirectory: true)
        let backupURL = tmp.appendingPathComponent("Backup/Shoot", isDirectory: true)
        let store = try IndexStore(directory: tmp.appendingPathComponent("Store", isDirectory: true))
        try fm.createDirectory(at: primaryURL.appendingPathComponent("Output"), withIntermediateDirectories: true)
        try fm.createDirectory(at: backupURL, withIntermediateDirectories: true)

        for name in ["A.tif", "B.tif", "C.tif"] {
            try Data(repeating: 0x66, count: 10_000).write(to: primaryURL.appendingPathComponent("Output/\(name)"))
        }
        let session = SessionRef(url: primaryURL)
        let dest = BackupDestination(primarySessionID: session.id, backupURL: backupURL, volumeName: "DriveA", syncMode: .sync)
        let policy = BackupSyncPolicy(archiveRemovedFiles: false, settleWindow: 0)
        #expect(BackupSyncer.execute(
            plan: BackupPlanner.plan(primarySession: session, destination: dest, store: store, policy: policy),
            store: store, audit: nil
        ).succeeded)

        for name in ["A.tif", "B.tif", "C.tif"] {
            try fm.removeItem(at: primaryURL.appendingPathComponent("Output/\(name)"))
        }
        let plan = BackupPlanner.plan(primarySession: session, destination: dest, store: store, policy: policy)
        #expect(plan.archives.count == 3)

        // Remove the session folder as soon as the first file starts being removed.
        final class Trigger: @unchecked Sendable {
            let lock = NSLock()
            var fired = false
        }
        let trigger = Trigger()
        let res = BackupSyncer.execute(
            plan: plan, store: store, audit: nil,
            allowBulkRemoval: true, allowSubstantialChanges: true,
            progress: { snap in
                if snap.currentFile == "Output/A.tif" {
                    trigger.lock.lock()
                    let shouldFire = !trigger.fired
                    trigger.fired = true
                    trigger.lock.unlock()
                    if shouldFire { try? FileManager.default.removeItem(at: primaryURL) }
                }
            }
        )
        #expect(res.cleanupPostponed)
        #expect(res.deletedCount == 1)
        #expect(fm.fileExists(atPath: backupURL.appendingPathComponent("Output/B.tif").path))
        #expect(fm.fileExists(atPath: backupURL.appendingPathComponent("Output/C.tif").path))
    }

    @Test("Large files are recorded incrementally as batches finish, not only at end of run (#137)")
    func largeFilesRecordedIncrementallyDuringRun() throws {
        let tmp = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fm = FileManager.default

        let primaryURL = tmp.appendingPathComponent("Primary/Shoot", isDirectory: true)
        let backupURL = tmp.appendingPathComponent("Backup/Shoot", isDirectory: true)
        let storeDir = tmp.appendingPathComponent("Store", isDirectory: true)
        let store = try IndexStore(directory: storeDir)
        let audit = AuditLog(directory: storeDir)
        try fm.createDirectory(at: primaryURL.appendingPathComponent("Capture"), withIntermediateDirectories: true)
        try fm.createDirectory(at: backupURL, withIntermediateDirectories: true)

        // Create 8 large CR3s (>= 2 MiB each so they take Path C) to cross the 4-file incremental batch threshold.
        for i in 1...8 {
            let cr3 = SyntheticCR3.make(.init(
                dateTimeOriginal: String(format: "2026:11:01 10:00:%02d", i),
                fileNumber: UInt32(4000000 + i),
                payloadSize: (2 << 20) + 65_536,
                seed: UInt64(i)
            ))
            try cr3.write(to: primaryURL.appendingPathComponent(String(format: "Capture/IMG_%04d.CR3", i)))
        }

        let session = SessionRef(url: primaryURL)
        let dest = BackupDestination(primarySessionID: session.id, backupURL: backupURL, volumeName: "DriveA", syncMode: .sync)
        let policy = BackupSyncPolicy(settleWindow: 0)
        let plan = BackupPlanner.plan(primarySession: session, destination: dest, store: store, policy: policy)
        #expect(plan.copies.count == 8)

        // Track what is ALREADY persisted in SQLite while the run is still in progress (before waitAll).
        final class Observer: @unchecked Sendable {
            let lock = NSLock()
            var maxManifestMidRun = 0
            var maxHashesMidRun = 0
            var shouldStopNow = false
        }
        let obs = Observer()

        let partial = BackupSyncer.execute(
            plan: plan, store: store, audit: audit,
            shouldStop: {
                obs.lock.lock()
                defer { obs.lock.unlock() }
                return obs.shouldStopNow
            },
            progress: { snap in
                let mCount = store.backupManifest(destinationID: dest.id).count
                let hCount = store.backupHashes(destinationID: dest.id).count
                obs.lock.lock()
                if mCount > obs.maxManifestMidRun { obs.maxManifestMidRun = mCount }
                if hCount > obs.maxHashesMidRun { obs.maxHashesMidRun = hCount }
                // Stop once at least the first batch of 4 has been persisted mid-run.
                if mCount >= 4 && snap.filesDone < 8 { obs.shouldStopNow = true }
                obs.lock.unlock()
            }
        )

        #expect(obs.maxManifestMidRun >= 4, "First batch of large files must be persisted to the manifest before the run ends")
        #expect(obs.maxHashesMidRun >= 4, "First batch of large files must have checksums recorded before the run ends")
        #expect(partial.copiedCount >= 4)

        // Reopen IndexStore fresh to prove records are durable in SQLite, and verify next plan only copies remaining files.
        let reopened = try IndexStore(directory: storeDir)
        let persistedManifest = reopened.backupManifest(destinationID: dest.id)
        let persistedHashes = reopened.backupHashes(destinationID: dest.id)
        #expect(persistedManifest.count == partial.copiedCount)
        #expect(persistedHashes.count == partial.copiedCount)

        // Audit log must record each copied file strictly once (no double counting).
        let rawLines = (try String(contentsOf: audit.url, encoding: .utf8)).split(separator: "\n")
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        let logEntries = rawLines
            .compactMap { try? dec.decode(AuditLog.Entry.self, from: Data($0.utf8)) }
            .filter { $0.action == "backup-copy" }
        #expect(logEntries.count == partial.copiedCount)
        #expect(Set(logEntries.compactMap(\.destination)).count == partial.copiedCount)

        // Next sync finishes the remaining files without recopying or rechecking the already-recorded ones.
        let plan2 = BackupPlanner.plan(primarySession: session, destination: dest, store: reopened, policy: policy)
        #expect(plan2.copies.count == 8 - partial.copiedCount)
        let rest = BackupSyncer.execute(plan: plan2, store: reopened, audit: audit)
        #expect(rest.succeeded)
        #expect(partial.copiedCount + rest.copiedCount == 8)
        #expect(reopened.backupManifest(destinationID: dest.id).count == 8)
        #expect(reopened.backupHashes(destinationID: dest.id).count == 8)
    }
}
