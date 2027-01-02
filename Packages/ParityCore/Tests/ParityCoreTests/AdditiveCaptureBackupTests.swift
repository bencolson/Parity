import Foundation
import Testing
@testable import ParityCore

@Suite("Keep copying new captures when sync is held or blocked (#129)")
struct AdditiveCaptureBackupTests {
    private func setMtime(_ url: URL, _ date: Date) throws {
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }

    @Test("10+ changed .cos sidecars and one new CR3: the new CR3 copies while overwrites stay held")
    func newCaptureCopiesWhileSubstantialOverwritesStayHeld() throws {
        let tmp = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fm = FileManager.default
        let old = Date().addingTimeInterval(-600)
        let newer = Date().addingTimeInterval(-60)

        let primary = tmp.appendingPathComponent("Primary/Shoot", isDirectory: true)
        let backup = tmp.appendingPathComponent("Backup/Shoot", isDirectory: true)
        let settingsDir = primary.appendingPathComponent("Capture/CaptureOne/Settings160", isDirectory: true)
        try fm.createDirectory(at: settingsDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: backup, withIntermediateDirectories: true)

        let store = try IndexStore(directory: tmp.appendingPathComponent("Store", isDirectory: true))
        for i in 0..<12 {
            let cos = settingsDir.appendingPathComponent("IMG_\(String(format: "%04d", i)).CR3.cos")
            try Data("<cos v='1' id='\(i)'/>".utf8).write(to: cos)
            try setMtime(cos, old)
        }

        let session = SessionRef(url: primary)
        let dest = BackupDestination(primarySessionID: session.id, backupURL: backup, volumeName: "RAID", syncMode: .sync)
        let policy = BackupSyncPolicy(settleWindow: 0, substantialOverwriteMinCount: 10)

        let seed = BackupSyncer.execute(
            plan: BackupPlanner.plan(primarySession: session, destination: dest, store: store, policy: policy),
            store: store, audit: nil
        )
        #expect(seed.succeeded && seed.copiedCount == 12)

        // Edit all 12 .cos sidecars (triggers substantialOverwrites hold) AND shoot 1 brand-new CR3.
        for i in 0..<12 {
            let cos = settingsDir.appendingPathComponent("IMG_\(String(format: "%04d", i)).CR3.cos")
            try Data("<cos v='2-edited' id='\(i)'/>".utf8).write(to: cos)
            try setMtime(cos, newer)
        }
        let freshCR3 = SyntheticCR3.make(.init(dateTimeOriginal: "2026:03:01 12:00:01", fileNumber: 5001, payloadSize: 128 << 10, seed: 51))
        let freshCR3URL = primary.appendingPathComponent("Capture/IMG_5001.CR3")
        try freshCR3.write(to: freshCR3URL)
        try setMtime(freshCR3URL, newer)

        let plan = BackupPlanner.plan(primarySession: session, destination: dest, store: store, policy: policy)
        #expect(plan.requiresConfirmation)
        #expect(plan.holdReasons.contains(.substantialOverwrites(count: 12)))

        // Unapproved run copies the brand-new CR3 while keeping all 12 .cos overwrites held.
        let result = BackupSyncer.execute(plan: plan, store: store, audit: nil)
        #expect(result.confirmationBlocked)
        #expect(result.copiedCount == 1)
        #expect(try Data(contentsOf: backup.appendingPathComponent("Capture/IMG_5001.CR3")) == freshCR3)
        for i in 0..<12 {
            let bCos = backup.appendingPathComponent("Capture/CaptureOne/Settings160/IMG_\(String(format: "%04d", i)).CR3.cos")
            #expect(try String(contentsOf: bCos, encoding: .utf8) == "<cos v='1' id='\(i)'/>")
        }
    }

