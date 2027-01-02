import Foundation
import Testing
@testable import ParityCore

@Suite("Verify all file types & wrap report accuracy (#131)")
struct BackupVerifyAllFilesTests {
    private func setMtime(_ url: URL, _ date: Date) throws {
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }

    @Test("Missing .mov, .nef and export are reported in both Sync and Verify Only modes")
    func missingNonCR3FilesReportedInSyncAndVerifyOnly() throws {
        let tmp = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fm = FileManager.default
        let old = Date().addingTimeInterval(-600)

        let primary = tmp.appendingPathComponent("Primary/Shoot", isDirectory: true)
        let backup = tmp.appendingPathComponent("Backup/Shoot", isDirectory: true)
        for dir in ["Capture", "Video", "Output", "Capture/CaptureOne/Cache"] {
            try fm.createDirectory(at: primary.appendingPathComponent(dir), withIntermediateDirectories: true)
        }
        try fm.createDirectory(at: backup.appendingPathComponent("Capture"), withIntermediateDirectories: true)

        // Present CR3 on both sides so CR3 coverage is 1/1.
        let cr3 = SyntheticCR3.make(.init(dateTimeOriginal: "2026:03:01 10:00:01", fileNumber: 1001, payloadSize: 128 << 10, seed: 7))
        let pCR3 = primary.appendingPathComponent("Capture/IMG_1001.CR3")
        let bCR3 = backup.appendingPathComponent("Capture/IMG_1001.CR3")
        try cr3.write(to: pCR3)
        try cr3.write(to: bCR3)
        try setMtime(pCR3, old)
        try setMtime(bCR3, old)

        // Missing non-CR3 files of different types: .mov, .nef, and export.
        let missingRelPaths = [
            "Video/A001.mov",
            "Capture/DSC_0001.nef",
            "Output/hero_export.jpg",
        ]
        for rel in missingRelPaths {
            let u = primary.appendingPathComponent(rel)
            try Data("payload for \(rel)".utf8).write(to: u)
            try setMtime(u, old)
        }

        // Settling file and excluded Capture One cache must NOT be reported as missing.
        let settling = primary.appendingPathComponent("Output/still_exporting.tif")
        try Data("writing...".utf8).write(to: settling)
        try setMtime(settling, Date()) // inside settleWindow (20 s)

        let cacheFile = primary.appendingPathComponent("Capture/CaptureOne/Cache/preview.cop")
        try Data("cache".utf8).write(to: cacheFile)
        try setMtime(cacheFile, old)

        let session = SessionRef(url: primary)
        let snapshot = ProjectScanner.scan(sessions: [session], store: nil)

        for mode in [BackupSyncMode.sync, BackupSyncMode.verifyOnly] {
            let dest = BackupDestination(
                primarySessionID: session.id,
                backupURL: backup,
                volumeName: "BackupDrive",
                syncMode: mode
            )
            let status = BackupVerifier.check(
                primary: snapshot,
                destination: dest,
                store: nil,
                verifyHash: true,
                settleWindow: 20
            )
            #expect(status.primaryCR3Count == 1)
            #expect(status.matchedCount == 1)
            #expect(status.missingCount == 0)
            #expect(status.fileMissingPaths == missingRelPaths.sorted())
            #expect(status.fileMissingCount == 3)
            #expect(status.fileOutOfDateCount == 0)
            // Missing files are reported separately from files waiting for a checksum.
            #expect(status.filePendingCount == 0)
            #expect(!status.isComplete)
            #expect(!status.isHashVerified)

            let notes = WrapNotes.format(project: snapshot, days: [], gaps: [], resolutions: [:], backups: [status])
            #expect(notes.contains("3 other files missing"))
            #expect(!notes.lowercased().contains("intact"))

            let md = WrapNotes.formatMarkdownReport(project: snapshot, days: [], gaps: [], resolutions: [:], backups: [status])
            #expect(md.contains("3 other files missing"))
            #expect(!md.contains("| Intact |"))
        }
    }

