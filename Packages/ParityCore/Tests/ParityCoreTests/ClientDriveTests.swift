import Foundation
import Testing
@testable import ParityCore

@Suite("Client drive nomination, safety, and wrap handover (#147)")
struct ClientDriveTests {
    private func setMtime(_ url: URL, _ date: Date) throws {
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }

    /// Simulates separate physical disks based on top-level directory under `tmp` (`DiskPrimary`, `DiskRegular`, `DiskClient`).
    private func diskID(under root: URL, for url: URL) -> String {
        let rootParts = root.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        let parts = url.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        guard parts.starts(with: rootParts), parts.count > rootParts.count else { return url.path }
        return parts[rootParts.count]
    }

    private func separateDiskCheck(under root: URL) -> @Sendable (URL, URL) -> Bool {
        { a, b in
            let rp = root.standardizedFileURL.resolvingSymlinksInPath().pathComponents
            let ap = a.standardizedFileURL.resolvingSymlinksInPath().pathComponents
            let bp = b.standardizedFileURL.resolvingSymlinksInPath().pathComponents
            guard ap.starts(with: rp), ap.count > rp.count,
                  bp.starts(with: rp), bp.count > rp.count else {
                return a.standardizedFileURL.path == b.standardizedFileURL.path
            }
            return ap[rp.count] == bp[rp.count]
        }
    }

    @Test("Existing backup drives JSON without role decodes as regular; reverting client to regular resumes archiving")
    func legacyDecodeAndRevertToRegular() throws {
        let json = """
        {
          "primarySessionID": "/Sessions/Shoot",
          "backupURL": "file:///Volumes/RAID/Shoot",
          "volumeName": "RAID",
          "syncMode": "sync"
        }
        """
        let decoded = try JSONDecoder().decode(BackupDestination.self, from: Data(json.utf8))
        #expect(decoded.role == .regular)
        #expect(!decoded.isClientDrive)

        let basePolicy = BackupSyncPolicy()
        var client = decoded
        client.role = .client
        let clientPolicy = basePolicy.effectivePolicy(for: client)
        #expect(!clientPolicy.archiveRemovedFiles)
        #expect(!clientPolicy.archiveReplacedFiles)
        #expect(!clientPolicy.writesLogsToBackup)
        #expect(clientPolicy.includeCaptureOneCaches)
        #expect(clientPolicy.excludeSessionTrash)

        // Turning a client drive back into a regular backup resumes archiving.
        client.role = .regular
        let restoredPolicy = basePolicy.effectivePolicy(for: client)
        #expect(restoredPolicy.archiveRemovedFiles)
        #expect(restoredPolicy.archiveReplacedFiles)
        #expect(restoredPolicy.writesLogsToBackup)
        #expect(!restoredPolicy.includeCaptureOneCaches)
        #expect(!restoredPolicy.excludeSessionTrash)
    }

    @Test("Eligibility and dependency guards enforce separate regular Sync backup")
    func eligibilityAndRemovalGuards() throws {
        let tmp = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let isSame = separateDiskCheck(under: tmp)

        let primary = SessionRef(url: tmp.appendingPathComponent("DiskPrimary/Shoot", isDirectory: true))
        let onlyDrive = BackupDestination(
            primarySessionID: primary.id,
            backupURL: tmp.appendingPathComponent("DiskClient/Shoot", isDirectory: true),
            volumeName: "ClientSSD", syncMode: .sync
        )

        // Session's only backup cannot be nominated.
        #expect(!ClientDrivePolicy.canNominateAsClient(onlyDrive, among: [onlyDrive], isSameDrive: isSame).isEligible)

        // A Verify Only regular backup does not qualify.
        let verifyOnlyRegular = BackupDestination(
            primarySessionID: primary.id,
            backupURL: tmp.appendingPathComponent("DiskRegular/Shoot", isDirectory: true),
            volumeName: "RAID", syncMode: .verifyOnly, role: .regular
        )
        let eligVerifyOnly = ClientDrivePolicy.canNominateAsClient(onlyDrive, among: [onlyDrive, verifyOnlyRegular], isSameDrive: isSame)
        #expect(!eligVerifyOnly.isEligible)
        #expect(eligVerifyOnly.reason?.contains("Verify Only") == true)

        // A regular Sync backup on the same physical disk as the session does not qualify.
        let sameDiskAsSession = BackupDestination(
            primarySessionID: primary.id,
            backupURL: tmp.appendingPathComponent("DiskPrimary/BackupShoot", isDirectory: true),
            volumeName: "Internal", syncMode: .sync, role: .regular
        )
        #expect(!ClientDrivePolicy.canNominateAsClient(onlyDrive, among: [onlyDrive, sameDiskAsSession], isSameDrive: isSame).isEligible)

        // A regular Sync backup on the same physical disk as the client drive does not qualify.
        let sameDiskAsClient = BackupDestination(
            primarySessionID: primary.id,
            backupURL: tmp.appendingPathComponent("DiskClient/RegularCopy", isDirectory: true),
            volumeName: "ClientSSD", syncMode: .sync, role: .regular
        )
        #expect(!ClientDrivePolicy.canNominateAsClient(onlyDrive, among: [onlyDrive, sameDiskAsClient], isSameDrive: isSame).isEligible)

        // A regular Sync backup on a distinct third physical disk DOES qualify.
        let regularSync = BackupDestination(
            primarySessionID: primary.id,
            backupURL: tmp.appendingPathComponent("DiskRegular/Shoot", isDirectory: true),
            volumeName: "RAID", syncMode: .sync, role: .regular
        )
        #expect(ClientDrivePolicy.canNominateAsClient(onlyDrive, among: [onlyDrive, regularSync], isSameDrive: isSame).isEligible)

        // Once nominated, removing, converting, or switching the last regular backup to Verify Only is blocked.
        var client = onlyDrive
        client.role = .client
        let pair = [regularSync, client]
        #expect(ClientDrivePolicy.blockingClientDrives(ifRegularBackupLosesRole: regularSync, among: pair, isSameDrive: isSame).map(\.id) == [client.id])
        #expect(!ClientDrivePolicy.canModifyRegularBackup(regularSync, actionDescription: "remove", among: pair, isSameDrive: isSame).allowed)
        #expect(!ClientDrivePolicy.canModifyRegularBackup(regularSync, actionDescription: "convert to a client drive", among: pair, isSameDrive: isSame).allowed)

        // Adding a second separate regular Sync backup unlocks modifying the first one.
        let secondRegular = BackupDestination(
            primarySessionID: primary.id,
            backupURL: tmp.appendingPathComponent("DiskRegular2/Shoot", isDirectory: true),
            volumeName: "RAID2", syncMode: .sync, role: .regular
        )
        #expect(ClientDrivePolicy.canModifyRegularBackup(regularSync, actionDescription: "remove", among: [regularSync, secondRegular, client], isSameDrive: isSame).allowed)
    }

