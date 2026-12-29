import Foundation
import Testing
@testable import ParityCore

@Suite("FormatGate safety (#56)")
struct FormatGateSafetyTests {
    private static let exifFormatter: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy:MM:dd HH:mm:ss"
        return df
    }()

    private func makeSessionFile(
        session: SessionRef,
        name: String,
        cameraTime: Date,
        body: String = "EOSR5-12345",
        bucket: Bucket = .capture,
        header: HeaderKind = .cr3,
        size: UInt64 = 30_000_000
    ) -> SessionFile {
        var meta = CaptureMetadata()
        meta.make = "Canon"
        meta.model = "Canon EOS R5"
        meta.bodySerial = body
        meta.dateTimeOriginal = Self.exifFormatter.string(from: cameraTime)
        let inspection = Inspection(
            header: header,
            size: size,
            metadata: meta,
            structureOK: true,
            zeroSamples: header == .crxpStub ? 4 : 0,
            samples: 4
        )
        return SessionFile(
            url: session.url.appendingPathComponent("\(bucket == .trash ? "Trash" : "Capture")/\(name)"),
            session: session,
            bucket: bucket,
            relativeFolder: bucket == .trash ? "Trash" : "Capture",
            size: size,
            created: cameraTime,
            modified: cameraTime,
            inspection: inspection
        )
    }

    @Test func shootWindowCoversMidnightCrossoverAndBridgesUntetheredGapDays() {
        let cal = Calendar.current
        let day1 = cal.date(from: DateComponents(year: 2026, month: 6, day: 10, hour: 19, minute: 0))!
        let day3 = cal.date(from: DateComponents(year: 2026, month: 6, day: 12, hour: 10, minute: 0))!
        let session = SessionRef(url: URL(fileURLWithPath: "/Sessions/MultiDay"))

        let f1 = makeSessionFile(session: session, name: "IMG_0001.CR3", cameraTime: day1)
        let f3 = makeSessionFile(session: session, name: "IMG_0002.CR3", cameraTime: day3)
        let clock = ClockModel(bodies: [:])
        let window = ShootWindow.build(files: [f1, f3], clock: clock)

        // Post-midnight wrap on Day 1 -> Day 2 (01:30 AM) is inside the window.
        let postMidnight = cal.date(from: DateComponents(year: 2026, month: 6, day: 11, hour: 1, minute: 30))!
        #expect(window.contains(postMidnight))

        // Untethered Day 2 (mid-afternoon between tethered Day 1 and Day 3) is bridged inside the window.
        let untetheredDay2 = cal.date(from: DateComponents(year: 2026, month: 6, day: 11, hour: 15, minute: 0))!
        #expect(window.contains(untetheredDay2))

        // Post-midnight after Day 3 (01:30 AM Day 4) is covered by the day-end buffer.
        let afterDay3Midnight = cal.date(from: DateComponents(year: 2026, month: 6, day: 13, hour: 1, minute: 30))!
        #expect(window.contains(afterDay3Midnight))

        // Old shoot 60 days earlier on a reused card is NOT inside the window.
        let oldShoot = cal.date(from: DateComponents(year: 2026, month: 4, day: 1, hour: 12, minute: 0))!
        #expect(!window.contains(oldShoot))
    }

    @Test func shootWindowDoesNotBridgeMonthsApartSessions() {
        let cal = Calendar.current
        let spring = cal.date(from: DateComponents(year: 2026, month: 3, day: 1, hour: 12, minute: 0))!
        let summer = cal.date(from: DateComponents(year: 2026, month: 6, day: 1, hour: 12, minute: 0))!
        let session = SessionRef(url: URL(fileURLWithPath: "/Sessions/LongProject"))

        let f1 = makeSessionFile(session: session, name: "IMG_0001.CR3", cameraTime: spring)
        let f2 = makeSessionFile(session: session, name: "IMG_0002.CR3", cameraTime: summer)
        let window = ShootWindow.build(files: [f1, f2], clock: ClockModel(bodies: [:]))

        let between = cal.date(from: DateComponents(year: 2026, month: 4, day: 15, hour: 12, minute: 0))!
        #expect(!window.contains(between))
    }

    @Test func activeProxyStubTakesPriorityOverTrashedIntactCopy() {
        let session = SessionRef(url: URL(fileURLWithPath: "/Sessions/ShootA"))
        let shotTime = Date(timeIntervalSince1970: 1_780_000_000)
        let trashedIntact = makeSessionFile(
            session: session, name: "IMG_0001.CR3", cameraTime: shotTime, bucket: .trash, header: .cr3
        )
        let activeStub = makeSessionFile(
            session: session, name: "IMG_0001_active.CR3", cameraTime: shotTime, bucket: .capture, header: .crxpStub
        )
        let snapshot = ProjectSnapshot(
            sessions: [session],
            files: [trashedIntact, activeStub],
            scannedAt: shotTime.addingTimeInterval(300)
        )
        let card = CardRef(id: "CARD-1", volumeURL: URL(fileURLWithPath: "/Volumes/CARD"), name: "CARD", capacity: nil, isRemovable: true)
        let cardFile = CardFile(
            url: card.dcim.appendingPathComponent("100CANON/IMG_0001.CR3"),
            relativePath: "DCIM/100CANON/IMG_0001.CR3",
            size: trashedIntact.size,
            created: shotTime,
            inspection: trashedIntact.inspection
        )

        let report = Reconciler.reconcile(card: card, files: [cardFile], project: snapshot)
        #expect(report.items.count == 1)
        #expect(report.items[0].verdict == .repair)
        #expect(report.items[0].match?.id == activeStub.id)

        let gate = Reconciler.gate(report, resolutions: [:], requireHashVerification: false)
        #expect(!gate.isSafe)
    }

    @Test func scanMediaFlagsNonCR3RawsAndCR3OutsideDCIM() throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("parity-card-media-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tmp) }
        try fm.createDirectory(at: tmp.appendingPathComponent("DCIM/100NIKON"), withIntermediateDirectories: true)
        try fm.createDirectory(at: tmp.appendingPathComponent("MISC_RAW"), withIntermediateDirectories: true)

        try Data("nef".utf8).write(to: tmp.appendingPathComponent("DCIM/100NIKON/DSC_0001.NEF"))
        try Data("braw".utf8).write(to: tmp.appendingPathComponent("DCIM/100NIKON/CLIP_0001.BRAW"))
        try Data("cr3".utf8).write(to: tmp.appendingPathComponent("MISC_RAW/STRAY.CR3"))

        let card = CardRef(id: "CARD-2", volumeURL: tmp, name: "CARD", capacity: nil, isRemovable: true)
        let (media, hadErrors) = CardScanner.scanMediaWithErrors(card)
        #expect(!hadErrors)
        let exts = Set(media.map(\.ext))
        #expect(exts.contains("NEF"))
        #expect(exts.contains("BRAW"))
        #expect(exts.contains("CR3"))
    }
}
