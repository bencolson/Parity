import Foundation
import Testing
@testable import ParityCore

@Suite("Backup sync mode & idle delay")
struct BackupModeAndIdleDelayTests {
    private func makeStatus(for destination: BackupDestination) -> BackupStatus {
        BackupStatus(
            destination: destination,
            isConnected: true,
            primaryCR3Count: 10,
            matchedCount: 10,
            missingCount: 0,
            damagedCount: 0,
            hashCheckedCount: 10,
            hashMismatchCount: 0,
            checkedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
    }

    @Test func switchingSyncModeUpdatesLiveLookupAndReconciledStatuses() {
        let staleSync = BackupDestination(
            primarySessionID: "/Sessions/ShootA",
            backupURL: URL(fileURLWithPath: "/Volumes/BackupA/ShootA"),
            volumeName: "BackupA",
            syncMode: .sync
        )
        let other = BackupDestination(
            primarySessionID: "/Sessions/ShootA",
            backupURL: URL(fileURLWithPath: "/Volumes/BackupB/ShootA"),
            volumeName: "BackupB",
            syncMode: .sync
        )
        let snapshotStatuses = [makeStatus(for: staleSync), makeStatus(for: other)]

        // User switches BackupA from Sync to Verify Only in Settings.
        var liveDestinations = [staleSync, other]
        liveDestinations[0].syncMode = .verifyOnly

        // 1. Live lookup reflects Verify Only immediately, even against the stale snapshot.
        #expect(snapshotStatuses[0].liveSyncMode(in: liveDestinations) == .verifyOnly)
        #expect(snapshotStatuses[1].liveSyncMode(in: liveDestinations) == .sync)

        // 2. Reconciling statuses patches the snapshot (and protects against in-flight refreshes).
        let reconciled = snapshotStatuses.applyingLiveDestinations(liveDestinations)
        #expect(reconciled[0].destination.syncMode == .verifyOnly)
        #expect(reconciled[1].destination.syncMode == .sync)

        // 3. Switching back to Sync updates immediately too.
        liveDestinations[0].syncMode = .sync
        #expect(reconciled[0].liveSyncMode(in: liveDestinations) == .sync)
        #expect(reconciled.applyingLiveDestinations(liveDestinations)[0].destination.syncMode == .sync)
    }

    @Test func idleDelayClampingSchedulingAndFormatting() {
        #expect(BackupIdleDelay.defaultSeconds == 120)
        #expect(BackupIdleDelay.presets == [15, 30, 60, 120, 300])

        #expect(BackupIdleDelay.clamped(0) == 120)
        #expect(BackupIdleDelay.clamped(-10) == 120)
        #expect(BackupIdleDelay.clamped(.nan) == 120)
        #expect(BackupIdleDelay.clamped(.infinity) == 120)
        #expect(BackupIdleDelay.clamped(0.5) == 1)
        #expect(BackupIdleDelay.clamped(15) == 15)

        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        // 15 s delay: 10 s after activity, fires at exact t0 + 15 s.
        #expect(
            BackupIdleDelay.nextFireDate(lastActivity: t0, delay: 15, now: t0.addingTimeInterval(10))
                == t0.addingTimeInterval(15)
        )
        // At or past the deadline, returns nil (due immediately).
        #expect(
            BackupIdleDelay.nextFireDate(lastActivity: t0, delay: 15, now: t0.addingTimeInterval(15)) == nil
        )
        #expect(
            BackupIdleDelay.nextFireDate(lastActivity: t0, delay: 15, now: t0.addingTimeInterval(40)) == nil
        )

        #expect(BackupIdleDelay.formatted(1) == "1 second")
        #expect(BackupIdleDelay.formatted(15) == "15 seconds")
        #expect(BackupIdleDelay.formatted(30) == "30 seconds")
        #expect(BackupIdleDelay.formatted(60) == "1 minute")
        #expect(BackupIdleDelay.formatted(120) == "2 minutes")
        #expect(BackupIdleDelay.formatted(300) == "5 minutes")
        #expect(BackupIdleDelay.formatted(90) == "1 minute 30 seconds")
    }
}
