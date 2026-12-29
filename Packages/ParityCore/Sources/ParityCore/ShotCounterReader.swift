import Foundation

/// Reads the camera, capture time and shot counter from camera files other than CR3. Parity uses these
/// frames only to spot dropped ones: card checks, repair and frame counts stay CR3-only.
///
/// JPEGs matter even on a CR3 shoot: an in-camera HDR merge takes the number after its bracket, so without
/// it every bracket would look like it was followed by a dropped frame.
///
/// Each counter was checked against consecutive frames from a real shoot: Nikon Z 9, Sony A7R IVA,
/// Fujifilm X-E5 and Phase One IQ4. Other models of those makes keep it in the same place where they
/// follow the same layout; `GapDetector` ignores a value that doesn't behave like a counter.
enum ShotCounterReader {
    static let extensions: Set<String> = ["nef", "arw", "raf", "iiq", "jpg", "jpeg"]

    static func inspect(url: URL) throws -> Inspection {
        try inspect(HeadPrefetchedSource(FileReader(url: url), count: CR3Inspector.headPrefetch))
    }

    static func inspect(_ src: ByteSource) throws -> Inspection {
        Inspection(header: src.size == 0 ? .empty : .unknown, size: src.size, metadata: try metadata(src),
                   structureOK: false, zeroSamples: 0, samples: 0, revision: Inspection.currentRevision)
    }

    /// Walks JPEG APP segments starting at `start` (SOI `0xFF 0xD8`) to locate the `Exif\0\0` TIFF base,
    /// handling JPEGs that begin with APP0 (JFIF), APP1 (XMP), or APP2 (ICC) before the Exif APP1 segment.
    static func jpegExifBase(_ src: ByteSource, start: UInt64) throws -> UInt64? {
        let soi = try src.read(at: start, count: 2)
        guard soi.count == 2, soi[0] == 0xFF, soi[1] == 0xD8 else { return nil }
        var pos = start + 2
        let exifMagic = Data("Exif\0\0".utf8)
        for _ in 0..<64 {
            let hdr = try src.read(at: pos, count: 4)
            guard hdr.count == 4, hdr[0] == 0xFF else { return nil }
            let marker = hdr[1]
            // SOS (0xDA) or EOI (0xD9): metadata segments have ended.
            if marker == 0xDA || marker == 0xD9 { return nil }
            // Standalone markers with no length field (RST0..RST7, TEM).
            if (0xD0...0xD7).contains(marker) || marker == 0x01 {
                pos += 2
                continue
            }
            let segLen = UInt64(hdr.be16(2))
            if marker == 0xE1, segLen == 0 || segLen >= 8 {
                let magic = try src.read(at: pos + 4, count: 6)
                if magic == exifMagic {
                    return pos + 10
                }
            }
            guard segLen >= 2 else { return nil }
            pos += 2 + segLen
            if pos >= src.size { return nil }
        }
        return nil
    }

