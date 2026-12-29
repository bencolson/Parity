import Foundation
import Testing
@testable import ParityCore

@Suite("ShotCounter, Timeline, and ShotCounterReader fixes (#75)")
struct Issue75RegressionTests {
    private struct DataSource: ByteSource {
        let data: Data
        var size: UInt64 { UInt64(data.count) }
        func read(at offset: UInt64, count: Int) throws -> Data {
            guard offset < size else { return Data() }
            let start = Int(offset)
            let end = min(data.count, start + count)
            return Data(data[start..<end])
        }
    }

    @Test func futureMtimeProxyIsNotSuppressedIndefinitely() {
        let session = SessionRef(url: URL(fileURLWithPath: "/Sessions/NAS"))
        let now = Date(timeIntervalSince1970: 1_780_000_000)
        var meta = CaptureMetadata()
        meta.make = "Canon"
        meta.model = "Canon EOS R5"
        meta.bodySerial = "R5-999"
        meta.dateTimeOriginal = "2026:05:20 12:00:00"
        let stub = SessionFile(
            url: session.url.appendingPathComponent("Capture/IMG_0001.CR3"),
            session: session,
            bucket: .capture,
            relativeFolder: "Capture",
            size: 20_000_000,
            created: now,
            // NAS clock 10 minutes ahead of Mac.
            modified: now.addingTimeInterval(600),
            inspection: Inspection(header: .crxpStub, size: 20_000_000, metadata: meta, structureOK: true, zeroSamples: 4, samples: 4)
        )
        let snapshot = ProjectSnapshot(sessions: [session], files: [stub], scannedAt: now)
        let (days, _) = TimelineBuilder.build(snapshot, seen: [], proxyGracePeriod: 90)
        #expect(days.first?.proxies == 1)
    }

    @Test func jpegExifBaseSkipsAPP0AndXMPBeforeExif() throws {
        var bytes = Data([0xFF, 0xD8])
        // APP0 JFIF segment (length = 16)
        bytes.append(contentsOf: [0xFF, 0xE0, 0x00, 0x10])
        bytes.append(Data(repeating: 0x00, count: 14))
        // APP1 XMP segment (length = 12, does NOT start with "Exif\0\0")
        bytes.append(contentsOf: [0xFF, 0xE1, 0x00, 0x0C])
        bytes.append(Data("http://ns.".utf8))
        // APP1 Exif segment
        let expectedExifStart = UInt64(bytes.count + 4 + 6)
        bytes.append(contentsOf: [0xFF, 0xE1, 0x00, 0x10])
        bytes.append(Data("Exif\0\0".utf8))
        bytes.append(Data("II*\0\u{08}\0\0\0".utf8))
        bytes.append(contentsOf: [0xFF, 0xD9])

        let base = try ShotCounterReader.jpegExifBase(DataSource(data: bytes), start: 0)
        #expect(base == expectedExifStart)
    }
}
