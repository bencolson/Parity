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

    @Test func checkingPlaceholderAppearsImmediatelyAndSurvivesInFlightRefresh() {
        let destA = BackupDestination(
            primarySessionID: "/Sessions/ShootA",
            backupURL: URL(fileURLWithPath: "/Volumes/BackupA/ShootA"),
            volumeName: "BackupA",
            syncMode: .sync
        )
        let destB = BackupDestination(
            primarySessionID: "/Sessions/ShootA",
            backupURL: URL(fileURLWithPath: "/Volumes/BackupB/ShootA"),
            volumeName: "BackupB",
            syncMode: .verifyOnly
        )
        let statusA = makeStatus(for: destA)
        let placeholderB = BackupStatus.checking(destination: destB, primaryCR3Count: 10)
        #expect(placeholderB.isChecking)
        #expect(placeholderB.isConnected)

        // Adding destB inserts the checking placeholder immediately.
        let withPlaceholder = [statusA].insertingCheckingPlaceholder(placeholderB)
        #expect(withPlaceholder.count == 2)
        #expect(withPlaceholder[1].destination.id == destB.id)
        #expect(withPlaceholder[1].isChecking)

        // An in-flight refresh that only scanned destA preserves destB's checking placeholder.
        let afterInFlight = withPlaceholder.mergingRefresh([statusA], activeDestinations: [destA, destB])
        #expect(afterInFlight.count == 2)
        #expect(afterInFlight[0].destination.id == destA.id)
        #expect(!afterInFlight[0].isChecking)
        #expect(afterInFlight[1].destination.id == destB.id)
        #expect(afterInFlight[1].isChecking)

        // Once destB finishes scanning, its real status replaces the placeholder.
        let scannedB = makeStatus(for: destB)
        let afterFull = afterInFlight.mergingRefresh([statusA, scannedB], activeDestinations: [destA, destB])
        #expect(afterFull.count == 2)
        #expect(!afterFull[1].isChecking)

        // Removing destA drops it even if a stale refresh still contained it.
        let afterRemove = afterFull.mergingRefresh([statusA, scannedB], activeDestinations: [destB])
        #expect(afterRemove.map(\.destination.id) == [destB.id])
    }

    @Test func verifierDistinguishesMissingFolderUUIDMismatchAndUnmountedDrive() throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("parity-unavailable-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tmp) }
        let primary = tmp.appendingPathComponent("ShootA", isDirectory: true)
        try fm.createDirectory(at: primary, withIntermediateDirectories: true)
        let session = SessionRef(url: primary)
        let snapshot = ProjectSnapshot(sessions: [session], files: [], scannedAt: Date())

        // 1. Mounted volume (temp dir) with deleted backup folder -> .folderMissing
        let missingFolder = tmp.appendingPathComponent("DeletedBackup/ShootA", isDirectory: true)
        let destMissing = BackupDestination(
            primarySessionID: session.id,
            backupURL: missingFolder,
            volumeName: "Local",
            volumeUUID: nil,
            syncMode: .sync
        )
        let statusMissing = BackupVerifier.check(primary: snapshot, destination: destMissing, store: nil, verifyHash: false)
        #expect(!statusMissing.isConnected)
        #expect(statusMissing.unavailableReason == .folderMissing)
        #expect(statusMissing.unavailableReason?.shortLabel == "Backup folder missing")

        // 2. Mounted volume with wrong UUID -> .volumeUUIDMismatch
        let existingFolder = tmp.appendingPathComponent("ExistingBackup", isDirectory: true)
        try fm.createDirectory(at: existingFolder, withIntermediateDirectories: true)
        let destWrongUUID = BackupDestination(
            primarySessionID: session.id,
            backupURL: existingFolder,
            volumeName: "Local",
            volumeUUID: "00000000-0000-0000-0000-000000000000",
            syncMode: .sync
        )
        let statusMismatch = BackupVerifier.check(primary: snapshot, destination: destWrongUUID, store: nil, verifyHash: false)
        #expect(!statusMismatch.isConnected)
        if case .volumeUUIDMismatch(let expected, _) = statusMismatch.unavailableReason {
            #expect(expected == "00000000-0000-0000-0000-000000000000")
        } else {
            Issue.record("Expected .volumeUUIDMismatch, got \(String(describing: statusMismatch.unavailableReason))")
        }

        // 3. Unmounted external volume -> .driveNotConnected
        let unmounted = URL(fileURLWithPath: "/Volumes/NonExistentParityDrive-\(UUID().uuidString)/ShootA", isDirectory: true)
        let destUnmounted = BackupDestination(
            primarySessionID: session.id,
            backupURL: unmounted,
            volumeName: "NonExistentParityDrive",
            volumeUUID: nil,
            syncMode: .sync
        )
        let statusUnmounted = BackupVerifier.check(primary: snapshot, destination: destUnmounted, store: nil, verifyHash: false)
        #expect(!statusUnmounted.isConnected)
        #expect(statusUnmounted.unavailableReason == .driveNotConnected)
        #expect(statusUnmounted.unavailableReason?.shortLabel == "Not connected")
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