    @Test("Deleting and editing leaves no _Parity folder on client drive while regular drive archives them")
    func clientDriveCleanWhileRegularArchives() throws {
        let tmp = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fm = FileManager.default
        let isSame = separateDiskCheck(under: tmp)
        let old = Date().addingTimeInterval(-600)
        let newer = Date().addingTimeInterval(-60)

        let primary = tmp.appendingPathComponent("DiskPrimary/Shoot", isDirectory: true)
        let regDir = tmp.appendingPathComponent("DiskRegular/Shoot", isDirectory: true)
        let clientDir = tmp.appendingPathComponent("DiskClient/Shoot", isDirectory: true)
        try fm.createDirectory(at: primary.appendingPathComponent("Output", isDirectory: true), withIntermediateDirectories: true)
        try fm.createDirectory(at: regDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: clientDir, withIntermediateDirectories: true)

        let noteURL = primary.appendingPathComponent("Output/notes.txt")
        let dropURL = primary.appendingPathComponent("Output/drop.txt")
        try Data("version-1".utf8).write(to: noteURL)
        try Data("remove-me".utf8).write(to: dropURL)
        try setMtime(noteURL, old)
        try setMtime(dropURL, old)

        let session = SessionRef(url: primary)
        let regular = BackupDestination(primarySessionID: session.id, backupURL: regDir, volumeName: "RAID", syncMode: .sync, role: .regular)
        let client = BackupDestination(primarySessionID: session.id, backupURL: clientDir, volumeName: "ClientSSD", syncMode: .sync, role: .client)
        let all = [regular, client]
        let store = try IndexStore(directory: tmp.appendingPathComponent("Store", isDirectory: true))
        let audit = AuditLog(directory: tmp.appendingPathComponent("Audit", isDirectory: true))
        var policy = BackupSyncPolicy(settleWindow: 0)
        policy.writesLogsToBackup = true

        // Initial sync to both drives.
        let seedReg = BackupSyncer.execute(
            plan: BackupPlanner.plan(primarySession: session, destination: regular, store: store, policy: policy, regularBackups: all, isSameDrive: isSame),
            store: store, audit: audit
        )
        let seedClient = BackupSyncer.execute(
            plan: BackupPlanner.plan(primarySession: session, destination: client, store: store, policy: policy, regularBackups: all, isSameDrive: isSame),
            store: store, audit: audit
        )
        #expect(seedReg.succeeded && seedClient.succeeded)
        // Regular drive writes logs under _Parity; client drive has NO _Parity folder at all.
        #expect(fm.fileExists(atPath: regDir.appendingPathComponent("_Parity").path))
        #expect(!fm.fileExists(atPath: clientDir.appendingPathComponent("_Parity").path))

        // Edit notes.txt and delete drop.txt in primary.
        try Data("version-2-updated".utf8).write(to: noteURL)
        try setMtime(noteURL, newer)
        try fm.removeItem(at: dropURL)

        // Sync both drives.
        let resReg = BackupSyncer.execute(
            plan: BackupPlanner.plan(primarySession: session, destination: regular, store: store, policy: policy, regularBackups: all, isSameDrive: isSame),
            store: store, audit: audit
        )
        let resClient = BackupSyncer.execute(
            plan: BackupPlanner.plan(primarySession: session, destination: client, store: store, policy: policy, regularBackups: all, isSameDrive: isSame),
            store: store, audit: audit
        )
        #expect(resReg.succeeded && resReg.archivedCount == 1)
        #expect(resClient.succeeded && resClient.deletedCount == 1 && resClient.archivedCount == 0)

        // Client drive has updated notes.txt, no drop.txt, and still NO _Parity folder.
        #expect(try String(contentsOf: clientDir.appendingPathComponent("Output/notes.txt"), encoding: .utf8) == "version-2-updated")
        #expect(!fm.fileExists(atPath: clientDir.appendingPathComponent("Output/drop.txt").path))
        #expect(!fm.fileExists(atPath: clientDir.appendingPathComponent("_Parity").path))

        // Regular drive archived both the replaced notes.txt and the removed drop.txt.
        #expect(resReg.archiveFolderURL != nil)
        if let arch = resReg.archiveFolderURL {
            #expect(fm.fileExists(atPath: arch.appendingPathComponent("Output/notes.txt").path))
            #expect(fm.fileExists(atPath: arch.appendingPathComponent("Output/drop.txt").path))
        }
    }

    @Test("Previews and caches copy to client drive and not regular drive, including in fan-out")
    func previewsAndCachesInFanout() throws {
        let tmp = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fm = FileManager.default
        let isSame = separateDiskCheck(under: tmp)
        let old = Date().addingTimeInterval(-600)

        let primary = tmp.appendingPathComponent("DiskPrimary/Shoot", isDirectory: true)
        let regDir = tmp.appendingPathComponent("DiskRegular/Shoot", isDirectory: true)
        let clientDir = tmp.appendingPathComponent("DiskClient/Shoot", isDirectory: true)
        let cacheDir = primary.appendingPathComponent("Capture/CaptureOne/Cache/Proxies", isDirectory: true)
        try fm.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: regDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: clientDir, withIntermediateDirectories: true)

        let cr3 = SyntheticCR3.make(.init(dateTimeOriginal: "2026:03:01 12:00:01", fileNumber: 1, payloadSize: 3 << 20, seed: 7))
        let cr3URL = primary.appendingPathComponent("Capture/IMG_0001.CR3")
        try cr3.write(to: cr3URL)
        try setMtime(cr3URL, old)

        let copURL = cacheDir.appendingPathComponent("IMG_0001.CR3.cop")
        try Data(repeating: 0xAB, count: 64 << 10).write(to: copURL)
        try setMtime(copURL, old)

        let session = SessionRef(url: primary)
        let regular = BackupDestination(primarySessionID: session.id, backupURL: regDir, volumeName: "RAID", syncMode: .sync, role: .regular)
        let client = BackupDestination(primarySessionID: session.id, backupURL: clientDir, volumeName: "ClientSSD", syncMode: .sync, role: .client)
        let all = [regular, client]
        let store = try IndexStore(directory: tmp.appendingPathComponent("Store", isDirectory: true))
        var policy = BackupSyncPolicy(settleWindow: 0)
        policy.includeCaptureOneCaches = false

        let regPlan = BackupPlanner.plan(primarySession: session, destination: regular, store: store, policy: policy, regularBackups: all, isSameDrive: isSame)
        let clientPlan = BackupPlanner.plan(primarySession: session, destination: client, store: store, policy: policy, regularBackups: all, isSameDrive: isSame)

        let results = BackupSyncer.executeFanout(plans: [regPlan, clientPlan], store: store, audit: nil)
        #expect(results.count == 2)
        let allOK = results.allSatisfy(\.succeeded)
        #expect(allOK)