    @Test("Not enough space for the full plan: newest captures copy and the rest are reported")
    func lowSpaceCopiesNewestCapturesThatFitAndReportsRemainder() throws {
        let tmp = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fm = FileManager.default

        let primary = tmp.appendingPathComponent("Primary/ShootSpace", isDirectory: true)
        let backup = tmp.appendingPathComponent("Backup/ShootSpace", isDirectory: true)
        let settingsDir = primary.appendingPathComponent("Capture/CaptureOne/Settings160", isDirectory: true)
        try fm.createDirectory(at: settingsDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: backup, withIntermediateDirectories: true)

        let base = Date().addingTimeInterval(-3600)
        // Three CR3s (~200 KiB each), oldest -> newest, plus a tiny .cos sidecar that's even newer.
        let oldest = SyntheticCR3.make(.init(dateTimeOriginal: "2026:03:01 10:00:01", fileNumber: 1, payloadSize: 200_000, seed: 1))
        let middle = SyntheticCR3.make(.init(dateTimeOriginal: "2026:03:01 10:05:01", fileNumber: 2, payloadSize: 200_000, seed: 2))
        let newest = SyntheticCR3.make(.init(dateTimeOriginal: "2026:03:01 10:10:01", fileNumber: 3, payloadSize: 200_000, seed: 3))

        let pOld = primary.appendingPathComponent("Capture/IMG_0001.CR3")
        let pMid = primary.appendingPathComponent("Capture/IMG_0002.CR3")
        let pNew = primary.appendingPathComponent("Capture/IMG_0003.CR3")
        let pCos = settingsDir.appendingPathComponent("IMG_0003.CR3.cos")
        try oldest.write(to: pOld); try setMtime(pOld, base)
        try middle.write(to: pMid); try setMtime(pMid, base.addingTimeInterval(300))
        try newest.write(to: pNew); try setMtime(pNew, base.addingTimeInterval(600))
        try Data("<cos>newest</cos>".utf8).write(to: pCos); try setMtime(pCos, base.addingTimeInterval(900))

        let session = SessionRef(url: primary)
        let dest = BackupDestination(primarySessionID: session.id, backupURL: backup, volumeName: "TightDrive", syncMode: .sync)
        // Allow enough space for ~2 CR3s + headroom, NOT all 3 CR3s.
        let policy = BackupSyncPolicy(settleWindow: 0, spaceHeadroomBytes: 32_768, spaceHeadroomRatio: 0)
        let singleCR3Size = UInt64(newest.count)
        let budget: UInt64 = singleCR3Size * 2 + 65_536

        let plan = BackupPlanner.plan(
            primarySession: session,
            destination: dest,
            store: nil,
            policy: policy,
            availableDestinationBytesOverride: budget
        )
        #expect(plan.preflightIssue == nil)
        // Captures prioritized ahead of sidecars, newest first: IMG_0003 and IMG_0002 fit; IMG_0001 does not.
        #expect(plan.copies.contains { $0.relativePath == "Capture/IMG_0003.CR3" })
        #expect(plan.copies.contains { $0.relativePath == "Capture/IMG_0002.CR3" })
        #expect(!plan.copies.contains { $0.relativePath == "Capture/IMG_0001.CR3" })
        #expect(plan.spaceSkippedCopies.contains { $0.relativePath == "Capture/IMG_0001.CR3" })
        #expect(plan.skipped.contains { $0.relativePath == "Capture/IMG_0001.CR3" && $0.reason == .insufficientSpace })

        let res = BackupSyncer.execute(plan: plan, store: nil, audit: nil)
        #expect(res.preflightIssue == nil)
        #expect(res.spaceSkippedCount == plan.spaceSkippedCopies.count)
        #expect(fm.fileExists(atPath: backup.appendingPathComponent("Capture/IMG_0003.CR3").path))
        #expect(fm.fileExists(atPath: backup.appendingPathComponent("Capture/IMG_0002.CR3").path))
        #expect(!fm.fileExists(atPath: backup.appendingPathComponent("Capture/IMG_0001.CR3").path))
    }

