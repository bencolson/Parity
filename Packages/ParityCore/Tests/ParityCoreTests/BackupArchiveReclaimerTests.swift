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
}
