import Foundation
import Testing
@testable import ParityCore

@Suite("Preflight, WriteSpeed, and TransferLog fixes (#76)")
struct Issue76RegressionTests {
    @Test func validateEntryCatchesMultiExtensionDOSNamesAndControlChars() {
        let exfat = BackupVolumeProfile(filesystemType: "exfat")
        #expect(exfat.validateEntry(relativePath: "Capture/CON.tar.gz", size: 100) != nil)
        #expect(exfat.validateEntry(relativePath: "Capture/NUL.backup.cr3", size: 100) != nil)
        #expect(exfat.validateEntry(relativePath: "Capture/bad\u{0007}name.cr3", size: 100) != nil)
        #expect(exfat.validateEntry(relativePath: "Capture/normal.tar.gz", size: 100) == nil)
    }

    @Test func writeSpeedRecorderDetectsSingleLongStallPromptly() {
        let rec = WriteSpeedRecorder(freeBytes: nil, driveID: "SSD-1", usual: 400)
        // A single 35-second stalled write of 10 MB (~0.3 MB/s) should emit enough slow samples to alert immediately.
        rec.add(bytes: 10_000_000, seconds: 35.0)
        #expect(rec.slowDrive != nil)
        #expect((rec.slowDrive?.speed ?? 999) < 5)
    }

    @Test func backupPlannerRejectsUnwritableDestinationBeforeCopying() throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("parity-ro-\(UUID().uuidString)", isDirectory: true)
        defer {
            try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tmp.appendingPathComponent("Backup").path)
            try? fm.removeItem(at: tmp)
        }
        let primary = tmp.appendingPathComponent("ShootA", isDirectory: true)
        let backup = tmp.appendingPathComponent("Backup", isDirectory: true)
        try fm.createDirectory(at: primary, withIntermediateDirectories: true)
        try fm.createDirectory(at: backup, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: primary.appendingPathComponent("note.txt"))
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: backup.path)

        let session = SessionRef(url: primary)
        let dest = BackupDestination(primarySessionID: session.id, backupURL: backup, volumeName: "ReadOnly")
        let plan = BackupPlanner.plan(primarySession: session, destination: dest, store: nil)
        if case .permissionDenied = plan.preflightIssue {
            // Expected
        } else {
            Issue.record("Expected .permissionDenied for read-only destination, got \(String(describing: plan.preflightIssue))")
        }
    }

    @Test func backupVerifierPopulatesHasArchiveFlagOffMainActor() throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("parity-archive-flag-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tmp) }
        let primary = tmp.appendingPathComponent("ShootA", isDirectory: true)
        let backup = tmp.appendingPathComponent("BackupA", isDirectory: true)
        try fm.createDirectory(at: primary, withIntermediateDirectories: true)
        try fm.createDirectory(at: backup, withIntermediateDirectories: true)

        let session = SessionRef(url: primary)
        let snapshot = ProjectSnapshot(sessions: [session], files: [], scannedAt: Date())
        let dest = BackupDestination(primarySessionID: session.id, backupURL: backup, volumeName: "BackupA")

        let before = BackupVerifier.check(primary: snapshot, destination: dest, store: nil, verifyHash: false)
        #expect(!before.hasArchive)

        try fm.createDirectory(at: backup.appendingPathComponent(BackupExclusions.archiveFolderName), withIntermediateDirectories: true)
        let after = BackupVerifier.check(primary: snapshot, destination: dest, store: nil, verifyHash: false)
        #expect(after.hasArchive)
    }
}
