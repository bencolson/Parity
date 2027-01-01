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
}
