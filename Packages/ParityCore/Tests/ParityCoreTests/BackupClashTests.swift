import Foundation
import Testing
@testable import ParityCore

/// Another tool (rsync, ChronoSync, a Finder copy) writing to the same backup folder as Parity.
@Suite("Backup Clashes")
struct BackupClashTests {
    struct Fixture {
        let tmp: URL
        let primary: URL
        let backup: URL
        let store: IndexStore
        let audit: AuditLog
        let session: SessionRef
        let dest: BackupDestination
        let policy = BackupSyncPolicy(settleWindow: 20)

        static let files = ["Capture/IMG_0001.CR3", "Capture/CaptureOne/Settings160/IMG_0001.CR3.cos", "Video/A001.MOV"]

        init() throws {
            tmp = try TempDir.make()
            primary = tmp.appendingPathComponent("Primary/Shoot", isDirectory: true)
            backup = tmp.appendingPathComponent("Backup/Shoot", isDirectory: true)
            let storeDir = tmp.appendingPathComponent("Store", isDirectory: true)
            store = try IndexStore(directory: storeDir)
            audit = AuditLog(directory: storeDir)
            let fm = FileManager.default
            for dir in ["Capture/CaptureOne/Settings160", "Video"] {
                try fm.createDirectory(at: primary.appendingPathComponent(dir), withIntermediateDirectories: true)
            }
            try fm.createDirectory(at: backup, withIntermediateDirectories: true)
            let raw = SyntheticCR3.make(.init(dateTimeOriginal: "2026:03:01 10:00:01", fileNumber: 1000001, payloadSize: 256 << 10, seed: 21))
            try raw.write(to: primary.appendingPathComponent(Self.files[0]))
            try Data("<cos>rating=5</cos>".utf8).write(to: primary.appendingPathComponent(Self.files[1]))
            var video = Data(count: 6 << 20)
            video.withUnsafeMutableBytes { buf in
                for i in stride(from: 0, to: buf.count, by: 8) { buf.storeBytes(of: UInt64(i &* 2654435761), toByteOffset: i, as: UInt64.self) }
            }
            try video.write(to: primary.appendingPathComponent(Self.files[2]))
            for f in Self.files {
                try fm.setAttributes([.modificationDate: Date().addingTimeInterval(-120)],
                                     ofItemAtPath: primary.appendingPathComponent(f).path)
            }
            session = SessionRef(url: primary)
            dest = BackupDestination(primarySessionID: session.id, backupURL: backup, volumeName: "BackupDrive", syncMode: .sync)
        }

        func plan() -> BackupSyncPlan {
            BackupPlanner.plan(primarySession: session, destination: dest, store: store, policy: policy)
        }

        func sync() -> BackupSyncResult {
            BackupSyncer.execute(plan: plan(), store: store, audit: audit)
        }

        func check(verifyHash: Bool = false) -> BackupStatus {
            BackupVerifier.check(primary: ProjectScanner.scan(sessions: [session], store: store),
                                 destination: dest, store: store, verifyHash: verifyHash)
        }

        /// Overwrites bytes inside a backup copy, then puts its modification date back.
        func corruptInPlace(_ rel: String, at offset: UInt64) throws {
            let url = backup.appendingPathComponent(rel)
            let mtime = try #require(FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date)
            let h = try FileHandle(forWritingTo: url)
            try h.seek(toOffset: offset)
            try h.write(contentsOf: Data(repeating: 0xA5, count: 4096))
            try h.close()
            try FileManager.default.setAttributes([.modificationDate: mtime], ofItemAtPath: url.path)
        }

        func same(_ rel: String) throws -> Bool {
            try Data(contentsOf: primary.appendingPathComponent(rel)) == Data(contentsOf: backup.appendingPathComponent(rel))
        }

