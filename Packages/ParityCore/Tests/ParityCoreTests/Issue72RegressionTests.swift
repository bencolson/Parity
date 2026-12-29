import Foundation
import Testing
@testable import ParityCore

@Suite("Burst and missing-SubSecTimeOriginal reconciliation (#72)")
struct Issue72RegressionTests {
    private func makeSessionFile(url: URL, data: Data) throws -> SessionFile {
        try data.write(to: url)
        let ins = try CR3Inspector.inspect(url: url)
        return SessionFile(
            url: url,
            session: SessionRef(url: url.deletingLastPathComponent().deletingLastPathComponent()),
            bucket: .capture,
            relativeFolder: "",
            size: UInt64(data.count),
            modified: Date(),
            inspection: ins
        )
    }

    private func makeCardFile(url: URL, data: Data) throws -> CardFile {
        try data.write(to: url)
        let ins = try CR3Inspector.inspect(url: url)
        return CardFile(url: url, relativePath: url.lastPathComponent, size: UInt64(data.count), inspection: ins)
    }

    @Test func burstWithoutSubSecTimeOriginalAndDifferentFileNumberIsMissingNotAnomaly() throws {
        let dir = try TempDir.make()
        let sessionRoot = dir.appendingPathComponent("Day1")
        let capture = sessionRoot.appendingPathComponent("Capture")
        let cardDir = dir.appendingPathComponent("CARD/DCIM/100EOSR5")
        try FileManager.default.createDirectory(at: capture, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cardDir, withIntermediateDirectories: true)

        let sessionRaw = SyntheticCR3.make(.init(
            dateTimeOriginal: "2026:06:01 12:00:00",
            subSec: "",
            fileNumber: 1000001,
            payloadSize: 1_100_000,
            seed: 1
        ))
        let droppedBurstRaw = SyntheticCR3.make(.init(
            dateTimeOriginal: "2026:06:01 12:00:00",
            subSec: "",
            fileNumber: 1000002,
            payloadSize: 1_150_000,
            seed: 2
        ))

        let sf = try makeSessionFile(url: capture.appendingPathComponent("IMG_0001.CR3"), data: sessionRaw)
        let cf1 = try makeCardFile(url: cardDir.appendingPathComponent("IMG_0001.CR3"), data: sessionRaw)
        let cf2 = try makeCardFile(url: cardDir.appendingPathComponent("IMG_0002.CR3"), data: droppedBurstRaw)

        let snapshot = ProjectSnapshot(sessions: [sf.session], files: [sf])
        let card = CardRef(id: "CARD", volumeURL: dir.appendingPathComponent("CARD"), name: "CARD", isRemovable: true)
        let report = Reconciler.reconcile(card: card, files: [cf1, cf2], project: snapshot)

        let item2 = try #require(report.items.first { $0.file.url == cf2.url })
        #expect(item2.verdict == .missing)
    }

    @Test func burstWithoutSubSecTimeOriginalOrFileNumberIsMissingNotAnomaly() throws {
        let dir = try TempDir.make()
        let sessionRoot = dir.appendingPathComponent("Day1")
        let capture = sessionRoot.appendingPathComponent("Capture")
        let cardDir = dir.appendingPathComponent("CARD/DCIM/100EOSR5")
        try FileManager.default.createDirectory(at: capture, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cardDir, withIntermediateDirectories: true)

        let sessionRaw = SyntheticCR3.make(.init(
            dateTimeOriginal: "2026:06:01 12:00:00",
            subSec: "",
            fileNumber: nil,
            payloadSize: 1_100_000,
            seed: 10
        ))
        let droppedBurstRaw = SyntheticCR3.make(.init(
            dateTimeOriginal: "2026:06:01 12:00:00",
            subSec: "",
            fileNumber: nil,
            payloadSize: 1_160_000,
            seed: 11
        ))

        let sf = try makeSessionFile(url: capture.appendingPathComponent("IMG_0010.CR3"), data: sessionRaw)
        let cf2 = try makeCardFile(url: cardDir.appendingPathComponent("IMG_0011.CR3"), data: droppedBurstRaw)

        let snapshot = ProjectSnapshot(sessions: [sf.session], files: [sf])
        let card = CardRef(id: "CARD", volumeURL: dir.appendingPathComponent("CARD"), name: "CARD", isRemovable: true)
        let report = Reconciler.reconcile(card: card, files: [cf2], project: snapshot)

        let item = try #require(report.items.first)
        #expect(item.verdict == .missing)
    }

