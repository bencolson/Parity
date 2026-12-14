import Foundation
import Testing
@testable import ParityCore

@Suite("Transfer logs")
struct TransferLogTests {
    @Test func linesReadAsPlainEnglish() {
        let at = Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 14, hour: 14, minute: 32, second: 7))!
        let copy = AuditLog.Entry(at: at, action: "backup-copy", source: "/Users/x/Pictures/Shoot/Capture/A_0001.CR3",
                                  destination: "/Volumes/SSD A/Shoot/Capture/A_0001.CR3", xxh64: "9f3a00000000c210",
                                  bytes: 27_400_000)
        #expect(TransferLog.line(for: copy) ==
                "14:32:07  Copied  Shoot/Capture/A_0001.CR3  /Users/x/Pictures → /Volumes/SSD A  (27.4 MB · xxHash64 9f3a00000000c210)")
        let archive = AuditLog.Entry(at: at, action: "backup-archive", source: "/Volumes/SSD A/Shoot/Capture/B.CR3",
                                     destination: "/Volumes/SSD A/Shoot/_Parity/2026-12-14_143207/Capture/B.CR3")
        #expect(TransferLog.line(for: archive) ==
                "14:32:07  Archived  Capture/B.CR3  /Volumes/SSD A/Shoot → /Volumes/SSD A/Shoot/_Parity/2026-12-14_143207")
        let move = AuditLog.Entry(at: at, action: "backup-move", source: "/Volumes/SSD A/Shoot/Capture/old.CR3",
                                  destination: "/Volumes/SSD A/Shoot/Selects/new.CR3", note: "dest=SSD A")
        #expect(TransferLog.line(for: move).hasSuffix("(on SSD A)"))
        #expect(TransferLog.line(for: move).contains("/Volumes/SSD A/Shoot/Capture/old.CR3 → /Volumes/SSD A/Shoot/Selects/new.CR3"))
    }

    @Test func writesDailyFilesWithMirrorAndPrunes() throws {
        let tmp = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let mirror = tmp.appendingPathComponent("Backup/_Parity/Logs", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp.appendingPathComponent("Backup"), withIntermediateDirectories: true)
        let audit = AuditLog(directory: tmp).mirrored(to: mirror)
        let day1 = Date(timeIntervalSince1970: 1_800_000_000)
        let day2 = day1.addingTimeInterval(86_400)
        audit.append(.init(at: day1, action: "backup-copy", source: "/a/x.CR3", destination: "/b/x.CR3"))
        audit.append(.init(at: day2, action: "backup-delete", destination: "/b/y.CR3"))

        let logs = try #require(audit.logsDirectory)
        for root in [logs, mirror] {
            let first = try String(contentsOf: TransferLog.fileURL(in: root, for: day1), encoding: .utf8)
            #expect(first.hasPrefix("Parity log for "))
            #expect(first.contains("Copied  x.CR3  /a → /b"))
            #expect(!first.contains("Deleted"))
            let second = try String(contentsOf: TransferLog.fileURL(in: root, for: day2), encoding: .utf8)
            #expect(second.contains("Deleted  /b/y.CR3"))
        }
        // The machine log keeps everything in one file.
        #expect(try String(contentsOf: audit.url, encoding: .utf8).split(separator: "\n").count == 2)

        // A mirror on a drive that's gone is skipped rather than recreated.
        let gone = tmp.appendingPathComponent("Unmounted/Shoot/_Parity/Logs")
        audit.mirrored(to: gone).append(.init(at: day1, action: "backup-copy", destination: "/b/z.CR3"))
        #expect(!FileManager.default.fileExists(atPath: tmp.appendingPathComponent("Unmounted").path))

        TransferLog.prune(root: logs, keepingDays: 0, now: day2.addingTimeInterval(86_400))
        #expect(!FileManager.default.fileExists(atPath: TransferLog.fileURL(in: logs, for: day1).path))
        #expect(FileManager.default.fileExists(atPath: TransferLog.fileURL(in: mirror, for: day1).path))
    }

    @Test func backupSyncLogsToTheDriveUnlessTurnedOff() throws {
        let tmp = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let primary = tmp.appendingPathComponent("Primary/Shoot", isDirectory: true)
        let backup = tmp.appendingPathComponent("Backup/Shoot", isDirectory: true)
        try FileManager.default.createDirectory(at: primary.appendingPathComponent("Output"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true)
        let file = primary.appendingPathComponent("Output/look.jpg")
        try Data("jpeg".utf8).write(to: file)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-120)], ofItemAtPath: file.path)
        let store = try IndexStore(directory: tmp.appendingPathComponent("Store"))
        let audit = AuditLog(directory: tmp.appendingPathComponent("Store"))
        let session = SessionRef(url: primary)
        let dest = BackupDestination(primarySessionID: session.id, backupURL: backup, volumeName: "Drive", syncMode: .sync)

        let plan = BackupPlanner.plan(primarySession: session, destination: dest, store: store, policy: BackupSyncPolicy(settleWindow: 20))
        #expect(BackupSyncer.execute(plan: plan, store: store, audit: audit).copiedCount == 1)
        let onDrive = TransferLog.fileURL(in: BackupSyncer.backupLogsDirectory(for: backup), for: Date())
        #expect(try String(contentsOf: onDrive, encoding: .utf8).contains("Copied  Shoot/Output/look.jpg"))
        // The log on the drive is never mistaken for session data.
        #expect(BackupPlanner.plan(primarySession: session, destination: dest, store: store, policy: BackupSyncPolicy(settleWindow: 20)).isEmpty)

        var quiet = BackupSyncPolicy(settleWindow: 20)
        quiet.writesLogsToBackup = false
        try FileManager.default.removeItem(at: BackupSyncer.backupLogsDirectory(for: backup))
        try Data("jpeg2".utf8).write(to: file)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-60)], ofItemAtPath: file.path)
        let replan = BackupPlanner.plan(primarySession: session, destination: dest, store: store, policy: quiet)
        #expect(BackupSyncer.execute(plan: replan, store: store, audit: audit).copiedCount == 1)
        #expect(!FileManager.default.fileExists(atPath: BackupSyncer.backupLogsDirectory(for: backup).path))
        #expect(try String(contentsOf: TransferLog.fileURL(in: try #require(audit.logsDirectory), for: Date()), encoding: .utf8)
            .components(separatedBy: "Copied  Shoot/Output/look.jpg").count == 3)
    }
}
