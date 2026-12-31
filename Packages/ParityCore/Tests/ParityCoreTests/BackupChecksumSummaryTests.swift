import Foundation
import Testing
@testable import ParityCore

@Suite("Checksum summary")
struct BackupChecksumSummaryTests {
    private func status(_ volume: String = "Drive", total: Int = 1_000, matched: Int, checked: Int? = nil,
                        damaged: Int = 0, mismatched: Int = 0, unreadable: Int = 0,
                        interrupted: Bool = false, connected: Bool = true) -> BackupStatus {
        BackupStatus(
            destination: BackupDestination(primarySessionID: "/Shoot", backupURL: URL(fileURLWithPath: "/Volumes/\(volume)/Shoot"), volumeName: volume),
            isConnected: connected, primaryCR3Count: total, matchedCount: matched,
            missingCount: total - matched - damaged, damagedCount: damaged,
            hashCheckedCount: checked ?? matched, hashMismatchCount: mismatched, checkedAt: Date(),
            hashInterrupted: interrupted, hashReadErrorCount: unreadable)
    }

    @Test func framesNotCopiedYetAreNotAProblem() throws {
        let partial = try #require(BackupChecksumSummary([status(matched: 940)]))
        #expect(partial.kind == .matched && !partial.isProblem)
        #expect(partial.text == "All 940 checksums match")

        // One finished drive and one still empty: the empty one doesn't cast doubt on the first.
        let two = try #require(BackupChecksumSummary([status("A", matched: 1_000), status("B", matched: 0)]))
        #expect(two.text == "All \(1_000.formatted()) checksums match")

        // Nothing copied anywhere means nothing was compared.
        #expect(BackupChecksumSummary([status(matched: 0)]) == nil)
        #expect(BackupChecksumSummary([status(matched: 1_000, connected: false)]) == nil)
    }

    @Test func realProblemsAreReported() throws {
        #expect(try #require(BackupChecksumSummary([status(matched: 998, damaged: 2)])).text == "2 backup copies are damaged")
        #expect(try #require(BackupChecksumSummary([status(matched: 1_000, mismatched: 1)])).text == "1 checksum does not match")
        #expect(try #require(BackupChecksumSummary([status(matched: 1_000, checked: 999, unreadable: 1)])).kind == .unreadable)
        // A mismatch found before shooting resumed isn't hidden behind "Paused".
        #expect(try #require(BackupChecksumSummary([status(matched: 1_000, checked: 500, mismatched: 1, interrupted: true)])).kind == .mismatched)
    }

    @Test func problemsClearOnceABackupFixesThem() throws {
        let fixed = [status(matched: 1_000)]
        for bad in [status(matched: 998, damaged: 2), status(matched: 1_000, mismatched: 3)] {
            let summary = try #require(BackupChecksumSummary([bad]))
            #expect(summary.updated(for: [bad]) == summary)
            #expect(summary.updated(for: fixed)?.kind == .matched)
        }
        let paused = try #require(BackupChecksumSummary([status(matched: 1_000, checked: 400, interrupted: true)]))
        #expect(paused.updated(for: [status(matched: 1_000, checked: 400)]) == paused)
        #expect(paused.updated(for: fixed)?.kind == .matched)
        // Read errors aren't stored, so a plain refresh can't tell whether they're gone.
        let unreadable = try #require(BackupChecksumSummary([status(matched: 1_000, checked: 999, unreadable: 1)]))
        #expect(unreadable.updated(for: fixed) == unreadable)
    }

    @Test func aFrameOnOneOfTwoDrivesIsNotUncopied() {
        func drive(_ name: String, _ frames: [String: BackupFrameState], connected: Bool = true) -> BackupStatus {
            var s = status(name, matched: 0, connected: connected)
            s.frames = frames
            return s
        }
        let full = drive("A", ["1": .checksumVerified, "2": .copied, "3": .notCopied, "4": .copied])
        let new = drive("B", ["1": .notCopied, "2": .notCopied, "3": .notCopied, "4": .problem])
        let expected: [String: BackupFrameState] = ["1": .notOnEveryDrive, "2": .notOnEveryDrive, "3": .notCopied, "4": .problem]
        #expect(BackupVerifier.combinedFrames([full, new]) == expected)
        #expect(BackupVerifier.combinedFrames([new, full]) == expected)
        // A third drive doesn't change the verdict, whichever order they're listed in.
        #expect(BackupVerifier.combinedFrames([new, full, new]) == expected)
        #expect(BackupVerifier.combinedFrames([new, new, full]) == expected)
        // An unplugged drive isn't counted.
        #expect(BackupVerifier.combinedFrames([full, drive("B", new.frames, connected: false)]) == full.frames)
    }
}

@Suite("Backup status for previews")
struct BackupStatusPublicInitTests {
    @Test func publicInitialiserBuildsAStatus() {
        let dest = BackupDestination(primarySessionID: "/Shoot", backupURL: URL(fileURLWithPath: "/Volumes/A/Shoot"), volumeName: "A")
        let s = BackupStatus(destination: dest, isConnected: true, primaryCR3Count: 10, matchedCount: 8, missingCount: 2, hashCheckedCount: 8)
        #expect(s.matchedCount == 8 && s.missingCount == 2 && s.hashPendingCount == 0 && !s.hashInterrupted)
    }
}
