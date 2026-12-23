import Foundation
import Testing
@testable import ParityCore

@Suite("Freshly formatted drives")
struct FreshDriveTests {
    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("parity-fresh-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("Only what macOS adds counts as empty")
    func emptiness() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(BackupDiscovery.isFreshlyFormatted(contentsOf: dir))
        for hidden in [".Spotlight-V100", ".fseventsd", ".Trashes", "System Volume Information"] {
            try FileManager.default.createDirectory(at: dir.appendingPathComponent(hidden), withIntermediateDirectories: true)
        }
        FileManager.default.createFile(atPath: dir.appendingPathComponent(".DS_Store").path, contents: Data())
        #expect(BackupDiscovery.isFreshlyFormatted(contentsOf: dir))
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("DCIM"), withIntermediateDirectories: true)
        #expect(!BackupDiscovery.isFreshlyFormatted(contentsOf: dir))
    }

    @Test("Size, age and contents all have to fit")
    func rules() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        // The temporary folder is on the startup disk, which is only considered when the test allows it.
        #expect(BackupDiscovery.freshlyFormattedDrive(at: dir, minimumCapacity: 1, maxAge: .infinity) == nil)
        let fresh = try #require(BackupDiscovery.freshlyFormattedDrive(at: dir, minimumCapacity: 1, maxAge: .infinity, allowStartupDisk: true))
        #expect(fresh.capacity > 0)
        // Too small for the minimum.
        #expect(BackupDiscovery.freshlyFormattedDrive(at: dir, minimumCapacity: .max, maxAge: .infinity, allowStartupDisk: true) == nil)
        // Formatted long ago (the startup volume is older than a second).
        #expect(BackupDiscovery.freshlyFormattedDrive(at: dir, minimumCapacity: 1, maxAge: 1, allowStartupDisk: true) == nil)
        // Holds files.
        FileManager.default.createFile(atPath: dir.appendingPathComponent("notes.txt").path, contents: Data("x".utf8))
        #expect(BackupDiscovery.freshlyFormattedDrive(at: dir, minimumCapacity: 1, maxAge: .infinity, allowStartupDisk: true) == nil)
    }
}
