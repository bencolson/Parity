import Foundation
import Testing
@testable import ParityCore

@Suite("Backup Folder")
struct BackupFolderTests {
    private func session(_ name: String, in parent: URL) throws -> SessionRef {
        let dir = parent.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("Capture"), withIntermediateDirectories: true)
        try Data("db".utf8).write(to: dir.appendingPathComponent("\(name).cosessiondb"))
        return SessionRef(url: dir)
    }

    private func path(_ url: URL) -> String { url.resolvingSymlinksInPath().path }

    @Test func aDriveOrPlainFolderGetsAFolderNamedAfterTheSession() throws {
        let tmp = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let primary = try session("Shoot A", in: tmp.appendingPathComponent("Primary"))
        let drive = tmp.appendingPathComponent("Drive", isDirectory: true)
        _ = try session("Shoot B", in: drive)

        let folder = BackupDiscovery.backupFolder(for: primary, in: drive)
        #expect(path(folder) == path(drive) + "/Shoot A")
        #expect(!FileManager.default.fileExists(atPath: folder.path))

        // An empty folder already named after the session is the backup folder itself.
        let empty = drive.appendingPathComponent("Shoot A", isDirectory: true)
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        #expect(path(BackupDiscovery.backupFolder(for: primary, in: empty)) == path(empty))
        #expect(path(BackupDiscovery.backupFolder(for: primary, in: drive)) == path(empty))
    }

    @Test func anExistingCopyIsUsedWhereverItIsPickedFrom() throws {
        let tmp = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let primary = try session("Shoot A", in: tmp.appendingPathComponent("Primary"))
        let drive = tmp.appendingPathComponent("Drive", isDirectory: true)
        let copy = try session("Shoot A", in: drive.appendingPathComponent("Jobs/2026"))

        for chosen in [drive, drive.appendingPathComponent("Jobs"), copy.url, copy.captureFolder] {
            #expect(path(BackupDiscovery.backupFolder(for: primary, in: chosen)) == copy.url.path)
        }
    }

    /// Mirroring a session onto a whole drive would archive everything else on it.
    @Test func aWholeDriveIsNeverSyncedTo() throws {
        let tmp = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let primary = try session("Shoot A", in: tmp)
        let root = URL(fileURLWithPath: "/", isDirectory: true)
        #expect(BackupDiscovery.isVolumeRoot(root))
        #expect(!BackupDiscovery.isVolumeRoot(tmp))

        let dest = BackupDestination(primarySessionID: primary.id, backupURL: root, volumeName: "Drive", syncMode: .sync)
        let plan = BackupPlanner.plan(primarySession: primary, destination: dest, store: nil)
        #expect(plan.preflightIssue == .destinationIsWholeDrive)
        #expect(!plan.hasWork)
    }
}