        func archivedFiles() -> [String] {
            let root = backup.appendingPathComponent(BackupExclusions.archiveFolderName)
            guard let e = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey]) else { return [] }
            // Transfer logs live in `_Parity/Logs`; only archived session files count here.
            let logs = root.appendingPathComponent(TransferLog.folderName).standardizedFileURL.path
            return e.compactMap { ($0 as? URL).flatMap { url in
                guard !url.standardizedFileURL.path.hasPrefix(logs + "/") else { return nil }
                return (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true ? url.lastPathComponent : nil
            } }.sorted()
        }
    }

    @Test func alteredBackupCopiesAreFoundAndReplaced() throws {
        let fx = try Fixture()
        defer { try? FileManager.default.removeItem(at: fx.tmp) }

        #expect(fx.sync().copiedCount == 3)
        // A verified copy records its result, video and sidecars included.
        let synced = fx.check()
        #expect(synced.isHashVerified)
        #expect(synced.fileCheckedCount == 2 && synced.filePendingCount == 0)

        // Rewritten in place with size and modification date unchanged.
        try fx.corruptInPlace(Fixture.files[0], at: 100_000)
        try fx.corruptInPlace(Fixture.files[2], at: 3 << 20)

        // The stored results no longer count: the files' status-change times moved.
        let stale = fx.check()
        #expect(stale.hashPendingCount == 1 && stale.filePendingCount == 1)
        #expect(!stale.isHashVerified)

        let checked = fx.check(verifyHash: true)
        #expect(checked.hashMismatchCount == 1)
        #expect(checked.fileMismatchPaths == [Fixture.files[2]])
        #expect(!checked.isComplete)
        #expect(fx.check().checksumMismatchCount == 2) // remembered without rehashing

        // The next sync replaces both, keeping the altered copies in `_Parity`.
        let plan = fx.plan()
        #expect(Set(plan.copies.filter(\.isRepair).map(\.relativePath)) == [Fixture.files[0], Fixture.files[2]])
        let repaired = BackupSyncer.execute(plan: plan, store: fx.store, audit: fx.audit)
        #expect(repaired.succeeded && repaired.repairedCount == 2 && repaired.datesCorrectedCount == 0)
        #expect(try fx.same(Fixture.files[0]) && fx.same(Fixture.files[2]))
        #expect(fx.archivedFiles() == ["A001.MOV", "IMG_0001.CR3"])

        let after = fx.check()
        #expect(after.isHashVerified && after.checksumMismatchCount == 0 && after.checksumPendingCount == 0)
        #expect(fx.plan().isEmpty)
    }

    @Test func unreadOrUnsettledFilesAreNotJudged() throws {
        let fx = try Fixture()
        defer { try? FileManager.default.removeItem(at: fx.tmp) }
        _ = fx.sync()

        // A sidecar edited on the primary since the last sync is the sync's job, not a mismatch.
        let cos = fx.primary.appendingPathComponent(Fixture.files[1])
        try Data("<cos>rating=4</cos>".utf8).write(to: cos)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-60)], ofItemAtPath: cos.path)
        let status = fx.check(verifyHash: true)
        #expect(status.fileMismatchCount == 0)
        #expect(status.fileCheckedCount == 1) // only the video is in sync
        #expect(fx.plan().copies.map(\.relativePath) == [Fixture.files[1]])
    }

    @Test func identicalCopiesWithNewDatesOnlyGetTheirDatesCorrected() throws {
        let fx = try Fixture()
        defer { try? FileManager.default.removeItem(at: fx.tmp) }
        _ = fx.sync()

        // A tool that doesn't keep dates rewrites every backup copy with the same bytes...
        let fm = FileManager.default
        for f in Fixture.files {
            try fm.setAttributes([.modificationDate: Date()], ofItemAtPath: fx.backup.appendingPathComponent(f).path)
        }
        // ...and one with different bytes of the same size.
        let cos = fx.backup.appendingPathComponent(Fixture.files[1])
        try Data("<cos>rating=1</cos>".utf8).write(to: cos)

        let plan = fx.plan()
        #expect(plan.copies.filter(\.isOverwrite).count == 3)
        let result = BackupSyncer.execute(plan: plan, store: fx.store, audit: fx.audit)
        #expect(result.succeeded)
        #expect(result.datesCorrectedCount == 2)
        #expect(result.copiedCount == 1)
        #expect(fx.archivedFiles() == ["IMG_0001.CR3.cos"]) // no identical duplicates archived
        for f in Fixture.files {
            #expect(try fx.same(f))
            let p = try #require(fm.attributesOfItem(atPath: fx.primary.appendingPathComponent(f).path)[.modificationDate] as? Date)
            let b = try #require(fm.attributesOfItem(atPath: fx.backup.appendingPathComponent(f).path)[.modificationDate] as? Date)
            #expect(abs(p.timeIntervalSince(b)) < 0.01)
        }
        #expect(fx.plan().isEmpty)
        let status = fx.check()
        #expect(status.isHashVerified && status.checksumPendingCount == 0)
    }

    @Test func hashingStopsMidFile() throws {
        let fx = try Fixture()
        defer { try? FileManager.default.removeItem(at: fx.tmp) }
        final class Counter: @unchecked Sendable { var n = 0 }
        let calls = Counter()
        #expect(throws: XXHash64.HashCancelled.self) {
            _ = try XXHash64.hashFile(fx.primary.appendingPathComponent(Fixture.files[2]), chunkSize: 1 << 20,
                                      shouldStop: { calls.n += 1; return calls.n > 2 })
        }
        #expect(calls.n == 3)
    }
}
