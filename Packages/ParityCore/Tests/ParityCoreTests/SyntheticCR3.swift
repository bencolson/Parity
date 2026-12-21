import Foundation
@testable import ParityCore

/// Builds minimal but structurally faithful Canon CR3 files for tests:
/// ftyp(crx ) · moov{ uuid(Canon){ CMT1, CMT2, CMT3, THMB } } · uuid(PRVW){ jpeg } · mdat
enum SyntheticCR3 {
    struct Spec {
        var dateTimeOriginal = "2026:01:15 10:00:00"
        var subSec = "20"
        var serial = "000000001234"
        var model = "Canon EOS R5m2"
        /// Written by older Canon bodies; the EOS R5 and later write `imageID` instead.
        var fileNumber: UInt32? = 1000001
        var imageID: Data?
        var payloadSize = 2 << 20
        var seed: UInt64 = 1
    }

    static func be32(_ v: UInt32) -> Data { withUnsafeBytes(of: v.bigEndian) { Data($0) } }
    static func box(_ type: String, _ payload: Data) -> Data {
        be32(UInt32(8 + payload.count)) + Data(type.utf8) + payload
    }

    /// Little-endian TIFF with ASCII/LONG entries in IFD0.
    static func tiff(_ entries: [(UInt16, Any)]) -> Data {
        var head = Data("II".utf8) + le16(42) + le32(8)
        let sorted = entries.sorted { $0.0 < $1.0 }
        let ifdSize = 2 + sorted.count * 12 + 4
        var extra = Data()
        var ifd = le16(UInt16(sorted.count))
        for (tag, value) in sorted {
            ifd += le16(tag)
            if let s = value as? String {
                var bytes = Data(s.utf8); bytes.append(0)
                ifd += le16(2) + le32(UInt32(bytes.count))
                if bytes.count <= 4 {
                    ifd += bytes + Data(count: 4 - bytes.count)
                } else {
                    ifd += le32(UInt32(8 + ifdSize + extra.count))
                    extra += bytes
                    if extra.count % 2 == 1 { extra.append(0) }
                }
            } else if let d = value as? Data {
                ifd += le16(1) + le32(UInt32(d.count)) + le32(UInt32(8 + ifdSize + extra.count))
                extra += d
            } else if let n = value as? UInt32 {
                ifd += le16(4) + le32(1) + le32(n)
            } else if let r = value as? (UInt32, UInt32) {
                ifd += le16(5) + le32(1) + le32(UInt32(8 + ifdSize + extra.count))
                extra += le32(r.0) + le32(r.1)
            }
        }
        ifd += le32(0)
        head += ifd + extra
        return head
    }
    static func le16(_ v: UInt16) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
    static func le32(_ v: UInt32) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }

    static func fakeJPEG(_ n: Int = 4096) -> Data {
        Data([0xFF, 0xD8, 0xFF, 0xE0]) + Data(repeating: 0x42, count: n) + Data([0xFF, 0xD9])
    }

    static func make(_ s: Spec) -> Data {
        let cmt1 = tiff([(0x010F, "Canon"), (0x0110, s.model), (0x0132, s.dateTimeOriginal)])
        let cmt2 = tiff([(0x9003, s.dateTimeOriginal), (0x9291, s.subSec), (0xA431, s.serial),
                         (0x829A, (UInt32(1), UInt32(250))), (0x829D, (UInt32(28), UInt32(10))), (0x8827, UInt32(400))])
        var note: [(UInt16, Any)] = []
        if let n = s.fileNumber { note.append((0x0008, n)) }
        if let id = s.imageID { note.append((0x0028, id)) }
        let cmt3 = tiff(note)
        let canon = CR3Inspector.canonUUID + box("CMT1", cmt1) + box("CMT2", cmt2) + box("CMT3", cmt3) + box("THMB", Data(count: 16) + fakeJPEG(2000))
        let moov = box("moov", box("uuid", canon))
        let ftyp = box("ftyp", Data("crx ".utf8) + be32(1) + Data("crx isom".utf8))
        let prvw = box("uuid", CR3Inspector.previewUUID + Data(count: 8) + box("PRVW", Data(count: 16) + fakeJPEG(30_000)))
        var rng = s.seed
        var payload = Data(count: s.payloadSize)
        payload.withUnsafeMutableBytes { p in
            let words = p.bindMemory(to: UInt64.self)
            for i in 0..<words.count {
                rng = rng &* 6364136223846793005 &+ 1442695040888963407
                words[i] = rng | 1
            }
        }
        return ftyp + moov + prvw + box("mdat", payload)
    }

    /// Capture One's incomplete-transfer stub: same size, `crxpcrxp` header, everything past 128 KB zeroed.
    static func stub(of full: Data) -> Data {
        var d = full
        d.replaceSubrange(4..<12, with: Data("crxpcrxp".utf8))
        if d.count > 131_072 { d.replaceSubrange(131_072..<d.count, with: Data(count: d.count - 131_072)) }
        return d
    }
}

enum TempDir {
    static func make() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("parity-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}
