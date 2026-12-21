import Foundation
import Testing
@testable import ParityCore

@Suite struct WriteSpeedTests {
    /// Plays writes into a recorder at the given speeds: (MB/s, seconds), in 8 MB writes like a real sync.
    static func record(_ stretches: [(speed: Double, seconds: Double)], freeBytes: UInt64? = nil) -> WriteSpeed? {
        let r = WriteSpeedRecorder(freeBytes: freeBytes)
        for (speed, seconds) in stretches {
            let each = 8 / speed
            for _ in 0..<Int((seconds / each).rounded()) { r.add(bytes: 8_000_000, seconds: each) }
        }
        return r.finish()
    }

    @Test func steadyDriveHasNoSlowdown() throws {
        let w = try #require(Self.record([(437, 420)]))
        #expect(w.normal == 437)
        #expect(w.slowdown == nil)
        #expect(w.summary == "drive wrote at 437 MB/s")
    }

    /// An SSD whose fast cache fills: quick at first, then slow for the rest of the copy.
    @Test func fullCacheIsReportedWithWhenAndHowSlow() throws {
        let w = try #require(Self.record([(900, 60), (120, 600)]))
        let s = try #require(w.slowdown)
        #expect(w.normal == 900)
        #expect(abs(s.megabytesPerSecond - 120) <= 5)
        #expect(abs(Double(s.afterBytes) / 1e9 - 54) < 5)
        #expect(abs(s.seconds - 600) <= 15)
    }

    /// Slow for almost the whole run: "normal" must still be the speed it started at.
    @Test func longCopyMostlySlowIsStillASlowdown() throws {
        #expect(try #require(Self.record([(900, 40), (150, 3_600)])).slowdown != nil)
    }

    /// An overheating drive slows down, cools and recovers. The longest stretch is the one reported.
    @Test func heatThrottlingThatRecoversIsReported() throws {
        let s = try #require(Self.record([(900, 200), (250, 40), (900, 200), (250, 90), (900, 100)])?.slowdown)
        #expect(abs(s.seconds - 90) <= 10)
        #expect(abs(s.megabytesPerSecond - 250) <= 30)
    }

    /// The dips measured on a healthy Samsung T5 EVO: seconds long, or mild.
    @Test func shortOrMildDipsAreNotSlowdowns() throws {
        let w = try #require(Self.record([(437, 120), (255, 4), (437, 180), (200, 6), (437, 60), (380, 25), (437, 60)]))
        #expect(w.slowdown == nil)
        #expect(Self.record([(900, 100), (100, 20), (900, 100)])?.slowdown == nil)
    }

    @Test func summaryReadsPlainly() {
        let w = WriteSpeed(samples: [Int](repeating: 400, count: 24) + [Int](repeating: 120, count: 60), freeBytes: 412_000_000_000)
        #expect(w.summary == "drive wrote at 400 MB/s; slowed to 120 MB/s after 48 GB, for 5 min; 412 GB free at start")
    }

    @Test func tooLittleToTellRecordsNothing() {
        #expect(Self.record([(500, 1)]) == nil)
        #expect(WriteSpeedRecorder().finish() == nil)
        #expect(WriteSpeed.joined(nil, nil) == nil)
        #expect(WriteSpeed.joined(WriteSpeed(samples: [1], freeBytes: 5), WriteSpeed(samples: [2], freeBytes: 4)) == WriteSpeed(samples: [1, 2], freeBytes: 5))
    }

    @Test func auditLogKeepsSamplesAndStillReadsOldLines() throws {
        let entry = AuditLog.Entry(action: "backup-run-end", bytes: 1, writeSpeed: WriteSpeed(samples: [437, 255], freeBytes: 9))
        let back = try JSONDecoder().decode(AuditLog.Entry.self, from: JSONEncoder().encode(entry))
        #expect(back.writeSpeed == entry.writeSpeed)
        #expect(try JSONDecoder().decode(AuditLog.Entry.self, from: Data(#"{"at":0,"action":"backup-run-end"}"#.utf8)).writeSpeed == nil)
    }
}
