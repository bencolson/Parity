import Foundation
import Testing
@testable import ParityCore

@Suite("Commit pipeline")
struct CommitPipelineTests {
    @Test("A job submitted after waitAll still runs")
    func lateJobRuns() {
        let thread = SerialJobThread(name: "test.serial", maxQueued: 2)
        let lock = NSLock()
        var ran: [Int] = []
        for i in 0..<3 { thread.submit { lock.lock(); ran.append(i); lock.unlock() } }
        thread.waitAll()
        thread.submit { lock.lock(); ran.append(3); lock.unlock() }
        thread.waitAll()
        #expect(ran == [0, 1, 2, 3])
    }

    @Test("A failed commit removes a scratch file but keeps a resumable partial")
    func failedCommitCleansScratchOnly() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("parity-commit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("A.CR3")
        let data = Data(repeating: 7, count: 4096)
        try data.write(to: source)
        let dest = dir.appendingPathComponent("backup/A.CR3")
        try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: dest)

        struct ArchiveFailed: Error {}
        for name in [".A.CR3.1234abcd.parity-tmp", "A.CR3.parity-part"] {
            let tmp = dest.deletingLastPathComponent().appendingPathComponent(name)
            try data.write(to: tmp)
            let item = BackupSyncPlan.CopyItem(
                relativePath: "A.CR3", sourceURL: source, destinationURL: dest,
                sourceSize: UInt64(data.count), sourceMtime: 0, sourceInode: nil,
                isOverwrite: true, isSQLiteSessionDB: false, isCR3: false, frameKey: nil,
                bytesRemaining: UInt64(data.count)
            )
            let job = PipelinedVerifier.PendingCommit(
                item: item, tmpURL: tmp, expectedHash: XXHash64.hash(data),
                copiedBytes: UInt64(data.count), resumeModeWasZeroReread: false, resumeModeWasStride: false,
                sourceMtime: nil, archiveExisting: { _ in throw ArchiveFailed() }
            )
            let profile = BackupVolumeProfile.probe(at: dir)
            let outcome = PipelinedVerifier.verifyAndCommit(
                job, profile: profile, tuning: profile.tuningProfile(), destinationID: "d", store: nil
            )
            guard case .failure = outcome else { Issue.record("commit should fail"); continue }
            let kept = FileManager.default.fileExists(atPath: tmp.path)
            #expect(kept == name.hasSuffix(".parity-part"), "\(name)")
            #expect(FileManager.default.fileExists(atPath: dest.path))
        }
    }
}