    @Test("One illegal exFAT filename is skipped and reported while every other file copies")
    func illegalExFATFilenameSkippedWhileRestCopies() throws {
        let tmp = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fm = FileManager.default
        let old = Date().addingTimeInterval(-600)

        let primary = tmp.appendingPathComponent("Primary/ShootExFATPartial", isDirectory: true)
        let backup = tmp.appendingPathComponent("Backup/ShootExFATPartial", isDirectory: true)
        try fm.createDirectory(at: primary.appendingPathComponent("Capture"), withIntermediateDirectories: true)
        try fm.createDirectory(at: primary.appendingPathComponent("Output"), withIntermediateDirectories: true)
        try fm.createDirectory(at: backup, withIntermediateDirectories: true)

        let goodCR3 = SyntheticCR3.make(.init(dateTimeOriginal: "2026:03:01 11:00:01", fileNumber: 101, payloadSize: 128 << 10, seed: 11))
        let goodCR3URL = primary.appendingPathComponent("Capture/IMG_0101.CR3")
        let goodNoteURL = primary.appendingPathComponent("Output/notes.txt")
        let badNoteURL = primary.appendingPathComponent("Output/note?.txt")
        try goodCR3.write(to: goodCR3URL); try setMtime(goodCR3URL, old)
        try Data("ok".utf8).write(to: goodNoteURL); try setMtime(goodNoteURL, old)
        try Data("illegal".utf8).write(to: badNoteURL); try setMtime(badNoteURL, old)

        let session = SessionRef(url: primary)
        let dest = BackupDestination(primarySessionID: session.id, backupURL: backup, volumeName: "ExFATDrive", syncMode: .sync)
        let exfat = BackupVolumeProfile(filesystemType: "exfat", supportsExtendedAttributes: false, isCaseSensitive: false, supportsLargeFiles: true)

        let plan = BackupPlanner.plan(
            primarySession: session,
            destination: dest,
            store: nil,
            policy: BackupSyncPolicy(settleWindow: 0),
            destinationProfileOverride: exfat
        )
        #expect(plan.preflightIssue == nil)
        #expect(plan.incompatiblePaths.count == 1)
        #expect(plan.skipped.contains { $0.relativePath == "Output/note?.txt" && $0.reason == .incompatiblePath })
        #expect(Set(plan.copies.map(\.relativePath)) == ["Capture/IMG_0101.CR3", "Output/notes.txt"])

        let res = BackupSyncer.execute(plan: plan, store: nil, audit: nil)
        #expect(res.copiedCount == 2)
        #expect(res.incompatibleSkippedCount == 1)
        #expect(fm.fileExists(atPath: backup.appendingPathComponent("Capture/IMG_0101.CR3").path))
        #expect(fm.fileExists(atPath: backup.appendingPathComponent("Output/notes.txt").path))
        #expect(!fm.fileExists(atPath: backup.appendingPathComponent("Output/note?.txt").path))
    }

