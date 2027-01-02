import Foundation
import Testing
@testable import ParityCore

@Suite("Throttled background backup during non-stop shooting (#130)")
struct BackgroundBackupThrottleTests {
    @Test("Frames arriving more often than the idle delay for over 10 minutes start a background pass")
    func continuousShootingStartsBackgroundPassAfterTenMinutes() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var schedule = BackgroundBackupSchedule(
            idleDelay: 120,
            maxWaitWithoutBackup: 600,
            now: start
        )

        // Simulate a frame arriving every 30 seconds (faster than the 120 s idle delay) for 9m 30s.
        for step in 0..<20 {
            let t = start.addingTimeInterval(Double(step) * 30)
            schedule.noteActivity(at: t)
            let decision = schedule.decision(at: t)
            #expect(decision != .startIdleNormal, "Never idle while shooting every 30 s")
            #expect(decision != .startBackgroundThrottled, "Must wait until 10 minutes elapsed (at t=\(step * 30)s)")
        }

        // At 10 minutes (600 s), even though the last frame arrived just 30 s ago, the background pass triggers.
        let atTenMinutes = start.addingTimeInterval(600)
        schedule.noteActivity(at: atTenMinutes)
        #expect(schedule.decision(at: atTenMinutes) == .startBackgroundThrottled)

        // New frames arriving during the background pass must NOT cancel it, whereas idle passes yield.
        #expect(!schedule.shouldCancelOnNewFrame(activeMode: .autoBackgroundThrottled))
        #expect(!schedule.shouldCancelOnNewFrame(activeMode: .manual))
        #expect(schedule.shouldCancelOnNewFrame(activeMode: .autoIdle))

        // While the background pass runs (started at 600 s), another frame arrives at 620 s.
        let passStarted = atTenMinutes
        schedule.noteActivity(at: start.addingTimeInterval(620))

        // Pass finishes at 640 s: lastCompletedBackupAt is recorded, and the 620 s frame stays queued for the next pass.
        let passFinished = start.addingTimeInterval(640)
        schedule.noteBackupCompleted(passStartedAt: passStarted, finishedAt: passFinished)
        #expect(schedule.lastCompletedBackupAt == passFinished)
        #expect(schedule.activityStreakStart == start.addingTimeInterval(620))