        // Both got the shared CR3 (via fan-out), ONLY the client drive got the .cop preview cache.
        #expect(fm.fileExists(atPath: regDir.appendingPathComponent("Capture/IMG_0001.CR3").path))
        #expect(fm.fileExists(atPath: clientDir.appendingPathComponent("Capture/IMG_0001.CR3").path))
        #expect(!fm.fileExists(atPath: regDir.appendingPathComponent("Capture/CaptureOne/Cache/Proxies/IMG_0001.CR3.cop").path))
        #expect(fm.fileExists(atPath: clientDir.appendingPathComponent("Capture/CaptureOne/Cache/Proxies/IMG_0001.CR3.cop").path))
    }

    @Test("Disconnected up-to-date regular backup allows client removals; behind regular backup defers removals while new files still copy")
    func regularBackupUpToDateGuardOfflineAndBehind() throws {
        let tmp = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fm = FileManager.default
        let isSame = separateDiskCheck(under: tmp)
        let old = Date().addingTimeInterval(-600)
        let newer = Date().addingTimeInterval(-60)

        let primary = tmp.appendingPathComponent("DiskPrimary/Shoot", isDirectory: true)
        let regDir = tmp.appendingPathComponent("DiskRegular/Shoot", isDirectory: true)
        let clientDir = tmp.appendingPathComponent("DiskClient/Shoot", isDirectory: true)
        try fm.createDirectory(at: primary.appendingPathComponent("Output", isDirectory: true), withIntermediateDirectories: true)
        try fm.createDirectory(at: regDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: clientDir, withIntermediateDirectories: true)

        let safeFile = primary.appendingPathComponent("Output/synced_to_both.txt")
        let clientOnlyVersion = primary.appendingPathComponent("Output/client_only_edit.txt")
        try Data("both-v1".utf8).write(to: safeFile)
        try Data("client-v1".utf8).write(to: clientOnlyVersion)
        try setMtime(safeFile, old)
        try setMtime(clientOnlyVersion, old)

        let session = SessionRef(url: primary)
        let regular = BackupDestination(primarySessionID: session.id, backupURL: regDir, volumeName: "RAID", syncMode: .sync, role: .regular)
        let client = BackupDestination(primarySessionID: session.id, backupURL: clientDir, volumeName: "ClientSSD", syncMode: .sync, role: .client)
        let all = [regular, client]
        let store = try IndexStore(directory: tmp.appendingPathComponent("Store", isDirectory: true))
        let policy = BackupSyncPolicy(settleWindow: 0)

        // Sync both drives with v1, then edit client_only_edit.txt to v2 and sync ONLY the client drive
        // so RAID is behind on client_only_edit.txt.
        #expect(BackupSyncer.execute(
            plan: BackupPlanner.plan(primarySession: session, destination: regular, store: store, policy: policy, regularBackups: all, isSameDrive: isSame),
            store: store, audit: nil
        ).succeeded)
        #expect(BackupSyncer.execute(
            plan: BackupPlanner.plan(primarySession: session, destination: client, store: store, policy: policy, regularBackups: all, isSameDrive: isSame),
            store: store, audit: nil
        ).succeeded)

        try Data("client-v2-unbacked-on-raid".utf8).write(to: clientOnlyVersion)
        try setMtime(clientOnlyVersion, newer)
        // Client replaces v1 with v2 (allowed because RAID HAS verified v1!).
        #expect(BackupSyncer.execute(
            plan: BackupPlanner.plan(primarySession: session, destination: client, store: store, policy: policy, regularBackups: all, isSameDrive: isSame),
            store: store, audit: nil
        ).succeeded)

        // Disconnect the regular backup completely (remove its directory to simulate unplugged drive).
        try fm.removeItem(at: regDir)

        // Now remove BOTH files on primary and add a brand-new file.
        try fm.removeItem(at: safeFile)
        try fm.removeItem(at: clientOnlyVersion)
        let brandNew = primary.appendingPathComponent("Output/brand_new.txt")
        try Data("fresh-file".utf8).write(to: brandNew)
        try setMtime(brandNew, newer)

        let plan = BackupPlanner.plan(primarySession: session, destination: client, store: store, policy: policy, regularBackups: all, isSameDrive: isSame)
        // synced_to_both.txt IS verified in RAID's offline records -> scheduled for deletion!
        #expect(plan.archives.map(\.relativePath) == ["Output/synced_to_both.txt"])
        // client_only_edit.txt v2 is NOT verified in RAID -> deferred waiting on RAID!
        #expect(plan.deferredForRegularBackup.map(\.relativePath) == ["Output/client_only_edit.txt"])
        #expect(plan.waitingOnRegularBackups == ["RAID"])
        // Brand-new file still copies!
        #expect(plan.copies.map(\.relativePath) == ["Output/brand_new.txt"])

        let res = BackupSyncer.execute(plan: plan, store: store, audit: nil)
        #expect(res.copiedCount == 1)
        #expect(res.deletedCount == 1)
        #expect(res.deferredForRegularBackupCount == 1)
        #expect(res.waitingOnRegularBackups == ["RAID"])
        #expect(!res.succeeded)
        #expect(fm.fileExists(atPath: clientDir.appendingPathComponent("Output/brand_new.txt").path))
        #expect(!fm.fileExists(atPath: clientDir.appendingPathComponent("Output/synced_to_both.txt").path))
        #expect(fm.fileExists(atPath: clientDir.appendingPathComponent("Output/client_only_edit.txt").path))
    }

    @Test("Trashed frames are never on client drive, not reported missing, and come back if restored")
    func trashedFramesExcludedAndRestorable() throws {
        let tmp = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fm = FileManager.default
        let isSame = separateDiskCheck(under: tmp)
        let old = Date().addingTimeInterval(-600)

        let primary = tmp.appendingPathComponent("DiskPrimary/Shoot", isDirectory: true)
        let regDir = tmp.appendingPathComponent("DiskRegular/Shoot", isDirectory: true)
        let clientDir = tmp.appendingPathComponent("DiskClient/Shoot", isDirectory: true)
        try fm.createDirectory(at: primary.appendingPathComponent("Capture", isDirectory: true), withIntermediateDirectories: true)
        try fm.createDirectory(at: primary.appendingPathComponent("Trash", isDirectory: true), withIntermediateDirectories: true)
        try fm.createDirectory(at: regDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: clientDir, withIntermediateDirectories: true)

        let cr3A = SyntheticCR3.make(.init(dateTimeOriginal: "2026:03:01 10:00:01", fileNumber: 1, payloadSize: 64 << 10, seed: 1))
        let cr3B = SyntheticCR3.make(.init(dateTimeOriginal: "2026:03:01 10:00:02", fileNumber: 2, payloadSize: 64 << 10, seed: 2))
        let aURL = primary.appendingPathComponent("Capture/A.CR3")
        let bURL = primary.appendingPathComponent("Capture/B.CR3")
        let trashedSidecar = primary.appendingPathComponent("Trash/old.txt")
        try cr3A.write(to: aURL); try setMtime(aURL, old)
        try cr3B.write(to: bURL); try setMtime(bURL, old)
        try Data("in-trash".utf8).write(to: trashedSidecar); try setMtime(trashedSidecar, old)

        let session = SessionRef(url: primary)
        let regular = BackupDestination(primarySessionID: session.id, backupURL: regDir, volumeName: "RAID", syncMode: .sync, role: .regular)
        let client = BackupDestination(primarySessionID: session.id, backupURL: clientDir, volumeName: "ClientSSD", syncMode: .sync, role: .client)
        let all = [regular, client]
        let store = try IndexStore(directory: tmp.appendingPathComponent("Store", isDirectory: true))
        let policy = BackupSyncPolicy(settleWindow: 0)

        // Sync both drives initially.
        #expect(BackupSyncer.execute(
            plan: BackupPlanner.plan(primarySession: session, destination: regular, store: store, policy: policy, regularBackups: all, isSameDrive: isSame),
            store: store, audit: nil
        ).succeeded)
        #expect(BackupSyncer.execute(
            plan: BackupPlanner.plan(primarySession: session, destination: client, store: store, policy: policy, regularBackups: all, isSameDrive: isSame),
            store: store, audit: nil
        ).succeeded)
        #expect(!fm.fileExists(atPath: clientDir.appendingPathComponent("Trash").path))

        // Move B.CR3 to Trash in primary.
        let bTrashedURL = primary.appendingPathComponent("Trash/B.CR3")
        try fm.moveItem(at: bURL, to: bTrashedURL)

        // Client plan must NOT flag B.CR3 as backup-only and must delete Capture/B.CR3 cleanly (RAID has B verified).
        let trashPlan = BackupPlanner.plan(primarySession: session, destination: client, store: store, policy: policy, regularBackups: all, isSameDrive: isSame)
        #expect(!trashPlan.requiresBackupOnlyConfirmation)
        #expect(trashPlan.archives.map(\.relativePath) == ["Capture/B.CR3"])
        #expect(BackupSyncer.execute(plan: trashPlan, store: store, audit: nil).succeeded)
        #expect(!fm.fileExists(atPath: clientDir.appendingPathComponent("Capture/B.CR3").path))
        #expect(!fm.fileExists(atPath: clientDir.appendingPathComponent("Trash").path))

        // Verifier must NOT report Trash/B.CR3 or Trash/old.txt as missing from client drive.
        let snap = ProjectScanner.scan(sessions: [session], store: store)
        let status = BackupVerifier.check(primary: snap, destination: client, store: store, verifyHash: true, settleWindow: 0)
        #expect(status.isComplete)
        #expect(status.missingCount == 0)
        #expect(status.fileMissingCount == 0)
        #expect(!status.hasSessionTrash)

        // Restore B.CR3 from Trash back to Capture -> copies right back to client drive.
        try fm.moveItem(at: bTrashedURL, to: bURL)
        let restorePlan = BackupPlanner.plan(primarySession: session, destination: client, store: store, policy: policy, regularBackups: all, isSameDrive: isSame)
        #expect(restorePlan.copies.map(\.relativePath) == ["Capture/B.CR3"])
        #expect(BackupSyncer.execute(plan: restorePlan, store: store, audit: nil).succeeded)
        #expect(fm.fileExists(atPath: clientDir.appendingPathComponent("Capture/B.CR3").path))
    }

    @Test("Verified client-drive copy allows clearing a card frame; trashed frame requires a regular backup")
    func cardClearingWithClientDriveAndTrash() throws {
        let tmp = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fm = FileManager.default
        let isSame = separateDiskCheck(under: tmp)
        let old = Date().addingTimeInterval(-600)

        let primary = tmp.appendingPathComponent("DiskPrimary/Shoot", isDirectory: true)
        let clientDir = tmp.appendingPathComponent("DiskClient/Shoot", isDirectory: true)
        let cardDir = tmp.appendingPathComponent("DiskCard/DCIM/100CANON", isDirectory: true)
        try fm.createDirectory(at: primary.appendingPathComponent("Capture", isDirectory: true), withIntermediateDirectories: true)
        try fm.createDirectory(at: primary.appendingPathComponent("Trash", isDirectory: true), withIntermediateDirectories: true)
        try fm.createDirectory(at: clientDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: cardDir, withIntermediateDirectories: true)

        let cr3Keep = SyntheticCR3.make(.init(dateTimeOriginal: "2026:03:01 11:00:01", fileNumber: 10, payloadSize: 64 << 10, seed: 10))
        let cr3Trash = SyntheticCR3.make(.init(dateTimeOriginal: "2026:03:01 11:00:02", fileNumber: 11, payloadSize: 64 << 10, seed: 11))
        let pKeep = primary.appendingPathComponent("Capture/K.CR3")
        let pTrash = primary.appendingPathComponent("Trash/T.CR3")
        let cKeep = cardDir.appendingPathComponent("K.CR3")
        let cTrash = cardDir.appendingPathComponent("T.CR3")
        try cr3Keep.write(to: pKeep); try setMtime(pKeep, old)
        try cr3Trash.write(to: pTrash); try setMtime(pTrash, old)
        try cr3Keep.write(to: cKeep); try setMtime(cKeep, old)
        try cr3Trash.write(to: cTrash); try setMtime(cTrash, old)

        let session = SessionRef(url: primary)
        let client = BackupDestination(primarySessionID: session.id, backupURL: clientDir, volumeName: "ClientSSD", syncMode: .sync, role: .client)
        let store = try IndexStore(directory: tmp.appendingPathComponent("Store", isDirectory: true))
        let audit = AuditLog(directory: tmp.appendingPathComponent("Audit", isDirectory: true))

        // Sync K.CR3 to client drive and verify.
        let syncRes = BackupSyncer.execute(
            plan: BackupPlanner.plan(primarySession: session, destination: client, store: store, policy: BackupSyncPolicy(settleWindow: 0)),
            store: store, audit: nil
        )
        #expect(syncRes.succeeded)

        let snap = ProjectScanner.scan(sessions: [session], store: store)
        _ = BackupVerifier.check(primary: snap, destination: client, store: store, verifyHash: true, settleWindow: 0)

        let cardRef = CardRef(id: "card1", volumeURL: tmp.appendingPathComponent("DiskCard", isDirectory: true), name: "CARD", isRemovable: true)
        let cardFiles = CardScanner.scan(cardRef)
        let report = Reconciler.reconcile(card: cardRef, files: cardFiles, project: snap)
        let keepItem = try #require(report.items.first { $0.file.url.lastPathComponent == "K.CR3" })
        let trashItem = try #require(report.items.first { $0.file.url.lastPathComponent == "T.CR3" })

        let op = Operator(store: store, audit: audit, isSameDrive: isSame)

        // K.CR3 is verified on client drive -> card clearing succeeds!
        _ = try op.deleteFromCard(keepItem, cardID: cardRef.id, backupDestinations: [client])
        #expect(!fm.fileExists(atPath: cKeep.path))

        // T.CR3 is in Trash and only a client drive exists -> refused, kept on card!
        #expect(throws: ParityError.self) {
            _ = try op.deleteFromCard(trashItem, cardID: cardRef.id, backupDestinations: [client])
        }
        #expect(fm.fileExists(atPath: cTrash.path))
    }

    @Test("Bulk removals and backup-only captures are still held for review on a client drive")
    func safetyHoldsStillApplyOnClientDrive() throws {
        let tmp = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fm = FileManager.default
        let isSame = separateDiskCheck(under: tmp)
        let old = Date().addingTimeInterval(-600)

        let primary = tmp.appendingPathComponent("DiskPrimary/Shoot", isDirectory: true)
        let regDir = tmp.appendingPathComponent("DiskRegular/Shoot", isDirectory: true)
        let clientDir = tmp.appendingPathComponent("DiskClient/Shoot", isDirectory: true)
        try fm.createDirectory(at: primary.appendingPathComponent("Capture", isDirectory: true), withIntermediateDirectories: true)
        try fm.createDirectory(at: regDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: clientDir, withIntermediateDirectories: true)

        for i in 0..<6 {
            let u = primary.appendingPathComponent("Capture/IMG_\(i).txt")
            try Data("file-\(i)".utf8).write(to: u)
            try setMtime(u, old)
        }

        let session = SessionRef(url: primary)
        let regular = BackupDestination(primarySessionID: session.id, backupURL: regDir, volumeName: "RAID", syncMode: .sync, role: .regular)
        let client = BackupDestination(primarySessionID: session.id, backupURL: clientDir, volumeName: "ClientSSD", syncMode: .sync, role: .client)
        let all = [regular, client]
        let store = try IndexStore(directory: tmp.appendingPathComponent("Store", isDirectory: true))
        var policy = BackupSyncPolicy(settleWindow: 0, bulkRemovalThresholdRatio: 0.25, bulkRemovalMinCount: 3)
        policy.substantialArchiveMinCount = 3

        #expect(BackupSyncer.execute(
            plan: BackupPlanner.plan(primarySession: session, destination: regular, store: store, policy: policy, regularBackups: all, isSameDrive: isSame),
            store: store, audit: nil
        ).succeeded)
        #expect(BackupSyncer.execute(
            plan: BackupPlanner.plan(primarySession: session, destination: client, store: store, policy: policy, regularBackups: all, isSameDrive: isSame),
            store: store, audit: nil
        ).succeeded)

        // Delete 4 files from primary (triggers bulk removal) + place a backup-only CR3 on client drive.
        for i in 0..<4 {
            try fm.removeItem(at: primary.appendingPathComponent("Capture/IMG_\(i).txt"))
        }
        let orphanCR3 = SyntheticCR3.make(.init(dateTimeOriginal: "2026:03:01 15:00:01", fileNumber: 99, payloadSize: 64 << 10, seed: 99))
        let orphanURL = clientDir.appendingPathComponent("Capture/ONLY_ON_CLIENT.CR3")
        try orphanCR3.write(to: orphanURL)
        try setMtime(orphanURL, old)

        let plan = BackupPlanner.plan(primarySession: session, destination: client, store: store, policy: policy, regularBackups: all, isSameDrive: isSame)
        #expect(plan.requiresBulkRemovalConfirmation)
        #expect(plan.requiresBackupOnlyConfirmation)
        #expect(plan.requiresConfirmation)

        let unapproved = BackupSyncer.execute(plan: plan, store: store, audit: nil)
        #expect(unapproved.confirmationBlocked)
        #expect(unapproved.deletedCount == 0)
        #expect(fm.fileExists(atPath: orphanURL.path))
    }

    @Test("Nominating a drive with existing _Parity keeps unverified captures and removes _Parity once empty")
    func clientArchiveCleanupProtectsUniqueCaptures() throws {
        let tmp = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fm = FileManager.default
        let isSame = separateDiskCheck(under: tmp)
        let old = Date().addingTimeInterval(-600)

        let primary = tmp.appendingPathComponent("DiskPrimary/Shoot", isDirectory: true)
        let regDir = tmp.appendingPathComponent("DiskRegular/Shoot", isDirectory: true)
        let clientDir = tmp.appendingPathComponent("DiskClient/Shoot", isDirectory: true)
        let archRun = clientDir.appendingPathComponent("_Parity/2026-03-01_120000/Capture", isDirectory: true)
        let archLogs = clientDir.appendingPathComponent("_Parity/Logs/2026-03-01", isDirectory: true)
        try fm.createDirectory(at: primary.appendingPathComponent("Capture", isDirectory: true), withIntermediateDirectories: true)
        try fm.createDirectory(at: regDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: archRun, withIntermediateDirectories: true)
        try fm.createDirectory(at: archLogs, withIntermediateDirectories: true)

        // One archived capture that ALSO exists intact in primary (safe to clear),
        // one archived capture that exists NOWHERE else (must be protected!),
        // and one log file inside _Parity/Logs (safe to clear).
        let sharedCR3 = SyntheticCR3.make(.init(dateTimeOriginal: "2026:03:01 10:00:01", fileNumber: 1, payloadSize: 64 << 10, seed: 1))
        let uniqueCR3 = SyntheticCR3.make(.init(dateTimeOriginal: "2026:03:01 10:00:02", fileNumber: 2, payloadSize: 64 << 10, seed: 2))
        try sharedCR3.write(to: primary.appendingPathComponent("Capture/SHARED.CR3"))
        try setMtime(primary.appendingPathComponent("Capture/SHARED.CR3"), old)
        try sharedCR3.write(to: archRun.appendingPathComponent("SHARED.CR3"))
        try uniqueCR3.write(to: archRun.appendingPathComponent("UNIQUE.CR3"))
        try Data("log line\n".utf8).write(to: archLogs.appendingPathComponent("sync.log"))

        let session = SessionRef(url: primary)
        let regular = BackupDestination(primarySessionID: session.id, backupURL: regDir, volumeName: "RAID", syncMode: .sync, role: .regular)
        let client = BackupDestination(primarySessionID: session.id, backupURL: clientDir, volumeName: "ClientSSD", syncMode: .sync, role: .client)
        let store = try IndexStore(directory: tmp.appendingPathComponent("Store", isDirectory: true))

        let plan = BackupArchiveReclaimer.planClientArchiveCleanup(
            primaryRoot: primary, destination: client, allDestinations: [regular, client], store: store, isSameDrive: isSame
        )
        #expect(plan.protectedCount == 1)
        #expect(plan.protectedPaths.contains { $0.hasSuffix("UNIQUE.CR3") })
        #expect(plan.entriesToRemove.contains { $0.relativePath.hasSuffix("SHARED.CR3") })
        #expect(plan.entriesToRemove.contains { $0.relativePath.hasSuffix("sync.log") })

        let res = BackupArchiveReclaimer.execute(plan: plan, audit: nil, store: store, regularBackups: [regular])
        #expect(res.succeeded)
        #expect(res.removedCount == 2)
        // UNIQUE.CR3 survived, so _Parity stays non-empty and the drive is NOT clean yet.
        #expect(fm.fileExists(atPath: archRun.appendingPathComponent("UNIQUE.CR3").path))
        #expect(!fm.fileExists(atPath: archRun.appendingPathComponent("SHARED.CR3").path))
        #expect(!fm.fileExists(atPath: archLogs.appendingPathComponent("sync.log").path))
        #expect(fm.fileExists(atPath: clientDir.appendingPathComponent("_Parity").path))

        // Once UNIQUE.CR3 is copied back to primary, clearing again removes it AND removes _Parity itself.
        try uniqueCR3.write(to: primary.appendingPathComponent("Capture/UNIQUE.CR3"))
        try setMtime(primary.appendingPathComponent("Capture/UNIQUE.CR3"), old)
        let plan2 = BackupArchiveReclaimer.planClientArchiveCleanup(
            primaryRoot: primary, destination: client, allDestinations: [regular, client], store: store, isSameDrive: isSame
        )
        #expect(plan2.protectedCount == 0)
        let res2 = BackupArchiveReclaimer.execute(plan: plan2, audit: nil, store: store, regularBackups: [regular])
        #expect(res2.succeeded && res2.removedCount == 1)
        #expect(!fm.fileExists(atPath: clientDir.appendingPathComponent("_Parity").path))
    }

    @Test("Wrap confirmation fails for each unmet condition, passes when clean, invalidates on later session edit, and appears in wrap report")
    func wrapHandoverConfirmationAndInvalidation() throws {
        let tmp = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fm = FileManager.default
        let isSame = separateDiskCheck(under: tmp)
        let old = Date().addingTimeInterval(-600)

        let primary = tmp.appendingPathComponent("DiskPrimary/Shoot", isDirectory: true)
        let regDir = tmp.appendingPathComponent("DiskRegular/Shoot", isDirectory: true)
        let clientDir = tmp.appendingPathComponent("DiskClient/Shoot", isDirectory: true)
        let cacheDir = primary.appendingPathComponent("Capture/CaptureOne/Cache/Proxies", isDirectory: true)
        try fm.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: regDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: clientDir, withIntermediateDirectories: true)

        let cr3 = SyntheticCR3.make(.init(dateTimeOriginal: "2026:03:01 12:00:01", fileNumber: 1, payloadSize: 64 << 10, seed: 3))
        let cr3URL = primary.appendingPathComponent("Capture/A.CR3")
        let copURL = cacheDir.appendingPathComponent("A.CR3.cop")
        try cr3.write(to: cr3URL); try setMtime(cr3URL, old)
        try Data(repeating: 0xCC, count: 8192).write(to: copURL); try setMtime(copURL, old)

        let session = SessionRef(url: primary)
        let regular = BackupDestination(primarySessionID: session.id, backupURL: regDir, volumeName: "RAID", syncMode: .sync, role: .regular)
        let client = BackupDestination(primarySessionID: session.id, backupURL: clientDir, volumeName: "ClientSSD", syncMode: .sync, role: .client)
        let all = [regular, client]
        let store = try IndexStore(directory: tmp.appendingPathComponent("Store", isDirectory: true))
        let policy = BackupSyncPolicy(settleWindow: 0)

        // Sync client ONLY first (regular backup is behind -> must fail handover!).
        #expect(BackupSyncer.execute(
            plan: BackupPlanner.plan(primarySession: session, destination: client, store: store, policy: policy, regularBackups: all, isSameDrive: isSame),
            store: store, audit: nil
        ).succeeded)

        let snap1 = ProjectScanner.scan(sessions: [session], store: store)
        let clientStatus1 = BackupVerifier.check(primary: snap1, destination: client, store: store, verifyHash: true, settleWindow: 0)
        let failRegularBehind = ClientDriveHandoverEvaluator.evaluate(
            primary: snap1, primarySession: session, destination: client, allDestinations: all,
            clientStatus: clientStatus1, basePolicy: policy, store: store, isSameDrive: isSame
        )
        #expect(!failRegularBehind.isReady)
        #expect(failRegularBehind.blockers.contains { $0.contains("RAID") && $0.contains("not up to date") })

        // Now sync and verify regular backup too -> should pass!
        #expect(BackupSyncer.execute(
            plan: BackupPlanner.plan(primarySession: session, destination: regular, store: store, policy: policy, regularBackups: all, isSameDrive: isSame),
            store: store, audit: nil
        ).succeeded)
        _ = BackupVerifier.check(primary: snap1, destination: regular, store: store, verifyHash: true, settleWindow: 0)

        // Test each extra blocker individually: _Parity, Trash, temp file, unverified preview cache.
        let fakeArchive = clientDir.appendingPathComponent("_Parity", isDirectory: true)
        try fm.createDirectory(at: fakeArchive, withIntermediateDirectories: true)
        let failArchive = ClientDriveHandoverEvaluator.evaluate(
            primary: snap1, primarySession: session, destination: client, allDestinations: all,
            clientStatus: BackupVerifier.check(primary: snap1, destination: client, store: store, verifyHash: true, settleWindow: 0),
            basePolicy: policy, store: store, isSameDrive: isSame
        )
        #expect(failArchive.blockers.contains { $0.contains("_Parity") })
        try fm.removeItem(at: fakeArchive)

        let fakeTrash = clientDir.appendingPathComponent("Trash", isDirectory: true)
        try fm.createDirectory(at: fakeTrash, withIntermediateDirectories: true)
        let failTrash = ClientDriveHandoverEvaluator.evaluate(
            primary: snap1, primarySession: session, destination: client, allDestinations: all,
            clientStatus: BackupVerifier.check(primary: snap1, destination: client, store: store, verifyHash: true, settleWindow: 0),
            basePolicy: policy, store: store, isSameDrive: isSame
        )
        #expect(failTrash.blockers.contains { $0.contains("Trash") })
        try fm.removeItem(at: fakeTrash)

        let fakeTemp = clientDir.appendingPathComponent("Capture/.A.CR3.deadbeef.parity-tmp")
        try Data("tmp".utf8).write(to: fakeTemp)
        let failTemp = ClientDriveHandoverEvaluator.evaluate(
            primary: snap1, primarySession: session, destination: client, allDestinations: all,
            clientStatus: BackupVerifier.check(primary: snap1, destination: client, store: store, verifyHash: true, settleWindow: 0),
            basePolicy: policy, store: store, isSameDrive: isSame
        )
        #expect(failTemp.blockers.contains { $0.contains("temporary") })
        try fm.removeItem(at: fakeTemp)

        // Now completely clean -> PASSES!
        let checkedAt = Date(timeIntervalSince1970: 1_800_000_000)
        let cleanStatus = BackupVerifier.check(primary: snap1, destination: client, store: store, verifyHash: true, settleWindow: 0)
        let pass = ClientDriveHandoverEvaluator.evaluate(
            primary: snap1, primarySession: session, destination: client, allDestinations: all,
            clientStatus: cleanStatus, basePolicy: policy, store: store, isSameDrive: isSame, now: checkedAt
        )
        #expect(pass.isReady, "Expected clean handover pass, got blockers: \(pass.blockers)")

        // Wrap report includes Client Drive label, handover result, and timestamp.
        let md = WrapNotes.formatMarkdownReport(
            project: snap1, days: [], gaps: [], resolutions: [:],
            backups: [cleanStatus], clientHandoverStatuses: [client.id: pass],
            generatedAt: checkedAt
        )
        #expect(md.contains("| ClientSSD | Client Drive |"))
        #expect(md.contains("### Client Drive Handover"))
        #expect(md.contains("Ready to hand over"))
        #expect(md.contains("2027-01-15"))

        // A later change to the session changes the fingerprint (invalidating the previous pass).
        try Data("later-export".utf8).write(to: primary.appendingPathComponent("Capture/late.txt"))
        let snap2 = ProjectScanner.scan(sessions: [session], store: store)
        let fpAfter = ClientDriveHandoverEvaluator.fingerprint(primary: snap2, sessionID: session.id, clientStatus: cleanStatus)
        #expect(fpAfter != pass.fingerprint)
    }

    @Test("Unmounted /Volumes/<Drive> is never treated as the same drive as a boot-volume session")
    func unmountedExternalVolumeIsNotSameDriveAsSession() throws {
        let tmp = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let sessionURL = tmp.appendingPathComponent("Shoot", isDirectory: true)
        try FileManager.default.createDirectory(at: sessionURL, withIntermediateDirectories: true)

        let unmountedA = URL(fileURLWithPath: "/Volumes/ParityTest_Unmounted_A_\(UUID().uuidString)/Shoot", isDirectory: true)
        let unmountedA2 = unmountedA.deletingLastPathComponent().appendingPathComponent("Other", isDirectory: true)
        let unmountedB = URL(fileURLWithPath: "/Volumes/ParityTest_Unmounted_B_\(UUID().uuidString)/Shoot", isDirectory: true)

        #expect(!BackupDiscovery.isOnSameDrive(unmountedA, as: sessionURL))
        #expect(!BackupDiscovery.isOnSameDrive(unmountedA, as: unmountedB))
        #expect(BackupDiscovery.isOnSameDrive(unmountedA, as: unmountedA2))

        // Qualifying regular backup still qualifies when its /Volumes/<Drive> is currently unplugged.
        let session = SessionRef(url: sessionURL)
        let reg = BackupDestination(primarySessionID: session.id, backupURL: unmountedA, volumeName: "RAID", volumeUUID: "UUID-A", syncMode: .sync, role: .regular)
        let client = BackupDestination(primarySessionID: session.id, backupURL: unmountedB, volumeName: "ClientSSD", volumeUUID: "UUID-B", syncMode: .sync, role: .client)
        #expect(ClientDrivePolicy.qualifyingRegularBackups(for: client, among: [reg, client]).map(\.id) == [reg.id])

        // Whole-drive destinations are rejected from client drive nomination.
        let wholeDrive = BackupDestination(primarySessionID: session.id, backupURL: URL(fileURLWithPath: "/Volumes/ParityTest_Whole_\(UUID().uuidString)", isDirectory: true), volumeName: "Whole", syncMode: .sync)
        #expect(!ClientDrivePolicy.canNominateAsClient(wholeDrive, among: [reg, wholeDrive]).isEligible)
    }

    @Test("Wrap handover succeeds after moving a CR3 into Trash and syncing both drives")
    func wrapHandoverSucceedsAfterMovingCR3ToTrash() throws {
        let tmp = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fm = FileManager.default
        let isSame = separateDiskCheck(under: tmp)
        let old = Date().addingTimeInterval(-600)

        let primary = tmp.appendingPathComponent("DiskPrimary/Shoot", isDirectory: true)
        let regDir = tmp.appendingPathComponent("DiskRegular/Shoot", isDirectory: true)
        let clientDir = tmp.appendingPathComponent("DiskClient/Shoot", isDirectory: true)
        try fm.createDirectory(at: primary.appendingPathComponent("Capture", isDirectory: true), withIntermediateDirectories: true)
        try fm.createDirectory(at: primary.appendingPathComponent("Trash", isDirectory: true), withIntermediateDirectories: true)
        try fm.createDirectory(at: regDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: clientDir, withIntermediateDirectories: true)

        let cr3A = SyntheticCR3.make(.init(dateTimeOriginal: "2026:03:01 12:00:01", fileNumber: 1, payloadSize: 64 << 10, seed: 21))
        let cr3B = SyntheticCR3.make(.init(dateTimeOriginal: "2026:03:01 12:00:02", fileNumber: 2, payloadSize: 64 << 10, seed: 22))
        let aURL = primary.appendingPathComponent("Capture/A.CR3")
        let bURL = primary.appendingPathComponent("Capture/B.CR3")
        try cr3A.write(to: aURL); try setMtime(aURL, old)
        try cr3B.write(to: bURL); try setMtime(bURL, old)

        let session = SessionRef(url: primary)
        let regular = BackupDestination(primarySessionID: session.id, backupURL: regDir, volumeName: "RAID", syncMode: .sync, role: .regular)
        let client = BackupDestination(primarySessionID: session.id, backupURL: clientDir, volumeName: "ClientSSD", syncMode: .sync, role: .client)
        let all = [regular, client]
        let store = try IndexStore(directory: tmp.appendingPathComponent("Store", isDirectory: true))
        let policy = BackupSyncPolicy(settleWindow: 0)

        #expect(BackupSyncer.execute(plan: BackupPlanner.plan(primarySession: session, destination: regular, store: store, policy: policy, regularBackups: all, isSameDrive: isSame), store: store, audit: nil).succeeded)
        #expect(BackupSyncer.execute(plan: BackupPlanner.plan(primarySession: session, destination: client, store: store, policy: policy, regularBackups: all, isSameDrive: isSame), store: store, audit: nil).succeeded)

        // Move B.CR3 to Trash (bumps ctime on APFS) and sync both drives.
        try fm.moveItem(at: bURL, to: primary.appendingPathComponent("Trash/B.CR3"))
        #expect(BackupSyncer.execute(plan: BackupPlanner.plan(primarySession: session, destination: regular, store: store, policy: policy, regularBackups: all, isSameDrive: isSame), store: store, audit: nil).succeeded)
        #expect(BackupSyncer.execute(plan: BackupPlanner.plan(primarySession: session, destination: client, store: store, policy: policy, regularBackups: all, isSameDrive: isSame), store: store, audit: nil).succeeded)

        let snap = ProjectScanner.scan(sessions: [session], store: store)
        let regStatus = BackupVerifier.check(primary: snap, destination: regular, store: store, verifyHash: true, settleWindow: 0)
        let clientStatus = BackupVerifier.check(primary: snap, destination: client, store: store, verifyHash: true, settleWindow: 0)

        let handover = ClientDriveHandoverEvaluator.evaluate(
            primary: snap, primarySession: session, destination: client, allDestinations: all,
            clientStatus: clientStatus, regularStatuses: [regular.id: regStatus],
            basePolicy: policy, store: store, isSameDrive: isSame
        )
        #expect(handover.isReady, "Handover must not deadlock after moving a CR3 to Trash: \(handover.blockers)")
    }

    @Test("Client drive self-heals a silently corrupted copy instead of deferring the repair")
    func clientDriveSelfHealsCorruptedCopy() throws {
        let tmp = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fm = FileManager.default
        let isSame = separateDiskCheck(under: tmp)
        let old = Date().addingTimeInterval(-600)

        let primary = tmp.appendingPathComponent("DiskPrimary/Shoot", isDirectory: true)
        let regDir = tmp.appendingPathComponent("DiskRegular/Shoot", isDirectory: true)
        let clientDir = tmp.appendingPathComponent("DiskClient/Shoot", isDirectory: true)
        try fm.createDirectory(at: primary.appendingPathComponent("Output", isDirectory: true), withIntermediateDirectories: true)
        try fm.createDirectory(at: regDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: clientDir, withIntermediateDirectories: true)

        let goodData = Data("intact-export-payload".utf8)
        let badData = Data("CORRUP-export-payload".utf8)
        let srcURL = primary.appendingPathComponent("Output/hero.txt")
        try goodData.write(to: srcURL); try setMtime(srcURL, old)

        let session = SessionRef(url: primary)
        let regular = BackupDestination(primarySessionID: session.id, backupURL: regDir, volumeName: "RAID", syncMode: .sync, role: .regular)
        let client = BackupDestination(primarySessionID: session.id, backupURL: clientDir, volumeName: "ClientSSD", syncMode: .sync, role: .client)
        let all = [regular, client]
        let store = try IndexStore(directory: tmp.appendingPathComponent("Store", isDirectory: true))
        let policy = BackupSyncPolicy(settleWindow: 0)

        #expect(BackupSyncer.execute(plan: BackupPlanner.plan(primarySession: session, destination: regular, store: store, policy: policy, regularBackups: all, isSameDrive: isSame), store: store, audit: nil).succeeded)
        #expect(BackupSyncer.execute(plan: BackupPlanner.plan(primarySession: session, destination: client, store: store, policy: policy, regularBackups: all, isSameDrive: isSame), store: store, audit: nil).succeeded)

        // Silently corrupt the client copy while preserving its size and mtime.
        let clientFile = clientDir.appendingPathComponent("Output/hero.txt")
        try badData.write(to: clientFile); try setMtime(clientFile, old)

        // Verifier detects mismatch; planner schedules self-healing repair (NOT deferred).
        let snap = ProjectScanner.scan(sessions: [session], store: store)
        let badStatus = BackupVerifier.check(primary: snap, destination: client, store: store, verifyHash: true, settleWindow: 0)
        #expect(badStatus.fileMismatchCount == 1)

        let repairPlan = BackupPlanner.plan(primarySession: session, destination: client, store: store, policy: policy, regularBackups: all, isSameDrive: isSame)
        #expect(repairPlan.deferredForRegularBackup.isEmpty)
        #expect(repairPlan.copies.first?.isRepair == true)
        let repairRes = BackupSyncer.execute(plan: repairPlan, store: store, audit: nil)
        #expect(repairRes.succeeded && repairRes.repairedCount == 1)
        #expect(try Data(contentsOf: clientFile) == goodData)
    }

    @Test("Empty Trash directory containing only .DS_Store on a client drive is removed by sync")
    func emptyTrashWithDSStoreIsCleanedUpOnClientDrive() throws {
        let tmp = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fm = FileManager.default
        let isSame = separateDiskCheck(under: tmp)
        let old = Date().addingTimeInterval(-600)

        let primary = tmp.appendingPathComponent("DiskPrimary/Shoot", isDirectory: true)
        let regDir = tmp.appendingPathComponent("DiskRegular/Shoot", isDirectory: true)
        let clientDir = tmp.appendingPathComponent("DiskClient/Shoot", isDirectory: true)
        try fm.createDirectory(at: primary.appendingPathComponent("Capture", isDirectory: true), withIntermediateDirectories: true)
        try fm.createDirectory(at: primary.appendingPathComponent("Trash", isDirectory: true), withIntermediateDirectories: true)
        try fm.createDirectory(at: regDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: clientDir.appendingPathComponent("Trash", isDirectory: true), withIntermediateDirectories: true)

        let src = primary.appendingPathComponent("Capture/note.txt")
        try Data("ok".utf8).write(to: src); try setMtime(src, old)
        try Data("finder".utf8).write(to: clientDir.appendingPathComponent("Trash/.DS_Store"))

        let session = SessionRef(url: primary)
        let regular = BackupDestination(primarySessionID: session.id, backupURL: regDir, volumeName: "RAID", syncMode: .sync, role: .regular)
        let client = BackupDestination(primarySessionID: session.id, backupURL: clientDir, volumeName: "ClientSSD", syncMode: .sync, role: .client)
        let all = [regular, client]
        let store = try IndexStore(directory: tmp.appendingPathComponent("Store", isDirectory: true))
        let policy = BackupSyncPolicy(settleWindow: 0)

        #expect(BackupSyncer.execute(plan: BackupPlanner.plan(primarySession: session, destination: regular, store: store, policy: policy, regularBackups: all, isSameDrive: isSame), store: store, audit: nil).succeeded)
        let firstPlan = BackupPlanner.plan(primarySession: session, destination: client, store: store, policy: policy, regularBackups: all, isSameDrive: isSame)
        #expect(firstPlan.hasExcludedTrashDirectory && firstPlan.hasWork)
        #expect(BackupSyncer.execute(plan: firstPlan, store: store, audit: nil).succeeded)
        #expect(!fm.fileExists(atPath: clientDir.appendingPathComponent("Trash").path))

        // Even when everything else is already in sync, a recreated Trash/.DS_Store triggers cleanup.
        try fm.createDirectory(at: clientDir.appendingPathComponent("Trash", isDirectory: true), withIntermediateDirectories: true)
        try Data("finder".utf8).write(to: clientDir.appendingPathComponent("Trash/.DS_Store"))
        let secondPlan = BackupPlanner.plan(primarySession: session, destination: client, store: store, policy: policy, regularBackups: all, isSameDrive: isSame)
        #expect(secondPlan.hasExcludedTrashDirectory && secondPlan.hasWork)
        #expect(BackupSyncer.execute(plan: secondPlan, store: store, audit: nil).succeeded)
        #expect(!fm.fileExists(atPath: clientDir.appendingPathComponent("Trash").path))
    }

    @Test("Date-corrected identical overwrites on regular backup still record verified hash for offline client removals")
    func dateCorrectedRegularBackupAllowsOfflineClientRemoval() throws {
        let tmp = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fm = FileManager.default
        let isSame = separateDiskCheck(under: tmp)
        let t1 = Date().addingTimeInterval(-900)
        let t2 = Date().addingTimeInterval(-300)

        let primary = tmp.appendingPathComponent("DiskPrimary/Shoot", isDirectory: true)
        let regDir = tmp.appendingPathComponent("DiskRegular/Shoot", isDirectory: true)
        let clientDir = tmp.appendingPathComponent("DiskClient/Shoot", isDirectory: true)
        try fm.createDirectory(at: primary.appendingPathComponent("Output", isDirectory: true), withIntermediateDirectories: true)
        try fm.createDirectory(at: regDir.appendingPathComponent("Output", isDirectory: true), withIntermediateDirectories: true)
        try fm.createDirectory(at: clientDir, withIntermediateDirectories: true)

        // Pre-seed RAID with identical bytes but a different mtime (simulating a Finder copy).
        let payload = Data("finder-copied-file".utf8)
        let srcURL = primary.appendingPathComponent("Output/clip.txt")
        let regFile = regDir.appendingPathComponent("Output/clip.txt")
        try payload.write(to: srcURL); try setMtime(srcURL, t1)
        try payload.write(to: regFile); try setMtime(regFile, t2)

        let session = SessionRef(url: primary)
        let regular = BackupDestination(primarySessionID: session.id, backupURL: regDir, volumeName: "RAID", syncMode: .sync, role: .regular)
        let client = BackupDestination(primarySessionID: session.id, backupURL: clientDir, volumeName: "ClientSSD", syncMode: .sync, role: .client)
        let all = [regular, client]
        let store = try IndexStore(directory: tmp.appendingPathComponent("Store", isDirectory: true))
        let policy = BackupSyncPolicy(settleWindow: 0)

        let regRes = BackupSyncer.execute(plan: BackupPlanner.plan(primarySession: session, destination: regular, store: store, policy: policy, regularBackups: all, isSameDrive: isSame), store: store, audit: nil)
        #expect(regRes.succeeded && regRes.datesCorrectedCount == 1)
        #expect(BackupSyncer.execute(plan: BackupPlanner.plan(primarySession: session, destination: client, store: store, policy: policy, regularBackups: all, isSameDrive: isSame), store: store, audit: nil).succeeded)

        // Disconnect regular backup and delete the file on primary -> client must be allowed to remove it.
        try fm.removeItem(at: regDir)
        try fm.removeItem(at: srcURL)
        let clientPlan = BackupPlanner.plan(primarySession: session, destination: client, store: store, policy: policy, regularBackups: all, isSameDrive: isSame)
        #expect(clientPlan.deferredForRegularBackup.isEmpty)
        #expect(clientPlan.archives.map(\.relativePath) == ["Output/clip.txt"])
    }
}