    @Test("A held removal or backup-only capture is never archived or deleted without approval while new captures still copy")
    func heldRemovalAndBackupOnlyNeverArchivedWhileNewCaptureCopies() throws {
        let tmp = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fm = FileManager.default
        let old = Date().addingTimeInterval(-600)

        let primary = tmp.appendingPathComponent("Primary/ShootHeld", isDirectory: true)
        let backupA = tmp.appendingPathComponent("BackupA/ShootHeld", isDirectory: true)
        let backupB = tmp.appendingPathComponent("BackupB/ShootHeld", isDirectory: true)
        for d in [primary, backupA, backupB] {
            try fm.createDirectory(at: d.appendingPathComponent("Capture"), withIntermediateDirectories: true)
        }

        // Put a unique backup-only capture on both backup drives (missing from primary).
        let backupOnly = SyntheticCR3.make(.init(dateTimeOriginal: "2026:03:01 09:00:01", fileNumber: 99, payloadSize: 128 << 10, seed: 99))
        for b in [backupA, backupB] {
            let u = b.appendingPathComponent("Capture/BACKUP_ONLY.CR3")
            try backupOnly.write(to: u); try setMtime(u, old)
        }

        // Add a brand-new capture to primary.
        let fresh = SyntheticCR3.make(.init(dateTimeOriginal: "2026:03:01 12:30:01", fileNumber: 200, payloadSize: 128 << 10, seed: 42))
        let freshURL = primary.appendingPathComponent("Capture/IMG_0200.CR3")
        try fresh.write(to: freshURL); try setMtime(freshURL, old)

        let session = SessionRef(url: primary)
        let destA = BackupDestination(primarySessionID: session.id, backupURL: backupA, volumeName: "DriveA", syncMode: .sync)
        let destB = BackupDestination(primarySessionID: session.id, backupURL: backupB, volumeName: "DriveB", syncMode: .sync)
        let policy = BackupSyncPolicy(archiveRemovedFiles: false, settleWindow: 0)

        let planA = BackupPlanner.plan(primarySession: session, destination: destA, store: nil, policy: policy)
        let planB = BackupPlanner.plan(primarySession: session, destination: destB, store: nil, policy: policy)
        #expect(planA.requiresBackupOnlyConfirmation && planB.requiresBackupOnlyConfirmation)

        // Fan-out executes additive copies across both drives while leaving backup-only captures untouched.
        let results = BackupSyncer.executeFanout(plans: [planA, planB], store: nil, audit: nil)
        #expect(results.count == 2)
        for r in results {
            #expect(r.confirmationBlocked && r.backupOnlyBlocked)
            #expect(r.copiedCount == 1)
            #expect(r.archivedCount == 0 && r.deletedCount == 0)
        }
        for b in [backupA, backupB] {
            #expect(try Data(contentsOf: b.appendingPathComponent("Capture/IMG_0200.CR3")) == fresh)
            #expect(try Data(contentsOf: b.appendingPathComponent("Capture/BACKUP_ONLY.CR3")) == backupOnly)
        }
    }

    @Test("Copy ordering puts captures ahead of sidecars and caches, newest first")
    func copyOrderPrioritizesCapturesNewestFirstAheadOfSidecarsAndCaches() {
        func item(_ rel: String, mtime: Double, isCR3: Bool = false, isDB: Bool = false) -> BackupSyncPlan.CopyItem {
            BackupSyncPlan.CopyItem(
                relativePath: rel,
                sourceURL: URL(fileURLWithPath: "/Primary/\(rel)"),
                destinationURL: URL(fileURLWithPath: "/Backup/\(rel)"),
                sourceSize: 1000,
                sourceMtime: mtime,
                sourceInode: nil,
                isOverwrite: false,
                isSQLiteSessionDB: isDB,
                isCR3: isCR3,
                frameKey: nil,
                bytesRemaining: 1000
            )
        }

        let items = [
            item("Capture/CaptureOne/Cache/a.cop", mtime: 500),
            item("Capture/CaptureOne/Settings160/IMG_0002.CR3.cos", mtime: 400),
            item("Shoot.cosessiondb", mtime: 450, isDB: true),
            item("Output/export.jpg", mtime: 350),
            item("Capture/IMG_0001.CR3", mtime: 100, isCR3: true),
            item("Capture/IMG_0002.CR3", mtime: 300, isCR3: true),
            item("Video/A001.MOV", mtime: 200),
        ]
        let sorted = items.sorted(by: BackupSyncPlan.CopyItem.isHigherPriority).map(\.relativePath)
        #expect(sorted == [
            "Capture/IMG_0002.CR3",
            "Video/A001.MOV",
            "Capture/IMG_0001.CR3",
            "Output/export.jpg",
            "Shoot.cosessiondb",
            "Capture/CaptureOne/Settings160/IMG_0002.CR3.cos",
            "Capture/CaptureOne/Cache/a.cop",
        ])
    }
}
