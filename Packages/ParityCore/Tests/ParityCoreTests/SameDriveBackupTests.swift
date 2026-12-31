import Foundation
import Testing
@testable import ParityCore

@Suite("Same-drive backups")
struct SameDriveBackupTests {
    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("parity-samedrive-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("Folders on one volume are on the same drive, even before the backup folder exists")
    func sameVolume() throws {
        let root = try tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = root.appendingPathComponent("Shoot A", isDirectory: true)
        try FileManager.default.createDirectory(at: session, withIntermediateDirectories: true)
        let backup = root.appendingPathComponent("Backups/Shoot A", isDirectory: true)
        #expect(BackupDiscovery.isOnSameDrive(backup, as: session))
        try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true)
        #expect(BackupDiscovery.isOnSameDrive(backup, as: session))
    }

    @Test("The verifier flags a same-drive backup and the wrap report says so")
    func statusAndWrapNotes() throws {
        let root = try tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = root.appendingPathComponent("Shoot A", isDirectory: true)
        let backup = root.appendingPathComponent("Backups/Shoot A", isDirectory: true)
        for dir in [session, backup] {
            try FileManager.default.createDirectory(at: dir.appendingPathComponent("Capture"), withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: dir.appendingPathComponent("Shoot A.cosessiondb").path, contents: Data())
        }
        let ref = SessionRef(url: session)
        let project = ProjectScanner.scan(sessions: [ref], store: nil)
        let dest = BackupDestination(primarySessionID: ref.id, backupURL: backup, volumeName: "Macintosh HD")
        let status = BackupVerifier.check(primary: project, destination: dest, store: nil)
        #expect(status.isConnected && status.isOnSessionDrive)

        let notes = WrapNotes.format(project: project, days: [], gaps: [], resolutions: [:], backups: [status])
        #expect(notes.contains("Macintosh HD: ") && notes.contains("— same drive as the session"))

        var elsewhere = status
        elsewhere.isOnSessionDrive = false
        #expect(!WrapNotes.format(project: project, days: [], gaps: [], resolutions: [:], backups: [elsewhere])
            .contains("same drive"))
    }
}