    @Test("A file deleted or altered on backup after verification is caught on the next lightweight check")
    func fileDeletedOrAlteredAfterVerificationIsReportedNextCheck() throws {
        let tmp = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fm = FileManager.default
        let old = Date().addingTimeInterval(-600)

        let primary = tmp.appendingPathComponent("Primary/Shoot", isDirectory: true)
        let backup = tmp.appendingPathComponent("Backup/Shoot", isDirectory: true)
        let store = try IndexStore(directory: tmp.appendingPathComponent("Store", isDirectory: true))
        for dir in ["Capture", "Video", "Output"] {
            try fm.createDirectory(at: primary.appendingPathComponent(dir), withIntermediateDirectories: true)
        }
        try fm.createDirectory(at: backup, withIntermediateDirectories: true)

        let cr3 = SyntheticCR3.make(.init(dateTimeOriginal: "2026:03:01 10:00:01", fileNumber: 2001, payloadSize: 128 << 10, seed: 9))
        try cr3.write(to: primary.appendingPathComponent("Capture/IMG_2001.CR3"))
        try Data("video bytes".utf8).write(to: primary.appendingPathComponent("Video/B001.mov"))
        try Data("export bytes".utf8).write(to: primary.appendingPathComponent("Output/final.jpg"))
        for rel in ["Capture/IMG_2001.CR3", "Video/B001.mov", "Output/final.jpg"] {
            try setMtime(primary.appendingPathComponent(rel), old)
        }

        let session = SessionRef(url: primary)
        let dest = BackupDestination(primarySessionID: session.id, backupURL: backup, volumeName: "Shuttle", syncMode: .sync)
        let plan = BackupPlanner.plan(primarySession: session, destination: dest, store: store, policy: BackupSyncPolicy(settleWindow: 0))
        let res = BackupSyncer.execute(plan: plan, store: store, audit: nil)
        #expect(res.succeeded && res.copiedCount == 3)

        let snap = ProjectScanner.scan(sessions: [session], store: store)
        let verified = BackupVerifier.check(primary: snap, destination: dest, store: store, verifyHash: true, settleWindow: 0)
        #expect(verified.isComplete && verified.isHashVerified)
        #expect(verified.fileCheckedCount == 2 && verified.fileMissingCount == 0 && verified.fileOutOfDateCount == 0)

        // Delete the verified video on the backup and alter the export's size.
        try fm.removeItem(at: backup.appendingPathComponent("Video/B001.mov"))
        try Data("truncated".utf8).write(to: backup.appendingPathComponent("Output/final.jpg"))

        // Next lightweight check (verifyHash: false — presence, size, date only) catches both immediately.
        let nextCheck = BackupVerifier.check(primary: snap, destination: dest, store: store, verifyHash: false, settleWindow: 0)
        #expect(!nextCheck.isComplete)
        #expect(nextCheck.fileMissingPaths == ["Video/B001.mov"])
        #expect(nextCheck.fileOutOfDatePaths == ["Output/final.jpg"])
        #expect(nextCheck.filePendingCount == 0)
    }

    @Test("Wrap reports never say Intact when there is a mismatch, read error, missing file, or whole-drive backup")
    func wrapReportsNeverSayIntactOnProblems() {
        let session = SessionRef(url: URL(fileURLWithPath: "/Sessions/ShootZ"))
        let snap = ProjectSnapshot(sessions: [session], files: [], scannedAt: Date(timeIntervalSince1970: 1_798_000_000))
        let dest = BackupDestination(primarySessionID: session.id, backupURL: URL(fileURLWithPath: "/Volumes/RAID/ShootZ"), volumeName: "RAID", syncMode: .sync)

        func baseStatus() -> BackupStatus {
            BackupStatus(
                destination: dest, isConnected: true, primaryCR3Count: 10, matchedCount: 10,
                missingCount: 0, damagedCount: 0, hashCheckedCount: 10, hashMismatchCount: 0, checkedAt: snap.scannedAt
            )
        }

        // 1. CR3 checksum mismatch
        var cr3Mismatch = baseStatus()
        cr3Mismatch.hashMismatchCount = 1
        // 2. Non-CR3 checksum mismatch
        var fileMismatch = baseStatus()
        fileMismatch.fileMismatchPaths = ["Video/A001.mov"]
        // 3. Read error during checksum verification
        var readError = baseStatus()
        readError.hashReadErrorCount = 2
        // 4. Whole-drive backup
        var wholeDrive = baseStatus()
        wholeDrive.isWholeDrive = true
        // 5. Out-of-date non-CR3 file
        var outOfDate = baseStatus()
        outOfDate.fileOutOfDatePaths = ["Output/print.tif"]

        for (label, status) in [
            ("cr3Mismatch", cr3Mismatch),
            ("fileMismatch", fileMismatch),
            ("readError", readError),
            ("wholeDrive", wholeDrive),
            ("outOfDate", outOfDate),
        ] {
            let md = WrapNotes.formatMarkdownReport(project: snap, days: [], gaps: [], resolutions: [:], backups: [status], generatedAt: snap.scannedAt)
            let plain = WrapNotes.format(project: snap, days: [], gaps: [], resolutions: [:], backups: [status])
            #expect(!md.contains("| Intact |"), "Markdown report wrongly said Intact for \(label): \(md)")
            #expect(!plain.lowercased().contains("intact"), "Plain wrap notes wrongly said intact for \(label): \(plain)")
        }
    }
}