        // Once shooting pauses for the idle delay (120 s after 620 s = 740 s), normal-speed sync takes over.
        #expect(schedule.decision(at: start.addingTimeInterval(740)) == .startIdleNormal)
    }

    @Test("Pausing shooting lifts throttling on an in-flight background pass")
    func pausingShootingUpgradesInFlightBackgroundPassToNormalSpeed() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var schedule = BackgroundBackupSchedule(idleDelay: 120, maxWaitWithoutBackup: 600, now: start)
        schedule.noteActivity(at: start)

        // Still actively shooting 30 s after last frame -> keep throttling.
        #expect(!schedule.shouldUpgradeToNormalSpeed(activeMode: .autoBackgroundThrottled, at: start.addingTimeInterval(30)))
        // Idle delay (120 s) elapsed -> lift throttle and return to normal speed.
        #expect(schedule.shouldUpgradeToNormalSpeed(activeMode: .autoBackgroundThrottled, at: start.addingTimeInterval(120)))
        #expect(!schedule.shouldUpgradeToNormalSpeed(activeMode: .autoIdle, at: start.addingTimeInterval(120)))

        let limiter = IOBandwidthLimiter(bytesPerSecond: 1 << 20, enabled: true)
        limiter.setEnabled(false)
        #expect(!limiter.isEnabled)
        let t0 = DispatchTime.now().uptimeNanoseconds
        #expect(limiter.consume(8 << 20))
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000.0
        #expect(elapsedMs < 100, "Disabled limiter must return immediately without pacing")
    }

    @Test("Throttled background copy paces both streaming and checksum read-back within the bandwidth limit and respects settle window")
    func throttledBackgroundCopyRespectsBandwidthLimitIncludingReadBackAndSettleWindow() throws {
        let tmp = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fm = FileManager.default
        let old = Date().addingTimeInterval(-300)

        let primary = tmp.appendingPathComponent("Primary/ShootBg", isDirectory: true)
        let backup = tmp.appendingPathComponent("Backup/ShootBg", isDirectory: true)
        try fm.createDirectory(at: primary.appendingPathComponent("Capture"), withIntermediateDirectories: true)
        try fm.createDirectory(at: backup, withIntermediateDirectories: true)

        // One settled 3 MiB file (copies + uncached read-back = ~6 MiB paced) and one active settling file.
        let payloadSize = 3 << 20
        let settledURL = primary.appendingPathComponent("Capture/CLIP_0001.MOV")
        try Data(repeating: 0x5A, count: payloadSize).write(to: settledURL)
        try fm.setAttributes([.modificationDate: old], ofItemAtPath: settledURL.path)

        let settlingURL = primary.appendingPathComponent("Capture/CLIP_0002.MOV")
        try Data(repeating: 0xA5, count: 64 << 10).write(to: settlingURL)
        try fm.setAttributes([.modificationDate: Date()], ofItemAtPath: settlingURL.path)

        let session = SessionRef(url: primary)
        let dest = BackupDestination(primarySessionID: session.id, backupURL: backup, volumeName: "BgDrive", syncMode: .sync)

        // Cap at 6 MiB/s: 3 MiB copy + 3 MiB uncached checksum read-back = 6 MiB paced -> >= ~0.9 s wall clock.
        var policy = BackupSyncPolicy(settleWindow: 20)
        policy.backgroundThrottled = true
        policy.backgroundBandwidthBytesPerSecond = 6 << 20

        let plan = BackupPlanner.plan(primarySession: session, destination: dest, store: nil, policy: policy)
        #expect(plan.copies.map(\.relativePath) == ["Capture/CLIP_0001.MOV"])
        #expect(plan.skipped.contains { $0.relativePath == "Capture/CLIP_0002.MOV" && $0.reason == .settling })

        let limiter = IOBandwidthLimiter(bytesPerSecond: 6 << 20, enabled: true)
        let t0 = DispatchTime.now().uptimeNanoseconds
        let result = BackupSyncer.execute(plan: plan, store: nil, audit: nil, bandwidthLimiter: limiter)
        let elapsedSec = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000_000.0

        #expect(result.succeeded)
        #expect(result.copiedCount == 1)
        #expect(result.writeSpeed == nil, "Intentionally throttled background passes must not record slow-drive speed samples")
        #expect(fm.fileExists(atPath: backup.appendingPathComponent("Capture/CLIP_0001.MOV").path))
        #expect(!fm.fileExists(atPath: backup.appendingPathComponent("Capture/CLIP_0002.MOV").path))
        // Both streaming (3 MiB) and uncached read-back verification (3 MiB) counted against the limiter.
        #expect(limiter.totalPacedBytes >= UInt64(payloadSize * 2))
        let effectiveRate = Double(limiter.totalPacedBytes) / max(elapsedSec, 0.001)
        #expect(effectiveRate <= Double(6 << 20) * 1.15, "Effective paced I/O rate (\(effectiveRate) B/s) must stay within the configured limit")
    }

    @Test("Cancelling during throttled checksum read-back reports interrupted with zero errors")
    func pauseDuringChecksumReadBackIsCleanInterruptionNotError() throws {
        let tmp = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fm = FileManager.default
        let old = Date().addingTimeInterval(-300)

        let primary = tmp.appendingPathComponent("Primary/ShootPauseVerify", isDirectory: true)
        let backup = tmp.appendingPathComponent("Backup/ShootPauseVerify", isDirectory: true)
        try fm.createDirectory(at: primary.appendingPathComponent("Capture"), withIntermediateDirectories: true)
        try fm.createDirectory(at: backup, withIntermediateDirectories: true)

        // 3 MiB file paced at 6 MiB/s: streaming consumes 3 MiB, then checksum read-back consumes another 3 MiB.
        let payloadSize = 3 << 20
        let fileURL = primary.appendingPathComponent("Capture/CLIP_PAUSE.MOV")
        try Data(repeating: 0x3C, count: payloadSize).write(to: fileURL)
        try fm.setAttributes([.modificationDate: old], ofItemAtPath: fileURL.path)

        let session = SessionRef(url: primary)
        let dest = BackupDestination(primarySessionID: session.id, backupURL: backup, volumeName: "BgDrive", syncMode: .sync)
        var policy = BackupSyncPolicy(settleWindow: 0)
        policy.backgroundThrottled = true
        policy.backgroundBandwidthBytesPerSecond = 6 << 20

        let plan = BackupPlanner.plan(primarySession: session, destination: dest, store: nil, policy: policy)
        let gate = ExecutionGate()
        let limiter = IOBandwidthLimiter(bytesPerSecond: 6 << 20, enabled: true)

        // Cancel the gate as soon as streaming finishes and checksum read-back starts pacing (> payloadSize).
        let cancelThread = Thread {
            let deadline = Date().addingTimeInterval(5)
            while Date() < deadline {
                if limiter.totalPacedBytes > UInt64(payloadSize) {
                    gate.cancel()
                    return
                }
                Thread.sleep(forTimeInterval: 0.005)
            }
        }
        cancelThread.start()

        let result = BackupSyncer.execute(plan: plan, store: nil, audit: nil, gate: gate, bandwidthLimiter: limiter)
        #expect(result.interrupted, "Cancelling during checksum read-back must mark the run interrupted")
        #expect(result.errors.isEmpty, "Cancelling during checksum read-back must never record a copy error: \(result.errors)")
        #expect(!result.disconnected)
    }

    @Test("Explicit user pause snoozes the 10-minute background trigger so the next frame does not restart it")
    func userPauseSnoozesBackgroundTriggerAcrossSubsequentFrames() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var schedule = BackgroundBackupSchedule(idleDelay: 120, maxWaitWithoutBackup: 600, now: start)
        schedule.noteActivity(at: start)
        let atTenMinutes = start.addingTimeInterval(600)
        schedule.noteActivity(at: atTenMinutes)
        #expect(schedule.decision(at: atTenMinutes) == .startBackgroundThrottled)

        // User clicks Pause at 605 s.
        let pausedAt = start.addingTimeInterval(605)
        schedule.noteUserPaused(at: pausedAt)

        // Another frame arrives 10 s later: must wait, NOT immediately restart the background backup.
        let nextFrame = start.addingTimeInterval(615)
        schedule.noteActivity(at: nextFrame)
        if case .wait = schedule.decision(at: nextFrame) {
            // expected
        } else {
            Issue.record("Expected .wait after user pause, got \(schedule.decision(at: nextFrame))")
        }

        // Only after a fresh 10-minute streak without an idle pause does it trigger again.
        let tenMoreMinutes = pausedAt.addingTimeInterval(600)
        schedule.noteActivity(at: tenMoreMinutes)
        #expect(schedule.decision(at: tenMoreMinutes) == .startBackgroundThrottled)
    }

    @Test("Thread disk I/O policy toggles cleanly between IOPOL_THROTTLE and IOPOL_DEFAULT on a dedicated thread")
    func threadIOPolicyTogglesBackToDefaultOnUnthrottle() {
        final class Box: @unchecked Sendable {
            var afterThrottle: Int32 = -1
            var afterDefault: Int32 = -1
        }
        let box = Box()
        let done = DispatchSemaphore(value: 0)
        let thread = Thread {
            PosixIOHints.setThreadThrottledIO(true)
            box.afterThrottle = getiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_THREAD)
            PosixIOHints.setThreadThrottledIO(false)
            box.afterDefault = getiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_THREAD)
            done.signal()
        }
        thread.qualityOfService = .userInitiated
        thread.start()
        done.wait()
        #expect(box.afterThrottle == IOPOL_THROTTLE)
        #expect(box.afterDefault == IOPOL_DEFAULT)
    }
}
