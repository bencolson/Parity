import Foundation
import Testing
@testable import ParityCore

@Suite("Backup _Parity archive rotation & reclamation")
struct BackupArchiveReclaimerTests {
    @Test func rotatesOldestEligibleFilesFirstAndRefusesUniqueRAWsAndVideos() throws {
        let root = try TempDir.make()
        let primary = root.appendingPathComponent("Primary")
        let backup = root.appendingPathComponent("Backup")
        let archive = backup.appendingPathComponent("_Parity")
        let fm = FileManager.default

        let capture = primary.appendingPathComponent("Capture")
        let trash = primary.appendingPathComponent("Trash")
        let oldRun = archive.appendingPathComponent("2026-10-01_100000")
        let newerRun = archive.appendingPathComponent("2026-10-02_100000")
        let logsDir = archive.appendingPathComponent("Logs")
        let dbHistDir = archive.appendingPathComponent("Session Database History")
        for d in [capture, trash, oldRun, newerRun, logsDir, dbHistDir] {
            try fm.createDirectory(at: d, withIntermediateDirectories: true)
        }

        // 1. Unique CR3 in oldRun (no copy in primary Capture/Selects) -> MUST BE PROTECTED.
        let uniqueCR3 = SyntheticCR3.make(.init(dateTimeOriginal: "2026:10:01 10:00:01", fileNumber: 1000001, payloadSize: 64 << 10, seed: 1))
        let uniqueCR3URL = oldRun.appendingPathComponent("Capture/UNIQUE_0001.CR3")
        try fm.createDirectory(at: uniqueCR3URL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try uniqueCR3.write(to: uniqueCR3URL)

        // 2. CR3 whose only primary copy is in Trash -> MUST STILL BE PROTECTED (Capture/Selects only).
        let trashedCR3 = SyntheticCR3.make(.init(dateTimeOriginal: "2026:10:01 10:00:02", fileNumber: 1000002, payloadSize: 64 << 10, seed: 2))
        try trashedCR3.write(to: trash.appendingPathComponent("TRASHED_0002.CR3"))
        let trashedArchiveURL = oldRun.appendingPathComponent("Capture/TRASHED_0002.CR3")
        try trashedCR3.write(to: trashedArchiveURL)

        // 3. CR3 with an intact (renamed) copy in primary Capture -> ELIGIBLE for rotation.
        let coveredCR3 = SyntheticCR3.make(.init(dateTimeOriginal: "2026:10:01 10:00:03", fileNumber: 1000003, payloadSize: 64 << 10, seed: 3))
        try coveredCR3.write(to: capture.appendingPathComponent("RENAMED_HERO_0003.CR3"))
        let coveredArchiveURL = oldRun.appendingPathComponent("Capture/IMG_0003.CR3")
        try coveredCR3.write(to: coveredArchiveURL)

        // 4. Unique MP4 video in oldRun (absent from primary) -> MUST BE PROTECTED.
        let uniqueVideo = Data(repeating: 0xAA, count: 120_000)
        let uniqueVideoURL = oldRun.appendingPathComponent("Capture/UNIQUE_CLIP.MP4")
        try uniqueVideo.write(to: uniqueVideoURL)

        // 5. Renamed MP4 video still in primary Capture (same size + quickHash) -> ELIGIBLE for rotation.
        let coveredVideo = Data(repeating: 0xBB, count: 100_000)
        try coveredVideo.write(to: capture.appendingPathComponent("RENAMED_CLIP.MP4"))
        let coveredVideoURL = oldRun.appendingPathComponent("Capture/ORIGINAL_CLIP.MP4")
        try coveredVideo.write(to: coveredVideoURL)

        // 6. Old export TIFF (150 KB) and newer export TIFF (200 KB) -> ELIGIBLE, oldest first.
        let oldExport = Data(repeating: 0xCC, count: 150_000)
        let oldExportURL = oldRun.appendingPathComponent("Output/OLD_EXPORT.tif")
        try fm.createDirectory(at: oldExportURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try oldExport.write(to: oldExportURL)

        let newExport = Data(repeating: 0xDD, count: 200_000)
        let newExportURL = newerRun.appendingPathComponent("Output/NEW_EXPORT.tif")
        try fm.createDirectory(at: newExportURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try newExport.write(to: newExportURL)

        // 7. Logs & Session Database History -> NEVER touched.
        let logURL = logsDir.appendingPathComponent("2026-10-01.txt")
        try Data("log".utf8).write(to: logURL)
        let dbHistURL = dbHistDir.appendingPathComponent("Shoot 2026-10-01_100000.cosessiondb")
        try Data("db".utf8).write(to: dbHistURL)

        // Ask to reclaim only 200 KB: should take oldest eligible files (coveredCR3 + coveredVideo + oldExport)
        // and STOP before touching newerRun's NEW_EXPORT.tif!
        let plan = BackupArchiveReclaimer.plan(
            primaryRoot: primary,
            backupRoot: backup,
            destinationID: "dest-1",
            volumeName: "RR_A",
            targetBytesToFree: 200_000,
            store: nil
        )

        #expect(plan.protectedCount == 3) // uniqueCR3, trashedCR3, uniqueVideo
        #expect(plan.satisfiesTarget)
        #expect(!plan.entriesToRemove.contains { $0.url == uniqueCR3URL })
        #expect(!plan.entriesToRemove.contains { $0.url == trashedArchiveURL })
        #expect(!plan.entriesToRemove.contains { $0.url == uniqueVideoURL })
        #expect(!plan.entriesToRemove.contains { $0.url == newExportURL }, "Should stop once targetBytesToFree is met")

        let res = BackupArchiveReclaimer.execute(plan: plan, audit: nil)
        #expect(res.succeeded)
        #expect(res.bytesFreed >= 200_000)

        // Protected captures, newer archive, logs, and DB history all remain intact.
        #expect(fm.fileExists(atPath: uniqueCR3URL.path))
        #expect(fm.fileExists(atPath: trashedArchiveURL.path))
        #expect(fm.fileExists(atPath: uniqueVideoURL.path))
        #expect(fm.fileExists(atPath: newExportURL.path))
        #expect(fm.fileExists(atPath: logURL.path))
        #expect(fm.fileExists(atPath: dbHistURL.path))
    }

    /// A session with two archived CR3s and an archived MP4, each with a master copy in Capture, so
    /// all three are eligible when planned.
    private final class Fixture {
        let root: URL
        let primary: URL, backup: URL, capture: URL, trash: URL, run: URL
        let cr3A: URL, cr3B: URL, video: URL
        let masterA: URL, masterB: URL, masterVideo: URL

        init() throws {
            root = try TempDir.make()
            primary = root.appendingPathComponent("Primary")
            backup = root.appendingPathComponent("Backup")
            capture = primary.appendingPathComponent("Capture")
            trash = primary.appendingPathComponent("Trash")
            run = backup.appendingPathComponent("_Parity/2026-10-01_100000/Capture")
            let fm = FileManager.default
            for d in [capture, trash, run] { try fm.createDirectory(at: d, withIntermediateDirectories: true) }

            let a = SyntheticCR3.make(.init(dateTimeOriginal: "2026:10:01 10:00:01", fileNumber: 2000001, payloadSize: 64 << 10, seed: 11))
            let b = SyntheticCR3.make(.init(dateTimeOriginal: "2026:10:01 10:00:02", fileNumber: 2000002, payloadSize: 64 << 10, seed: 12))
            let clip = Data(repeating: 0xEE, count: 90_000)
            masterA = capture.appendingPathComponent("IMG_0001.CR3"); try a.write(to: masterA)
            masterB = capture.appendingPathComponent("IMG_0002.CR3"); try b.write(to: masterB)
            masterVideo = capture.appendingPathComponent("CLIP.MP4"); try clip.write(to: masterVideo)
            cr3A = run.appendingPathComponent("IMG_0001.CR3"); try a.write(to: cr3A)
            cr3B = run.appendingPathComponent("IMG_0002.CR3"); try b.write(to: cr3B)
            video = run.appendingPathComponent("CLIP.MP4"); try clip.write(to: video)
        }

        deinit {
            try? FileManager.default.removeItem(at: root)
        }

        func plan() -> ArchiveReclaimPlan {
            BackupArchiveReclaimer.plan(primaryRoot: primary, backupRoot: backup, destinationID: "dest-1",
                                        volumeName: "RR_A", targetBytesToFree: 0, store: nil)
        }
    }

    @Test("A frame deleted from the session after the plan keeps its archived copy")
    func masterDeletedAfterPlan() throws {
        let f = try Fixture()
        let plan = f.plan()
        #expect(plan.entriesToRemove.count == 3)

        // While the confirmation is on screen, the master frame goes.
        try FileManager.default.removeItem(at: f.masterA)

        let res = BackupArchiveReclaimer.execute(plan: plan, audit: nil)
        #expect(res.skippedChangedCount == 1)
        #expect(res.removedCount == 2)
        #expect(FileManager.default.fileExists(atPath: f.cr3A.path), "Its archived copy may be the last one left")
        #expect(!FileManager.default.fileExists(atPath: f.cr3B.path))
    }

    @Test("A frame moved to the session's Trash after the plan keeps its archived copy")
    func masterTrashedAfterPlan() throws {
        let f = try Fixture()
        let plan = f.plan()
        try FileManager.default.moveItem(at: f.masterB, to: f.trash.appendingPathComponent("IMG_0002.CR3"))
        try FileManager.default.removeItem(at: f.masterVideo)

        let res = BackupArchiveReclaimer.execute(plan: plan, audit: nil)
        #expect(res.skippedChangedCount == 2)
        #expect(FileManager.default.fileExists(atPath: f.cr3B.path))
        #expect(FileManager.default.fileExists(atPath: f.video.path))
        #expect(!FileManager.default.fileExists(atPath: f.cr3A.path))
    }

    @Test("An archived file that changed after the plan is left alone")
    func archivedFileChangedAfterPlan() throws {
        let f = try Fixture()
        let plan = f.plan()
        // Same name, different content and size: not what was confirmed.
        try Data(repeating: 0x11, count: 1234).write(to: f.video)

        let res = BackupArchiveReclaimer.execute(plan: plan, audit: nil)
        #expect(res.skippedChangedCount == 1)
        #expect(FileManager.default.fileExists(atPath: f.video.path))
    }

    @Test("Execution never deletes more than was confirmed, even if more became eligible")
    func neverMoreThanConfirmed() throws {
        let f = try Fixture()
        var plan = f.plan()
        // Confirm only one file.
        plan.entriesToRemove = plan.entriesToRemove.filter { $0.url.lastPathComponent == "IMG_0001.CR3" }
        // A new eligible export arrives in the archive after the plan.
        let export = f.backup.appendingPathComponent("_Parity/2026-10-01_100000/Output/NEW.tif")
        try FileManager.default.createDirectory(at: export.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0x22, count: 5000).write(to: export)

        let res = BackupArchiveReclaimer.execute(plan: plan, audit: nil)
        #expect(res.removedCount == 1)
        #expect(!FileManager.default.fileExists(atPath: f.cr3A.path))
        #expect(FileManager.default.fileExists(atPath: f.cr3B.path))
        #expect(FileManager.default.fileExists(atPath: f.video.path))
        #expect(FileManager.default.fileExists(atPath: export.path))
    }

    @Test("Same size, head and tail but different middle keeps archived CR3 and video and flags mismatch (#135)")
    func midFileDifferenceProtectsCR3AndVideo() throws {
        let root = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default

        let primary = root.appendingPathComponent("Primary")
        let backup = root.appendingPathComponent("Backup")
        let capture = primary.appendingPathComponent("Capture")
        let run = backup.appendingPathComponent("_Parity/2026-10-01_100000/Capture")
        for d in [capture, run] { try fm.createDirectory(at: d, withIntermediateDirectories: true) }

        // 256 KiB CR3: mutate bytes right in the middle of the payload (leaving header/FrameKey/head/tail intact).
        let cr3Orig = SyntheticCR3.make(.init(dateTimeOriginal: "2026:10:01 12:00:01", fileNumber: 3000001, payloadSize: 256 << 10, seed: 21))
        var cr3Damaged = cr3Orig
        cr3Damaged[cr3Damaged.count / 2] ^= 0xFF
        try cr3Damaged.write(to: capture.appendingPathComponent("IMG_0001.CR3"))
        let archCR3 = run.appendingPathComponent("IMG_0001.CR3")
        try cr3Orig.write(to: archCR3)

        // 256 KiB MP4: first 64 KiB and last 64 KiB identical (so quickHash matches!), middle byte flipped.
        let vidOrig = Data(repeating: 0x42, count: 256 << 10)
        var vidDamaged = vidOrig
        vidDamaged[128 << 10] ^= 0xFF
        try vidDamaged.write(to: capture.appendingPathComponent("CLIP.MP4"))
        let archVid = run.appendingPathComponent("CLIP.MP4")
        try vidOrig.write(to: archVid)

        // Control: true full-content match CR3 can still be reclaimed.
        let cr3Good = SyntheticCR3.make(.init(dateTimeOriginal: "2026:10:01 12:00:02", fileNumber: 3000002, payloadSize: 256 << 10, seed: 22))
        try cr3Good.write(to: capture.appendingPathComponent("IMG_0002.CR3"))
        let archGood = run.appendingPathComponent("IMG_0002.CR3")
        try cr3Good.write(to: archGood)

        let plan = BackupArchiveReclaimer.plan(
            primaryRoot: primary, backupRoot: backup, destinationID: "dest-1",
            volumeName: "RR_A", targetBytesToFree: 0, store: nil
        )
        #expect(plan.protectedCount == 2)
        #expect(plan.mismatchedCaptures.count == 2)
        #expect(plan.entriesToRemove.map { $0.url.lastPathComponent } == ["IMG_0002.CR3"])

        let res = BackupArchiveReclaimer.execute(plan: plan, audit: nil)
        #expect(res.removedCount == 1)
        #expect(res.mismatchedCaptures.count == 2)
        #expect(fm.fileExists(atPath: archCR3.path), "Archived CR3 must be kept when session copy differs mid-file")
        #expect(fm.fileExists(atPath: archVid.path), "Archived video must be kept when session copy differs mid-file")
        #expect(!fm.fileExists(atPath: archGood.path), "True full match can still be reclaimed")
    }

    @Test("Archived JPEG, HEIF, TIFF, CRW, and RWL with no session copy are protected (#135)")
    func protectsExpandedCaptureFormats() throws {
        let root = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default

        let primary = root.appendingPathComponent("Primary")
        let backup = root.appendingPathComponent("Backup")
        let capture = primary.appendingPathComponent("Capture")
        let archCapture = backup.appendingPathComponent("_Parity/2026-10-01_100000/Capture")
        let archOutput = backup.appendingPathComponent("_Parity/2026-10-01_100000/Output")
        for d in [capture, archCapture, archOutput] { try fm.createDirectory(at: d, withIntermediateDirectories: true) }

        let protectedNames = ["A.JPG", "B.HEIF", "C.TIF", "D.CRW", "E.RWL"]
        for name in protectedNames {
            try Data(repeating: 0x77, count: 16_000).write(to: archCapture.appendingPathComponent(name))
        }
        // An export TIFF in Output/ is unprotected and listed in unprotectedEntries.
        let exportURL = archOutput.appendingPathComponent("EXPORT.tif")
        try Data(repeating: 0x88, count: 8_000).write(to: exportURL)

        let plan = BackupArchiveReclaimer.plan(
            primaryRoot: primary, backupRoot: backup, destinationID: "dest-1",
            volumeName: "RR_A", targetBytesToFree: 0, store: nil
        )
        #expect(plan.protectedCount == 5)
        #expect(plan.entriesToRemove.map { $0.url.lastPathComponent } == ["EXPORT.tif"])
        #expect(plan.unprotectedEntries.map { $0.url.lastPathComponent } == ["EXPORT.tif"])

        let res = BackupArchiveReclaimer.execute(plan: plan, audit: nil)
        #expect(res.removedCount == 1)
        #expect(!fm.fileExists(atPath: exportURL.path))
        for name in protectedNames {
            #expect(fm.fileExists(atPath: archCapture.appendingPathComponent(name).path), "\(name) must stay protected")
        }
    }
}
