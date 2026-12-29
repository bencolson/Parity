import Foundation
import Testing
@testable import ParityCore

@Suite("Multi-drive fan-out durability & move-overlap parity (#67)")
struct Issue67RegressionTests {
    @Test func pathOverlapsMovesDetectsExactAncestorAndDescendantCollisions() {
        let dir = URL(fileURLWithPath: "/tmp/backup")
        let moves = [
            BackupSyncPlan.MoveItem(
                fromRelativePath: "Capture/SetA",
                toRelativePath: "Capture/SetA_Old",
                sourceURL: dir.appendingPathComponent("Capture/SetA_Old"),
                fromDestinationURL: dir.appendingPathComponent("Capture/SetA"),
                toDestinationURL: dir.appendingPathComponent("Capture/SetA_Old"),
                size: 1024,
                sourceMtime: 0,
                frameKey: nil,
                isCaseOnlyRename: false
            )
        ]

        // Exact match with move source or destination
        #expect(BackupSyncer.pathOverlapsMoves("Capture/SetA", moves: moves))
        #expect(BackupSyncer.pathOverlapsMoves("Capture/SetA_Old", moves: moves))
        // Descendant of moved path (e.g., file↔directory swap where SetA became a folder)
        #expect(BackupSyncer.pathOverlapsMoves("Capture/SetA/IMG_0001.CR3", moves: moves))
        // Case-insensitive match
        #expect(BackupSyncer.pathOverlapsMoves("capture/seta/img_0001.cr3", moves: moves))
        // Unrelated sibling path is safe for fan-out
        #expect(!BackupSyncer.pathOverlapsMoves("Capture/SetB/IMG_0001.CR3", moves: moves))
        #expect(!BackupSyncer.pathOverlapsMoves("Capture/SetA2/IMG_0001.CR3", moves: moves))
    }

    @Test func fanoutDeferredCopySucceedsAfterFileToDirectorySwapMove() throws {
        let root = try TempDir.make()
        let primary = root.appendingPathComponent("Primary")
        let destA = root.appendingPathComponent("DestA")
        let destB = root.appendingPathComponent("DestB")
        let fm = FileManager.default
        for d in [primary, destA, destB] {
            try fm.createDirectory(at: d.appendingPathComponent("Capture"), withIntermediateDirectories: true)
        }

        // Initial state on both backups: a file sits at Capture/Look1 (large enough for fan-out).
        let past = Date().addingTimeInterval(-30)
        let oldData = Data(repeating: 0xAA, count: 3 << 20)
        for d in [destA, destB] {
            let u = d.appendingPathComponent("Capture/Look1")
            try oldData.write(to: u)
            try fm.setAttributes([.modificationDate: past], ofItemAtPath: u.path)
        }

        // New primary state: Look1 was moved to Capture/Look1_Old, and Capture/Look1 is now a directory
        // holding a new 3 MiB file. Fan-out must defer Capture/Look1/NewShot.bin until after Phase 1 moves.
        let primaryOld = primary.appendingPathComponent("Capture/Look1_Old")
        try oldData.write(to: primaryOld)
        try fm.setAttributes([.modificationDate: past], ofItemAtPath: primaryOld.path)
        try fm.createDirectory(at: primary.appendingPathComponent("Capture/Look1"), withIntermediateDirectories: true)
        let newData = Data(repeating: 0xBB, count: 3 << 20)
        let primaryNew = primary.appendingPathComponent("Capture/Look1/NewShot.bin")
        try newData.write(to: primaryNew)
        try fm.setAttributes([.modificationDate: past], ofItemAtPath: primaryNew.path)

        let session = SessionRef(url: primary)
        let makeDest = { (id: String, url: URL) in
            BackupDestination(primarySessionID: session.id, backupURL: url, volumeName: id, syncMode: .sync)
        }
        let dA = makeDest("DestA", destA)
        let dB = makeDest("DestB", destB)
        let planA = BackupPlanner.plan(primarySession: session, destination: dA, store: nil, policy: BackupSyncPolicy())
        let planB = BackupPlanner.plan(primarySession: session, destination: dB, store: nil, policy: BackupSyncPolicy())

        let results = BackupSyncer.executeFanout(
            plans: [planA, planB],
            store: nil,
            audit: nil,
            allowSubstantialChangesFor: [dA.id, dB.id]
        )

        #expect(results.count == 2)
        for res in results {
            #expect(res.succeeded, "Expected fan-out sync to succeed, errors: \(res.errors.joined(separator: "; "))")
        }
        for d in [destA, destB] {
            #expect(try Data(contentsOf: d.appendingPathComponent("Capture/Look1_Old")) == oldData)
            #expect(try Data(contentsOf: d.appendingPathComponent("Capture/Look1/NewShot.bin")) == newData)
        }
    }
}
