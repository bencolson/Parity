import Foundation
import Testing
@testable import ParityCore

@Suite("Backup-only capture protection (#60)")
struct Issue60RegressionTests {
    @Test func samePathCR3OverwriteOfUniqueBackupCaptureHoldsSync() throws {
        let root = try TempDir.make()
        let primary = root.appendingPathComponent("Primary")
        let backup = root.appendingPathComponent("Backup")
        let fm = FileManager.default
        let past = Date().addingTimeInterval(-30)

        for d in [primary, backup] {
            try fm.createDirectory(at: d.appendingPathComponent("Capture"), withIntermediateDirectories: true)
        }

        // Primary has frame K2 at Capture/IMG_0001.CR3; backup holds unique frame K1 at the exact same path.
        let k1 = SyntheticCR3.make(.init(dateTimeOriginal: "2026:06:01 10:00:01", fileNumber: 1000001, payloadSize: 64 << 10, seed: 1))
        let k2 = SyntheticCR3.make(.init(dateTimeOriginal: "2026:06:01 11:00:01", fileNumber: 1000002, payloadSize: 80 << 10, seed: 2))

        let primaryURL = primary.appendingPathComponent("Capture/IMG_0001.CR3")
        let backupURL = backup.appendingPathComponent("Capture/IMG_0001.CR3")
        try k2.write(to: primaryURL)
        try k1.write(to: backupURL)
        try fm.setAttributes([.modificationDate: past], ofItemAtPath: primaryURL.path)
        try fm.setAttributes([.modificationDate: past.addingTimeInterval(-60)], ofItemAtPath: backupURL.path)

        let session = SessionRef(url: primary)
        let dest = BackupDestination(primarySessionID: session.id, backupURL: backup, volumeName: "Backup", syncMode: .sync)
        let plan = BackupPlanner.plan(primarySession: session, destination: dest, store: nil, policy: BackupSyncPolicy())

        #expect(plan.backupOnlyCaptureOverwrites.count == 1)
        #expect(plan.requiresBackupOnlyConfirmation)
        #expect(plan.requiresConfirmation)

        // Unapproved execution must block and leave K1 untouched on backup.
        let blocked = BackupSyncer.execute(plan: plan, store: nil, audit: nil)
        #expect(blocked.backupOnlyBlocked)
        #expect(try Data(contentsOf: backupURL) == k1)

        // Explicit approval covering the plan allows the overwrite.
        let approved = BackupSyncer.execute(plan: plan, store: nil, audit: nil, approval: BackupSyncApproval(plan: plan))
        #expect(approved.succeeded)
        #expect(try Data(contentsOf: backupURL) == k2)
    }

    @Test func nonCR3CameraClipAbsentFromManifestIsHeldAsBackupOnlyWhileDeletedSyncedClipIsNot() throws {
        let root = try TempDir.make()
        let primary = root.appendingPathComponent("Primary")
        let backup = root.appendingPathComponent("Backup")
        let fm = FileManager.default
        let past = Date().addingTimeInterval(-30)

        for d in [primary, backup] {
            try fm.createDirectory(at: d.appendingPathComponent("Capture"), withIntermediateDirectories: true)
        }

        let store = try IndexStore(directory: root)
        let session = SessionRef(url: primary)
        let dest = BackupDestination(primarySessionID: session.id, backupURL: backup, volumeName: "Backup", syncMode: .sync)

        // 1. Sync a video clip from primary -> backup so it enters the manifest, then delete it from primary.
        let syncedClip = Data(repeating: 0x11, count: 16 << 10)
        let primaryClipURL = primary.appendingPathComponent("Capture/A001.MP4")
        try syncedClip.write(to: primaryClipURL)
        try fm.setAttributes([.modificationDate: past], ofItemAtPath: primaryClipURL.path)

        let initialPlan = BackupPlanner.plan(primarySession: session, destination: dest, store: store, policy: BackupSyncPolicy())
        let initialRes = BackupSyncer.execute(plan: initialPlan, store: store, audit: nil)
        #expect(initialRes.succeeded)

        try fm.removeItem(at: primaryClipURL)
        let deletePlan = BackupPlanner.plan(primarySession: session, destination: dest, store: store, policy: BackupSyncPolicy())
        #expect(deletePlan.archives.map(\.relativePath) == ["Capture/A001.MP4"])
        #expect(!deletePlan.requiresBackupOnlyConfirmation, "Previously synced clip deleted from primary should not trigger backup-only hold")

        // 2. Drop an unsynced camera clip directly onto the backup (not in manifest).
        let backupOnlyClip = Data(repeating: 0x22, count: 16 << 10)
        let backupOnlyURL = backup.appendingPathComponent("Capture/B002.MOV")
        try backupOnlyClip.write(to: backupOnlyURL)
        try fm.setAttributes([.modificationDate: past], ofItemAtPath: backupOnlyURL.path)

        let holdPlan = BackupPlanner.plan(primarySession: session, destination: dest, store: store, policy: BackupSyncPolicy())
        #expect(holdPlan.backupOnlyCaptureArchives.map(\.relativePath) == ["Capture/B002.MOV"])
        #expect(holdPlan.requiresBackupOnlyConfirmation)
    }
}
