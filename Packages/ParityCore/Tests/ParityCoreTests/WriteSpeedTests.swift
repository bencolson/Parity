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
    }

    @Test func auditLogKeepsSamplesAndStillReadsOldLines() throws {
        let entry = AuditLog.Entry(action: "backup-run-end", bytes: 1, writeSpeed: WriteSpeed(samples: [437, 255], freeBytes: 9))
        let back = try JSONDecoder().decode(AuditLog.Entry.self, from: JSONEncoder().encode(entry))
        #expect(back.writeSpeed == entry.writeSpeed)
        #expect(try JSONDecoder().decode(AuditLog.Entry.self, from: Data(#"{"at":0,"action":"backup-run-end"}"#.utf8)).writeSpeed == nil)
    }

    // MARK: Alert

    /// Each write's effect on `slowDrive`, as (seconds of writing so far, value) whenever it changes.
    static func slowChanges(_ stretches: [(speed: Double, seconds: Double)]) -> [(at: Double, speed: Int?)] {
        let r = WriteSpeedRecorder()
        var t = 0.0, last: Int?, out: [(Double, Int?)] = []
        for (speed, seconds) in stretches {
            let each = 8 / speed
            for _ in 0..<Int((seconds / each).rounded()) {
                r.add(bytes: 8_000_000, seconds: each); t += each
                if (r.slowDrive == nil) != (last == nil) { out.append((t, r.slowDrive?.speed)) }
                last = r.slowDrive?.speed
            }
        }
        return out
    }

    /// Speeds measured on a Crucial X9 4TB (QLC) as its cache filled: slow, a 12 s burst, slow again, then normal after a rest.
    @Test func fullCacheIsOneSlowdownDespiteBursts() throws {
        let c = Self.slowChanges([(945, 930), (53, 74), (945, 12), (53, 120), (945, 60)])
        #expect(c.count == 2)
        let start = try #require(c.first), end = try #require(c.last)
        #expect(start.at > 955 && start.at < 975)
        let speed = try #require(start.speed)
        #expect(abs(speed - 53) <= 5)
        #expect(end.speed == nil && end.at > 1_160)
    }

    @Test func healthyDipsNeverCountAsSlow() {
        #expect(Self.slowChanges([(437, 120), (255, 4), (437, 180), (200, 6), (437, 60), (380, 25), (437, 60)]).isEmpty)
        #expect(Self.slowChanges([(900, 100), (100, 20), (900, 100)]).isEmpty)
        #expect(Self.slowChanges([(120, 300)]).isEmpty)
    }

    static func progress(_ id: String = "d", slow: SlowDrive? = SlowDrive(speed: 55), left: Double? = 2_400) -> BackupSyncProgress {
        BackupSyncProgress(destinationID: id, volumeName: "Backup A", phase: "Copying files", filesDone: 1, filesTotal: 9,
                           bytesDone: 1, bytesTotal: 9, estimatedSecondsRemaining: left, slowDrive: slow)
    }

    @Test func alertsOncePerDriveAndOnlyWhenItMatters() {
        var alerts = SlowDriveAlerts()
        let t = Date(timeIntervalSince1970: 1_000_000)
        let none = [Self.progress(slow: nil), Self.progress(left: nil), Self.progress(left: 60)].map { alerts.alert(for: $0, now: t) }
        #expect(none == [nil, nil, nil])
        let first = alerts.alert(for: Self.progress(), now: t)
        #expect(first?.title == "Backup A Has Slowed Down")
        #expect(first?.body == "It's now writing at 55 MB/s, probably because its write cache is full. The backup is still running, with about 40 minutes left. Keep the drive plugged in.")
        let again = alerts.alert(for: Self.progress(), now: t + 600)
        let otherDrive = alerts.alert(for: Self.progress("other"), now: t + 600)
        let nextHour = alerts.alert(for: Self.progress(), now: t + 3_700)
        #expect(again == nil)
        #expect(otherDrive != nil)
        #expect(nextHour != nil)
    }

    /// Time left on a drive like the X9 above: based on the slow speed as soon as it's reported, and steady through bursts.
    @Test func timeLeftFollowsTheSlowSpeedAndIsSteadyThroughBursts() throws {
        final class Box: @unchecked Sendable { var slow: SlowDrive?; var last: BackupSyncProgress? }
        let box = Box()
        let est = ThroughputEstimator(destinationID: "d", volumeName: "V", filesTotal: 1, bytesTotal: 300_000_000_000,
                                      slowDrive: { box.slow }) { box.last = $0 }
        var now = Date() + 1
        func write(_ speed: Double, seconds: Int) {
            for _ in 0..<seconds * 10 { est.addBytes(UInt64(speed * 100_000)); now += 0.1; est.tick(now: now) }
        }
        write(945, seconds: 100)
        write(55, seconds: 31)
        #expect(box.last?.slowDrive == nil)
        box.slow = SlowDrive(speed: 55)
        write(55, seconds: 1)
        let first = try #require(box.last), firstRate = try #require(first.bytesPerSecond)
        #expect(first.slowDrive?.speed == 55)
        #expect(abs(firstRate - 55_000_000) < 3_000_000)

        write(55, seconds: 120)
        write(945, seconds: 12)
        let burstRate = try #require(box.last?.bytesPerSecond)
        #expect(burstRate < 150_000_000)

        // Everything written: only checking is left, so the drive's write speed no longer matters.
        est.addBytes(300_000_000_000)
        now += 1
        est.tick(now: now)
        #expect(box.last?.slowDrive == nil)
    }

    // MARK: Remembered speeds

    /// Writes at each speed for the given seconds and returns what the recorder says about the drive then.
    static func slowDrive(usual: Int?, _ stretches: [(speed: Double, seconds: Double)]) -> SlowDrive? {
        let r = WriteSpeedRecorder(usual: usual)
        for (speed, seconds) in stretches {
            for _ in 0..<Int((seconds * speed / 8).rounded()) { r.add(bytes: 8_000_000, seconds: 8 / speed) }
        }
        return r.slowDrive
    }

    /// A backup resumed while the cache is still full never sees the drive's normal speed.
    @Test func driveSlowFromTheStartIsNoticedOnlyWhenItsUsualSpeedIsKnown() throws {
        #expect(Self.slowDrive(usual: nil, [(55, 120)]) == nil)
        #expect(Self.slowDrive(usual: 945, [(55, 20)]) == nil)
        let s = try #require(Self.slowDrive(usual: 945, [(55, 60)]))
        #expect(s.usual == 945)
        #expect(abs(s.speed - 55) <= 3)
        // It worked normally first, so it's an ordinary slowdown.
        let later = try #require(Self.slowDrive(usual: 945, [(945, 60), (55, 60)]))
        #expect(later.usual == nil)
        #expect(Self.slowDrive(usual: 945, [(55, 60), (945, 60)]) == nil)
    }

    /// Two drives sharing a hub each get about half their usual speed. That isn't worth a warning.
    @Test func sharingAHubIsNotSlow() {
        #expect(Self.slowDrive(usual: 945, [(430, 300)]) == nil)
    }

    @Test func slowFromTheStartSaysSo() throws {
        var alerts = SlowDriveAlerts()
        let slow = SlowDrive(speed: 55, usual: 945)
        let alert = alerts.alert(for: Self.progress(slow: slow))
        #expect(alert?.title == "Backup A Is Slower Than Usual")
        #expect(alert?.body == "It's writing at 55 MB/s, usually 945 MB/s. Its write cache may still be full, or it's on a slower cable or port. The backup is still running, with about 40 minutes left.")
        #expect(slow.summary == "Drive is writing at 55 MB/s, usually 945 MB/s. Its write cache may still be full, or it's on a slower cable or port.")

        #expect(WriteSpeed(samples: [Int](repeating: 55, count: 20), usual: 945).summary == "drive wrote at 55 MB/s, far below its usual 945 MB/s")
        #expect(WriteSpeed(samples: [Int](repeating: 55, count: 20) + [Int](repeating: 945, count: 20)).summary == "drive wrote at 945 MB/s; started at 55 MB/s, for 100 s")
    }

    @Test func usualSpeedIsTheMedianOfRecentDaysBest() throws {
        final class Clock: @unchecked Sendable { var day = 20_000.0 }
        let tmp = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let clock = Clock()
        let open = { try IndexStore(directory: tmp, now: { Date(timeIntervalSince1970: clock.day * 86_400 + 100) }) }
        var store = try open()
        #expect(store.usualWriteSpeed(driveID: "A") == nil)

        // The same day's slow runs don't count, nor does a slow day after a normal one.
        store.recordWriteSpeed(driveID: "A", 945)
        store.recordWriteSpeed(driveID: "A", 55)
        store.recordWriteSpeed(driveID: "B", 437)
        #expect(store.usualWriteSpeed(driveID: "A") == 945)
        clock.day += 1
        store.recordWriteSpeed(driveID: "A", 60)
        #expect(store.usualWriteSpeed(driveID: "A") == 945)
        #expect(store.usualWriteSpeed(driveID: "B") == 437)

        // Kept across launches. A lasting change is accepted within a few days.
        store = try open()
        #expect(store.usualWriteSpeed(driveID: "A") == 945)
        for _ in 0..<5 { clock.day += 1; store.recordWriteSpeed(driveID: "A", 400) }
        #expect(store.usualWriteSpeed(driveID: "A") == 400)
        // Only the last days are kept: the old 945 can't come back.
        clock.day += 1
        for _ in 0..<3 { store.recordWriteSpeed(driveID: "A", 410) }
        #expect(store.usualWriteSpeed(driveID: "A") == 400)
    }

    @Test func logsWrittenBeforeUsualSpeedsStillLoad() throws {
        let old = try JSONDecoder().decode(WriteSpeed.self, from: Data(#"{"samples":[437],"freeBytes":9}"#.utf8))
        #expect(old == WriteSpeed(samples: [437], freeBytes: 9))
    }
}
