import Foundation
import Testing
@testable import ParityCore

@Suite("Low space warnings & wrap report")
struct LowSpaceAndWrapReportTests {
    @Test func volumeSpaceThresholdsScaleSafelyAcrossSmallAndLargeDrives() {
        // 126 TB RAID: capped at 50 GB warning and 10 GB critical, so 9 TB free is completely ok.
        let raidTotal: UInt64 = 126_000_000_000_000
        #expect(VolumeSpaceStatus.warningThreshold(forTotalBytes: raidTotal) == 50_000_000_000)
        #expect(VolumeSpaceStatus.criticalThreshold(forTotalBytes: raidTotal) == 10_000_000_000)
        #expect(VolumeSpaceStatus.assess(availableBytes: 9_000_000_000_000, totalBytes: raidTotal).severity == .ok)
        #expect(VolumeSpaceStatus.assess(availableBytes: 40_000_000_000, totalBytes: raidTotal).severity == .low)
        #expect(VolumeSpaceStatus.assess(availableBytes: 8_000_000_000, totalBytes: raidTotal).severity == .critical)

        // Small 200 GB SSD: 10% = 20 GB warning, 4% = 8 GB critical.
        let smallTotal: UInt64 = 200_000_000_000
        #expect(VolumeSpaceStatus.warningThreshold(forTotalBytes: smallTotal) == 20_000_000_000)
        #expect(VolumeSpaceStatus.criticalThreshold(forTotalBytes: smallTotal) == 8_000_000_000)
        #expect(VolumeSpaceStatus.assess(availableBytes: 30_000_000_000, totalBytes: smallTotal).severity == .ok)
        #expect(VolumeSpaceStatus.assess(availableBytes: 15_000_000_000, totalBytes: smallTotal).severity == .low)
        #expect(VolumeSpaceStatus.assess(availableBytes: 5_000_000_000, totalBytes: smallTotal).severity == .critical)

        let ok = VolumeSpaceStatus.assess(availableBytes: 100_000_000_000, totalBytes: smallTotal)
        #expect(ok.warningText == nil)
        let low = VolumeSpaceStatus.assess(availableBytes: 15_000_000_000, totalBytes: smallTotal)
        #expect(low.warningText?.hasPrefix("Low space — ") == true)
        let crit = VolumeSpaceStatus.assess(availableBytes: 5_000_000_000, totalBytes: smallTotal)
        #expect(crit.warningText?.hasPrefix("Critically low space — ") == true)

        // Real volume probe on /tmp succeeds and returns positive total capacity.
        let probed = VolumeSpaceStatus.probe(at: FileManager.default.temporaryDirectory)
        #expect(probed != nil)
        #expect((probed?.totalBytes ?? 0) > 0)
    }

    @Test func suggestedWrapReportFilenameSanitizesSessionName() {
        let date = Date(timeIntervalSince1970: 1_798_000_000) // 2026-12-23
        let session = SessionRef(url: URL(fileURLWithPath: "/Sessions/Client:Shoot A"))
        let name = WrapNotes.suggestedReportFilename(sessions: [session], date: date)
        #expect(name.hasPrefix("Client-Shoot A-wrap-report-"))
        #expect(name.hasSuffix(".md"))
        #expect(!name.contains(":"))
        #expect(!name.contains("/"))

        let fallback = WrapNotes.suggestedReportFilename(sessions: [], date: date)
        #expect(fallback.hasPrefix("Parity-Session-wrap-report-"))
    }

    @Test func markdownWrapReportIncludesSummaryCamerasAndBackupTable() {
        let session = SessionRef(url: URL(fileURLWithPath: "/Sessions/ShootA"))
        let snapshot = ProjectSnapshot(
            sessions: [session],
            files: [],
            scannedAt: Date(timeIntervalSince1970: 1_798_000_000)
        )
        let destA = BackupDestination(
            primarySessionID: session.id,
            backupURL: URL(fileURLWithPath: "/Volumes/RAID/ShootA"),
            volumeName: "RAID",
            syncMode: .sync
        )
        let destB = BackupDestination(
            primarySessionID: session.id,
            backupURL: URL(fileURLWithPath: "/Volumes/Shuttle/ShootA"),
            volumeName: "Shuttle",
            syncMode: .verifyOnly
        )
        var statusA = BackupStatus(
            destination: destA,
            isConnected: true,
            primaryCR3Count: 120,
            matchedCount: 120,
            missingCount: 0,
            damagedCount: 0,
            hashCheckedCount: 120,
            hashMismatchCount: 0,
            checkedAt: snapshot.scannedAt
        )
        statusA.spaceStatus = VolumeSpaceStatus.assess(availableBytes: 35_000_000_000, totalBytes: 2_000_000_000_000)

        let statusB = BackupStatus(
            destination: destB,
            isConnected: false,
            primaryCR3Count: 120,
            matchedCount: 0,
            missingCount: 120,
            damagedCount: 0,
            hashCheckedCount: 0,
            hashMismatchCount: 0,
            checkedAt: snapshot.scannedAt
        )

        let md = WrapNotes.formatMarkdownReport(
            project: snapshot,
            days: [],
            gaps: [],
            resolutions: [:],
            backups: [statusA, statusB],
            generatedAt: snapshot.scannedAt
        )
        #expect(md.contains("# Parity Wrap Report — ShootA"))
        #expect(md.contains("## Session Summary"))
        #expect(md.contains("## Backup Drives & Checksums"))
        #expect(md.contains("| RAID | Sync | 120/120 | xxHash64 verified (120) |"))
        #expect(md.contains("Low space — "))
        #expect(md.contains("| Shuttle | Verify Only | — | — | — | Not connected |"))
    }
}
