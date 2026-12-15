import Foundation
import Testing
@testable import ParityCore

@Suite("Untouched sessions")
struct UntouchedSessionTests {
    /// A session as Capture One creates it, before anything is shot.
    private func newSession(in tmp: URL) throws -> SessionRef {
        let root = tmp.appendingPathComponent("Shoot", isDirectory: true)
        for folder in ["Capture/CaptureOne/Cache/Thumbnails", "Capture/CaptureOne/Settings", "Output", "Selects", "Trash"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        for file in ["Shoot.cosessiondb", "Shoot.cosessiondb-wal", "Shoot.cosessiondb-shm", ".DS_Store",
                     "Capture/CaptureOne/Cache/Thumbnails/a.cot"] {
            try Data("x".utf8).write(to: root.appendingPathComponent(file))
        }
        return SessionRef(url: root)
    }

    @Test func newSessionIsUntouched() throws {
        let tmp = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: tmp) }
        #expect(SessionLocator.isUntouched(try newSession(in: tmp)))
    }

    @Test(arguments: ["Capture/A_0001.CR3", "Capture/Day 1/clip.MP4", "Selects/a.jpg", "Trash/A_0002.CR3", "Output/final.tif", "notes.txt"])
    func anyFileCountsAsUse(path: String) throws {
        let tmp = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let session = try newSession(in: tmp)
        let file = session.url.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: file)
        #expect(!SessionLocator.isUntouched(session))
    }

    @Test func unreadableSessionIsNotUntouched() throws {
        let tmp = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: tmp) }
        // Unplugged drive: the folder is gone.
        #expect(!SessionLocator.isUntouched(SessionRef(url: tmp.appendingPathComponent("Gone"))))
        // A folder that can't be listed might hold anything.
        let session = try newSession(in: tmp)
        let capture = session.captureFolder.path
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: capture)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: capture) }
        #expect(!SessionLocator.isUntouched(session))
    }
}
