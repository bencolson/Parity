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

    @Test func canonJPEGWithAPP0ReadsFileNumberAsCanonFileNumber() throws {
        // Minimal little-endian TIFF with Make="Canon", Model="EOS R5", DateTimeOriginal, and MakerNote tag 0x0008.
        func le16(_ v: UInt16) -> Data { var x = v.littleEndian; return Data(bytes: &x, count: 2) }
        func le32(_ v: UInt32) -> Data { var x = v.littleEndian; return Data(bytes: &x, count: 4) }
        func ifd(_ entries: [(tag: UInt16, type: UInt16, count: UInt32, value: UInt32)]) -> Data {
            var d = le16(UInt16(entries.count))
            for e in entries { d += le16(e.tag) + le16(e.type) + le32(e.count) + le32(e.value) }
            return d + le32(0)
        }
        func str(_ s: String) -> Data { Data(s.utf8) + Data([0]) }

        let makeData = str("Canon")
        let modelData = str("Canon EOS R5")
        let dtoData = str("2026:05:20 12:00:00")

        // Layout: [0..8) TIFF hdr | [8..50) IFD0 (3 entries = 42B) | [50..80) strings | [80..110) ExifIFD (2 entries = 30B) | [110..128) MakerNote (1 entry = 18B)
        let makeOff: UInt32 = 50
        let modelOff: UInt32 = makeOff + UInt32(makeData.count)
        let dtoOff: UInt32 = modelOff + UInt32(modelData.count)
        let exifOff: UInt32 = 100
        let makerOff: UInt32 = 140

        var tiff = Data("II".utf8) + le16(42) + le32(8)
        tiff += ifd([
            (0x010F, 2, UInt32(makeData.count), makeOff),
            (0x0110, 2, UInt32(modelData.count), modelOff),
            (0x8769, 4, 1, exifOff),
        ])
        tiff += Data(count: Int(makeOff) - tiff.count)
        tiff += makeData + modelData + dtoData
        tiff += Data(count: Int(exifOff) - tiff.count)
        tiff += ifd([
            (0x9003, 2, UInt32(dtoData.count), dtoOff),
            (0x927C, 7, 18, makerOff),
        ])
        tiff += Data(count: Int(makerOff) - tiff.count)
        // Canon MakerNote tag 0x0008 (FileNumber) = 1000042 (folder 100, frame 42)
        tiff += ifd([
            (0x0008, 4, 1, 1_000_042),
        ])

        var jpeg = Data([0xFF, 0xD8])
        // APP0 JFIF precedes Exif APP1
        jpeg.append(contentsOf: [0xFF, 0xE0, 0x00, 0x10])
        jpeg.append(Data(repeating: 0x00, count: 14))
        let app1Len = UInt16(2 + 6 + tiff.count)
        jpeg.append(contentsOf: [0xFF, 0xE1, UInt8(app1Len >> 8), UInt8(app1Len & 0xFF)])
        jpeg.append(Data("Exif\0\0".utf8))
        jpeg.append(tiff)
        jpeg.append(contentsOf: [0xFF, 0xD9])

        let meta = try ShotCounterReader.metadata(DataSource(data: jpeg))
        #expect(meta?.fileNumber == 1_000_042)
        #expect(meta?.shotCounter == ShotCounter(encoding: .canonFileNumber, value: 1_000_042))
    }

    @Test func phaseOneBigEndianTagsAreParsed() throws {
        func be16(_ v: UInt16) -> Data { var x = v.bigEndian; return Data(bytes: &x, count: 2) }
        func be32(_ v: UInt32) -> Data { var x = v.bigEndian; return Data(bytes: &x, count: 4) }
        func ifd(_ entries: [(tag: UInt16, type: UInt16, count: UInt32, value: UInt32)]) -> Data {
            var d = be16(UInt16(entries.count))
            for e in entries { d += be16(e.tag) + be16(e.type) + be32(e.count) + be32(e.value) }
            return d + be32(0)
        }
        func str(_ s: String) -> Data { Data(s.utf8) + Data([0]) }

        let makeData = str("Phase One")
        let dtoData = str("2026:05:20 12:00:00")
        let serialData = str("IQ4-BE99")

        // Phase One directory starts at byte 8 with "MMMM", magic 4B, offset-from-8 = 192 (file offset 200).
        var file = Data("MM".utf8) + be16(42) + be32(32)
        file += Data("MMMM".utf8) + be32(0) + be32(192)
        file += Data(count: 32 - file.count)
        let makeOff: UInt32 = 100
        let dtoOff: UInt32 = 120
        let exifOff: UInt32 = 150
        file += ifd([
            (0x010F, 2, UInt32(makeData.count), makeOff),
            (0x8769, 4, 1, exifOff),
        ])
        file += Data(count: Int(makeOff) - file.count) + makeData
        file += Data(count: Int(dtoOff) - file.count) + dtoData
        file += Data(count: Int(exifOff) - file.count) + ifd([(0x9003, 2, UInt32(dtoData.count), dtoOff)])

        // Phase One directory at file offset 200 (8 + 192): count=2, pad=0, 2x 16-byte entries, then serial string
        file += Data(count: 200 - file.count)
        let serialOffFrom8: UInt32 = 240 - 8
        file += be32(2) + be32(0)
        // Entry 1: tag 0x0102 (serial), type 0, size, offset from 8
        file += be32(0x0102) + be32(0) + be32(UInt32(serialData.count)) + be32(serialOffFrom8)
        // Entry 2: tag 0x0113 (imageNumber), type 0, size 4, inline value 777
        file += be32(0x0113) + be32(0) + be32(4) + be32(777)
        file += serialData

        let meta = try ShotCounterReader.metadata(DataSource(data: file))
        #expect(meta?.bodySerial == "IQ4-BE99")
        #expect(meta?.shotCounter == ShotCounter(encoding: .plain, value: 777))
    }
}