    static func metadata(_ src: ByteSource) throws -> CaptureMetadata? {
        let head = try src.read(at: 0, count: 88)
        var base: UInt64 = 0
        if head.count == 88, head.starts(with: Data("FUJIFILM".utf8)) {
            let jpegOffset = UInt64(head.be32(84))
            base = (try jpegExifBase(src, start: jpegOffset)) ?? (jpegOffset + 12)
        } else if head.count >= 2, head[0] == 0xFF, head[1] == 0xD8 {
            guard let exifBase = try jpegExifBase(src, start: 0) else { return nil }
            base = exifBase
        }

        guard let tiff = try Tiff(src, base: base) else { return nil }
        let ifd0 = try tiff.directory(at: tiff.firstIFD)
        guard let exifOffset = ifd0[0x8769].flatMap(tiff.int) else { return nil }
        let exif = try tiff.directory(at: UInt64(exifOffset))

        var m = CaptureMetadata()
        m.make = try ifd0[0x010F].flatMap(tiff.string)
        m.model = try ifd0[0x0110].flatMap(tiff.string)
        m.dateTimeOriginal = try exif[0x9003].flatMap(tiff.string)
        m.subSecTimeOriginal = try exif[0x9291].flatMap(tiff.string)
        m.bodySerial = try exif[0xA431].flatMap(tiff.string)

        let make = (m.make ?? "").uppercased()
        if make.hasPrefix("PHASE ONE") {
            let tags = try phaseOneTags(src)
            if m.bodySerial == nil { m.bodySerial = tags.serial }
            m.shotCounter = tags.imageNumber.map { ShotCounter(encoding: .plain, value: $0) }
        } else if let note = exif[0x927C], let offset = note.offset {
            var count: UInt32?
            if make.hasPrefix("CANON") {
                let tags = try tiff.directory(at: offset)
                if let e = tags[0x0028], let at = e.offset, e.length == 16 {
                    m.shotCounter = .canonImageID(try src.read(at: base + at, count: 16), cameraTime: m.cameraTime)
                } else if let fileNum = tags[0x0008].flatMap(tiff.int) {
                    m.fileNumber = fileNum
                    if ShotCounter.linearFileNumber(fileNum) != nil {
                        m.shotCounter = ShotCounter(encoding: .canonFileNumber, value: fileNum)
                    }
                }
            } else if make.hasPrefix("NIKON") { count = try nikon(src, note: base + offset) }
            else if make.hasPrefix("SONY") { count = try sony(tiff, note: offset) }
            else if make.hasPrefix("FUJIFILM") { count = try fuji(src, note: base + offset) }
            if let count { m.shotCounter = ShotCounter(encoding: .plain, value: count) }
        }
        return m.dateTimeOriginal == nil && m.model == nil ? nil : m
    }

    /// ShutterCount. The maker note carries its own TIFF header after "Nikon\0" and a version.
    private static func nikon(_ src: ByteSource, note: UInt64) throws -> UInt32? {
        guard try src.read(at: note, count: 6) == Data("Nikon\0".utf8), let t = try Tiff(src, base: note + 10) else { return nil }
        return try t.directory(at: t.firstIFD)[0x00A7].flatMap(t.int)
    }

    /// ImageCount. Offsets count from the start of the maker note; the top bit isn't part of the number.
    private static func fuji(_ src: ByteSource, note: UInt64) throws -> UInt32? {
        let head = try src.read(at: note, count: 12)
        guard head.count == 12, head.starts(with: Data("FUJIFILM".utf8)) else { return nil }
        let t = Tiff(src, base: note, little: true, firstIFD: UInt64(head.le32(8)))
        return try t.directory(at: t.firstIFD)[0x1438].flatMap(t.int).map { $0 & 0x7FFF }
    }

    /// ShutterCount, inside a block Sony obscures by replacing each byte b with b³ mod 249.
    private static func sony(_ tiff: Tiff, note: UInt64) throws -> UInt32? {
        let hasHeader = try tiff.src.read(at: tiff.base + note, count: 4) == Data("SONY".utf8)
        guard let e = try tiff.directory(at: note + (hasHeader ? 12 : 0))[0x9050], let offset = e.offset, e.length >= 62 else { return nil }
        let raw = try tiff.src.read(at: tiff.base + offset + 58, count: 4)
        guard raw.count == 4 else { return nil }
        return Data(raw.map { sonyBytes[Int($0)] }).le32(0) & 0x00FF_FFFF
    }

    private static let sonyBytes: [UInt8] = {
        var table = (0...255).map { UInt8($0) }
        for b in 0..<249 { table[b * b * b % 249] = UInt8(b) }
        return table
    }()