    @Test func sameExposureWithoutSubSecButMatchingFileNumberStillFlagsSizeMismatchAnomaly() throws {
        let dir = try TempDir.make()
        let sessionRoot = dir.appendingPathComponent("Day1")
        let capture = sessionRoot.appendingPathComponent("Capture")
        let cardDir = dir.appendingPathComponent("CARD/DCIM/100EOSR5")
        try FileManager.default.createDirectory(at: capture, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cardDir, withIntermediateDirectories: true)

        let sessionRaw = SyntheticCR3.make(.init(
            dateTimeOriginal: "2026:06:01 12:00:00",
            subSec: "",
            fileNumber: 1000042,
            payloadSize: 1_100_000,
            seed: 42
        ))
        let cardRawDifferentSize = SyntheticCR3.make(.init(
            dateTimeOriginal: "2026:06:01 12:00:00",
            subSec: "",
            fileNumber: 1000042,
            payloadSize: 1_140_000,
            seed: 42
        ))

        let sf = try makeSessionFile(url: capture.appendingPathComponent("IMG_0042.CR3"), data: sessionRaw)
        let cf = try makeCardFile(url: cardDir.appendingPathComponent("IMG_0042.CR3"), data: cardRawDifferentSize)

        let snapshot = ProjectSnapshot(sessions: [sf.session], files: [sf])
        let card = CardRef(id: "CARD", volumeURL: dir.appendingPathComponent("CARD"), name: "CARD", isRemovable: true)
        let report = Reconciler.reconcile(card: card, files: [cf], project: snapshot)

        let item = try #require(report.items.first)
        #expect(item.verdict == .anomaly)
        #expect(item.note?.contains("Size mismatch") == true)
    }

    @Test func sameCentisecondWithDifferentFileNumberIsMissingNotAnomaly() throws {
        let dir = try TempDir.make()
        let sessionRoot = dir.appendingPathComponent("Day1")
        let capture = sessionRoot.appendingPathComponent("Capture")
        let cardDir = dir.appendingPathComponent("CARD/DCIM/100EOSR5")
        try FileManager.default.createDirectory(at: capture, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cardDir, withIntermediateDirectories: true)

        let sessionRaw = SyntheticCR3.make(.init(
            dateTimeOriginal: "2026:06:01 12:00:00",
            subSec: "25",
            fileNumber: 1000050,
            payloadSize: 1_100_000,
            seed: 50
        ))
        let droppedBurstRaw = SyntheticCR3.make(.init(
            dateTimeOriginal: "2026:06:01 12:00:00",
            subSec: "25",
            fileNumber: 1000051,
            payloadSize: 1_150_000,
            seed: 51
        ))

        let sf = try makeSessionFile(url: capture.appendingPathComponent("IMG_0050.CR3"), data: sessionRaw)
        let cf = try makeCardFile(url: cardDir.appendingPathComponent("IMG_0051.CR3"), data: droppedBurstRaw)

        let snapshot = ProjectSnapshot(sessions: [sf.session], files: [sf])
        let card = CardRef(id: "CARD", volumeURL: dir.appendingPathComponent("CARD"), name: "CARD", isRemovable: true)
        let report = Reconciler.reconcile(card: card, files: [cf], project: snapshot)

        let item = try #require(report.items.first)
        #expect(item.verdict == .missing)
    }
}
