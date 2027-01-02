import Foundation
import Testing
@testable import ParityCore

@Suite("Package folder backup (#132)")
struct PackageBackupTests {
    @Test("Package directories (.rtfd and .fcpbundle) are copied, verified, idempotent, and archived on removal")
    func packageContentsSyncVerifyAndArchive() throws {
        let tmp = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fm = FileManager.default

        let primaryURL = tmp.appendingPathComponent("Primary/Shoot", isDirectory: true)
        let backupURL = tmp.appendingPathComponent("Backup/Shoot", isDirectory: true)
        let store = try IndexStore(directory: tmp.appendingPathComponent("Store", isDirectory: true))
        try fm.createDirectory(at: primaryURL, withIntermediateDirectories: true)
        try fm.createDirectory(at: backupURL, withIntermediateDirectories: true)

        // `.rtfd` is registered as a macOS package on every machine (including CI); `.fcpbundle` is
        // a common pro-video package when Final Cut Pro is installed.
        let rtfd = primaryURL.appendingPathComponent("Output/Notes.rtfd", isDirectory: true)
        let fcp = primaryURL.appendingPathComponent("Output/Edit.fcpbundle/Event", isDirectory: true)
        try fm.createDirectory(at: rtfd, withIntermediateDirectories: true)
        try fm.createDirectory(at: fcp, withIntermediateDirectories: true)
        #expect((try? rtfd.resourceValues(forKeys: [.isPackageKey]).isPackage) == true)

        let rtfFile = rtfd.appendingPathComponent("TXT.rtf")
        let imgFile = rtfd.appendingPathComponent("diagram.png")
        let fcpFile = fcp.appendingPathComponent("CurrentVersion.fcpevent")
        try Data("{\\rtf1 notes}".utf8).write(to: rtfFile)
        try Data(repeating: 0xAB, count: 8192).write(to: imgFile)
        try Data(repeating: 0xCD, count: 16384).write(to: fcpFile)

        let session = SessionRef(url: primaryURL)
        let dest = BackupDestination(primarySessionID: session.id, backupURL: backupURL, volumeName: "DriveA", syncMode: .sync)
        let policy = BackupSyncPolicy(archiveRemovedFiles: true, settleWindow: 0)

        // 1. Initial sync copies every nested file inside both packages.
        let plan1 = BackupPlanner.plan(primarySession: session, destination: dest, store: store, policy: policy)
        #expect(plan1.copies.count == 3)
        let res1 = BackupSyncer.execute(plan: plan1, store: store, audit: nil)
        #expect(res1.succeeded && res1.copiedCount == 3)
        #expect(fm.fileExists(atPath: backupURL.appendingPathComponent("Output/Notes.rtfd/TXT.rtf").path))
        #expect(fm.fileExists(atPath: backupURL.appendingPathComponent("Output/Notes.rtfd/diagram.png").path))
        #expect(fm.fileExists(atPath: backupURL.appendingPathComponent("Output/Edit.fcpbundle/Event/CurrentVersion.fcpevent").path))

        // 2. Verification enumerates files inside packages too.
        let verifiedFiles = BackupVerifier.otherSessionFiles(in: primaryURL, now: Date().addingTimeInterval(60), settleWindow: 0)
        let verifiedPaths = Set(verifiedFiles.map(\.0))
        #expect(verifiedPaths.contains("Output/Notes.rtfd/TXT.rtf"))
        #expect(verifiedPaths.contains("Output/Notes.rtfd/diagram.png"))
        #expect(verifiedPaths.contains("Output/Edit.fcpbundle/Event/CurrentVersion.fcpevent"))

        // 3. Second sync is a clean no-op.
        let plan2 = BackupPlanner.plan(primarySession: session, destination: dest, store: store, policy: policy)
        #expect(!plan2.hasWork)

        // 4. Removing a file inside the package follows normal archive rules into `_Parity`.
        try fm.removeItem(at: imgFile)
        let plan3 = BackupPlanner.plan(primarySession: session, destination: dest, store: store, policy: policy)
        #expect(plan3.archives.map(\.relativePath) == ["Output/Notes.rtfd/diagram.png"])
        let res3 = BackupSyncer.execute(plan: plan3, store: store, audit: nil)
        #expect(res3.succeeded && res3.archivedCount == 1)
        #expect(!fm.fileExists(atPath: backupURL.appendingPathComponent("Output/Notes.rtfd/diagram.png").path))
        let archiveFolder = try #require(res3.archiveFolderURL)
        #expect(fm.fileExists(atPath: archiveFolder.appendingPathComponent("Output/Notes.rtfd/diagram.png").path))

        // 5. Archive reclaimer sees archived files nested inside packages too.
        let reclaimPlan = BackupArchiveReclaimer.plan(
            primaryRoot: primaryURL, backupRoot: backupURL, destinationID: dest.id,
            volumeName: dest.volumeName, targetBytesToFree: 0, store: store
        )
        #expect(reclaimPlan.entriesToRemove.contains { $0.relativePath.hasSuffix("Output/Notes.rtfd/diagram.png") })
    }
}