    /// Phase One keeps its tags in its own directory of 16-byte entries, located from byte 8 of the file.
    private static func phaseOneTags(_ src: ByteSource) throws -> (serial: String?, imageNumber: UInt32?) {
        let head = try src.read(at: 8, count: 12)
        guard head.count == 12 else { return (nil, nil) }
        let little: Bool
        if head.starts(with: Data("IIII".utf8)) { little = true }
        else if head.starts(with: Data("MMMM".utf8)) { little = false }
        else { return (nil, nil) }
        func u32(_ d: Data, _ o: Int) -> UInt32 { little ? d.le32(o) : d.be32(o) }
        let dir = 8 + UInt64(u32(head, 8))
        let countBytes = try src.read(at: dir, count: 4)
        guard countBytes.count == 4 else { return (nil, nil) }
        let n = Int(u32(countBytes, 0))
        guard (1...1000).contains(n) else { return (nil, nil) }
        let entries = try src.read(at: dir + 8, count: n * 16)
        var serial: String?, number: UInt32?
        for i in 0..<entries.count / 16 {
            let size = u32(entries, i * 16 + 8), value = u32(entries, i * 16 + 12)
            switch u32(entries, i * 16) {
            case 0x0102 where size > 4 && size <= 64: serial = Tiff.text(try src.read(at: 8 + UInt64(value), count: Int(size)))
            case 0x0113 where size == 4: number = value
            default: break
            }
        }
        return (serial, number)
    }

    /// Reads single directories of a TIFF structure in place, so a 200 MB raw costs a few small reads.
    struct Tiff {
        struct Entry {
            var type: UInt16; var count: UInt32
            /// The value itself, when it fits in the entry.
            var inline: Data?
            /// Where the value is, counted from the structure's base, when it doesn't.
            var offset: UInt64?
            var length: Int
        }
        let src: ByteSource, base: UInt64, little: Bool, firstIFD: UInt64
        private static let unit: [UInt16: Int] = [1: 1, 2: 1, 3: 2, 4: 4, 5: 8, 6: 1, 7: 1, 8: 2, 9: 4, 10: 8, 11: 4, 12: 8, 13: 4]

        init(_ src: ByteSource, base: UInt64, little: Bool, firstIFD: UInt64) {
            self.src = src; self.base = base; self.little = little; self.firstIFD = firstIFD
        }

        init?(_ src: ByteSource, base: UInt64) throws {
            let h = try src.read(at: base, count: 8)
            guard h.count == 8, h.fourCC(0).hasPrefix("II") || h.fourCC(0).hasPrefix("MM") else { return nil }
            let little = h.u8(0) == 0x49
            self.init(src, base: base, little: little, firstIFD: UInt64(little ? h.le32(4) : h.be32(4)))
        }

        private func u16(_ d: Data, _ i: Int) -> UInt16 { little ? d.le16(i) : d.be16(i) }
        private func u32(_ d: Data, _ i: Int) -> UInt32 { little ? d.le32(i) : d.be32(i) }

        func directory(at offset: UInt64) throws -> [UInt16: Entry] {
            let c = try src.read(at: base + offset, count: 2)
            guard c.count == 2 else { return [:] }
            let n = Int(u16(c, 0))
            guard (1...1000).contains(n) else { return [:] }
            let d = try src.read(at: base + offset + 2, count: n * 12)
            var out: [UInt16: Entry] = [:]
            for i in 0..<d.count / 12 {
                let p = i * 12, type = u16(d, p + 2), count = u32(d, p + 4)
                guard let unit = Self.unit[type], count > 0 else { continue }
                let length = unit * Int(count)
                out[u16(d, p)] = length <= 4
                    ? Entry(type: type, count: count, inline: d.slice(p + 8, length), offset: nil, length: length)
                    : Entry(type: type, count: count, inline: nil, offset: UInt64(u32(d, p + 8)), length: length)
            }
            return out
        }

        func int(_ e: Entry) -> UInt32? {
            guard let d = e.inline else { return nil }
            switch e.type {
            case 3 where d.count >= 2: return UInt32(u16(d, 0))
            case 4 where d.count == 4, 13 where d.count == 4: return u32(d, 0)
            default: return nil
            }
        }

        func string(_ e: Entry) throws -> String? {
            guard e.type == 2, e.length <= 1024 else { return nil }
            if let d = e.inline { return Self.text(d) }
            return try e.offset.flatMap { Self.text(try src.read(at: base + $0, count: e.length)) }
        }

        static func text(_ d: Data) -> String? {
            let s = String(decoding: d.prefix { $0 != 0 }, as: UTF8.self).trimmingCharacters(in: .whitespaces)
            return s.isEmpty ? nil : s
        }
    }
}
