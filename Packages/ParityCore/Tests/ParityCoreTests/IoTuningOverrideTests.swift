import Foundation
import Testing
@testable import ParityCore

@Suite("Sync tuning overrides")
struct IoTuningOverrideTests {
    @Test func automaticKeepsTheDriveProfileAndChoicesReplaceOnlyTheirPart() {
        let auto = IoTuningProfile(slabBytes: 16 << 20, smallFileWorkers: 1, pipelineVerification: false)
        #expect(IoTuningOverrides().applied(to: auto) == auto)

        let tuned = IoTuningOverrides(smallFileWorkers: 4, slabBytes: 2 << 20).applied(to: auto)
        #expect(tuned.smallFileWorkers == 4 && tuned.slabBytes == 2 << 20)
        #expect(tuned.smallFileFlushBatch == auto.smallFileFlushBatch && !tuned.pipelineVerification)

        // Files that can resume never go down the small-file path, which can't.
        let limit = IoTuningOverrides(smallFileThresholdBytes: 1 << 30).applied(to: auto).smallFileThresholdBytes
        #expect(limit == BackupSyncPolicy().resumableThresholdBytes)
    }

    @Test(arguments: [
        IoTuningOverrides(smallFileThresholdBytes: 512 << 10, smallFileWorkers: 1, smallFileFlushBatch: 16, slabBytes: 2 << 20, pipelineVerification: false),
        IoTuningOverrides(smallFileThresholdBytes: 4 << 20, smallFileWorkers: 12, smallFileFlushBatch: 256, slabBytes: 32 << 20, pipelineVerification: true),
    ])
    func everyFileIsCopiedIntactAtEitherExtreme(tuning: IoTuningOverrides) throws {
        let tmp = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fm = FileManager.default
        let primary = tmp.appendingPathComponent("Primary/Shoot"), capture = primary.appendingPathComponent("Capture")
        let backups = ["A", "B"].map { tmp.appendingPathComponent("\($0)/Shoot") }
        for dir in [capture] + backups { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }
        // Either side of each limit, plus one over 32 MB so the chosen block size is used.
        var sizes = [1, 511 << 10, 512 << 10, 3 << 20, (4 << 20) - 1, 4 << 20, 33 << 20]
        sizes += Array(repeating: 4_000, count: 40)
        for (i, size) in sizes.enumerated() {
            let url = capture.appendingPathComponent("f\(i).bin")
            var data = Data(count: size)
            data.withUnsafeMutableBytes { arc4random_buf($0.baseAddress, size) }
            try data.write(to: url)
            try fm.setAttributes([.modificationDate: Date().addingTimeInterval(-600)], ofItemAtPath: url.path)
        }
        let session = SessionRef(url: primary)
        var policy = BackupSyncPolicy(settleWindow: 0)
        policy.tuning = tuning
        let plans = backups.map {
            BackupPlanner.plan(primarySession: session, destination: .init(primarySessionID: session.id, backupURL: $0, volumeName: $0.path, syncMode: .sync), store: nil, policy: policy)
        }
        // One drive on its own, then both through the shared-read path.
        let single = BackupSyncer.execute(plan: plans[0], store: nil, audit: nil)
        #expect(single.errors.isEmpty && single.copiedCount == sizes.count)
        try fm.removeItem(at: backups[0].appendingPathComponent("Capture"))
        let both = BackupSyncer.executeFanout(plans: plans, store: nil, audit: nil)
        #expect(both.count == 2 && both.allSatisfy { $0.errors.isEmpty && $0.copiedCount == sizes.count })
        for backup in backups {
            for i in sizes.indices {
                #expect(fm.contentsEqual(atPath: capture.appendingPathComponent("f\(i).bin").path,
                                         andPath: backup.appendingPathComponent("Capture/f\(i).bin").path))
            }
        }
    }
}
