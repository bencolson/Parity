import Foundation

// MARK: - ISOBMFF

/// One ISO Base Media File Format box: big-endian u32 size + 4CC type; size==1 → u64 extended size,
/// size==0 → extends to end of the enclosing range.
public struct Box: Sendable, Equatable {
    public let type: String
    public let offset: UInt64
    public let headerSize: UInt64
    public let size: UInt64
    public var payloadOffset: UInt64 { offset + headerSize }
    public var end: UInt64 { offset + size }
    public var payloadSize: UInt64 { size - headerSize }
}

public enum ISOBMFF {
    public struct Walk: Sendable {
        public var boxes: [Box]
        /// True when the last box ends exactly at the end of the range (catches truncation).
        public var endsCleanly: Bool
    }

    public static func walk(_ src: ByteSource, from start: UInt64, to end: UInt64, maxBoxes: Int = 4096) throws -> Walk {
        var boxes: [Box] = []
        var pos = start
        while pos + 8 <= end, boxes.count < maxBoxes {
            let h = try src.read(at: pos, count: 16)
            guard h.count >= 8 else { break }
            var size = UInt64(h.be32(0))
            let type = h.fourCC(4)
            var hs: UInt64 = 8
            if size == 1 {
                guard h.count >= 16 else { return Walk(boxes: boxes, endsCleanly: false) }
                size = h.be64(8)
                hs = 16
            } else if size == 0 {
                size = end - pos
            }
            // Compare against the remaining length so a corrupt (huge) size can't overflow.
            guard size >= hs, size <= end - pos else { return Walk(boxes: boxes, endsCleanly: false) }
            boxes.append(Box(type: type, offset: pos, headerSize: hs, size: size))
            pos += size
        }
        return Walk(boxes: boxes, endsCleanly: pos == end)
    }

    /// Walks child boxes inside an in-memory buffer. Offsets are relative to `data`.
    static func children(_ data: Data, from start: Int, to end: Int) -> [Box] {
        var boxes: [Box] = []
        var pos = start
        while pos + 8 <= end, pos + 8 <= data.count {
            var size = Int(data.be32(pos))
            let type = data.fourCC(pos + 4)
            var hs = 8
            if size == 1 {
                guard pos + 16 <= data.count else { break }
                size = Int(clamping: data.be64(pos + 8))
                hs = 16
            } else if size == 0 {
                size = end - pos
            }
            guard size >= hs, size <= end - pos else { break }
            boxes.append(Box(type: type, offset: UInt64(pos), headerSize: UInt64(hs), size: UInt64(size)))
            pos += size
        }
        return boxes
    }
}

// MARK: - TIFF (Canon CMT1/CMT2/CMT3 boxes are self-contained TIFF structures)

enum TIFFValue: Sendable {
    case ascii(String)
    case ints([UInt32])
    case rationals([Double])
    case bytes(Data)

    var string: String? { if case .ascii(let s) = self, !s.isEmpty { return s }; return nil }
    var int: UInt32? { if case .ints(let v) = self { return v.first }; return nil }
    var double: Double? {
        switch self {
        case .rationals(let v): return v.first
        case .ints(let v): return v.first.map(Double.init)
        default: return nil
        }
    }
}

enum TIFF {
    static func parseIFD0(_ d: Data) -> [UInt16: TIFFValue] {
        guard d.count >= 8 else { return [:] }
        let little: Bool
        if d.u8(0) == 0x49, d.u8(1) == 0x49 { little = true }
        else if d.u8(0) == 0x4D, d.u8(1) == 0x4D { little = false }
        else { return [:] }

        func u16(_ i: Int) -> UInt16? { i >= 0 && i + 2 <= d.count ? (little ? d.le16(i) : d.be16(i)) : nil }
        func u32(_ i: Int) -> UInt32? { i >= 0 && i + 4 <= d.count ? (little ? d.le32(i) : d.be32(i)) : nil }

        guard let ifdOff = u32(4).map(Int.init), let n = u16(ifdOff) else { return [:] }
        let unitSizes: [UInt16: Int] = [1: 1, 2: 1, 3: 2, 4: 4, 5: 8, 6: 1, 7: 1, 8: 2, 9: 4, 10: 8, 11: 4, 12: 8]
        var out: [UInt16: TIFFValue] = [:]

        for k in 0..<Int(n) {
            let e = ifdOff + 2 + k * 12
            guard let tag = u16(e), let type = u16(e + 2), let cnt32 = u32(e + 4),
                  let unit = unitSizes[type], cnt32 < 1_000_000 else { continue }
            let cnt = Int(cnt32)
            let total = unit * cnt
            let off: Int
            if total <= 4 { off = e + 8 } else { guard let o = u32(e + 8) else { continue }; off = Int(o) }
            guard off >= 0, off + total <= d.count else { continue }

            switch type {
            case 2:
                let raw = d.slice(off, total)
                let s = String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
                out[tag] = .ascii(s.trimmingCharacters(in: .whitespaces))
            case 3:
                out[tag] = .ints((0..<cnt).compactMap { u16(off + $0 * 2).map(UInt32.init) })
            case 4, 9:
                out[tag] = .ints((0..<cnt).compactMap { u32(off + $0 * 4) })
            case 5, 10:
                out[tag] = .rationals((0..<cnt).compactMap { i -> Double? in
                    guard let num = u32(off + i * 8), let den = u32(off + i * 8 + 4), den != 0 else { return nil }
                    return type == 10 ? Double(Int32(bitPattern: num)) / Double(Int32(bitPattern: den))
                                      : Double(num) / Double(den)
                })
            default:
                out[tag] = .bytes(d.slice(off, total))
            }
        }
        return out
    }
}

// MARK: - CR3 inspection

public enum HeaderKind: String, Codable, Sendable {
    /// `ftyp` + major brand `crx ` — a normal Canon CR3.
    case cr3
    /// `crxp` + `crxp` — Capture One's placeholder for a wireless transfer that never finished.
    case crxpStub
    /// Some other ISOBMFF file.
    case otherISO
    case unknown
    case empty
}

public enum FileHealth: String, Codable, Sendable {
    case intact
    case proxyStub
    case corrupt     // valid header but zero-filled payload
    case truncated   // box structure doesn't reach end of file
    case notCR3
}

public struct CaptureMetadata: Codable, Sendable, Hashable {
    public var make: String?
    public var model: String? { didSet { deriveBodyID() } }
    public var dateTimeOriginal: String? { didSet { deriveCameraTime() } }
    public var subSecTimeOriginal: String? { didSet { deriveCameraTime() } }
    public var offsetTimeOriginal: String?
    public var bodySerial: String? { didSet { deriveBodyID() } }
    public var internalSerial: String? { didSet { deriveBodyID() } }
    public var lensModel: String?
    public var exposureTime: Double?
    public var fNumber: Double?
    public var iso: Int?
    /// Canon MakerNote FileNumber (folder and frame number), when present. The EOS R5 and later don't write it.
    public var fileNumber: UInt32?
    /// The camera's own count of exposures, whatever the make.
    public var shotCounter: ShotCounter?

    /// Camera wall-clock time as naive seconds since 1970 (no timezone applied), with sub-seconds.
    /// Derived from the date fields when they're set: it's read in sorts and per-frame loops, where
    /// parsing the date string on every read dominated snapshot building.
    public private(set) var cameraTime: Double?
    /// Stable identity of the camera body, derived when the serial or model fields are set.
    public private(set) var bodyID = "Unknown camera"

    public init() {}

    private mutating func deriveCameraTime() {
        cameraTime = dateTimeOriginal.flatMap { Self.naiveSeconds($0, subSec: subSecTimeOriginal) }
    }

    private mutating func deriveBodyID() {
        if let s = bodySerial, !s.isEmpty, s.trimmingCharacters(in: CharacterSet(charactersIn: "0")) != "" {
            bodyID = s
        } else if let s = internalSerial, !s.isEmpty {
            bodyID = "\(model ?? "Camera")#\(s)"
        } else {
            bodyID = model ?? "Unknown camera"
        }
    }

    // The derived values aren't stored: older caches don't have them, and they're recomputed on decode.
    private enum CodingKeys: String, CodingKey {
        case make, model, dateTimeOriginal, subSecTimeOriginal, offsetTimeOriginal, bodySerial, internalSerial
        case lensModel, exposureTime, fNumber, iso, fileNumber, shotCounter
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        make = try c.decodeIfPresent(String.self, forKey: .make)
        model = try c.decodeIfPresent(String.self, forKey: .model)
        dateTimeOriginal = try c.decodeIfPresent(String.self, forKey: .dateTimeOriginal)
        subSecTimeOriginal = try c.decodeIfPresent(String.self, forKey: .subSecTimeOriginal)
        offsetTimeOriginal = try c.decodeIfPresent(String.self, forKey: .offsetTimeOriginal)
        bodySerial = try c.decodeIfPresent(String.self, forKey: .bodySerial)
        internalSerial = try c.decodeIfPresent(String.self, forKey: .internalSerial)
        lensModel = try c.decodeIfPresent(String.self, forKey: .lensModel)
        exposureTime = try c.decodeIfPresent(Double.self, forKey: .exposureTime)
        fNumber = try c.decodeIfPresent(Double.self, forKey: .fNumber)
        iso = try c.decodeIfPresent(Int.self, forKey: .iso)
        fileNumber = try c.decodeIfPresent(UInt32.self, forKey: .fileNumber)
        shotCounter = try c.decodeIfPresent(ShotCounter.self, forKey: .shotCounter)
        deriveCameraTime()
        deriveBodyID()
    }

    public var bodyLabel: String {
        let m = (model ?? "Camera").replacingOccurrences(of: "Canon ", with: "")
        if let s = bodySerial, s.count >= 4 { return "\(m) #\(s.suffix(4))" }
        return m
    }

    static func naiveSeconds(_ dto: String, subSec: String?) -> Double? {
        // "YYYY:MM:DD HH:MM:SS"
        let parts = dto.split(whereSeparator: { $0 == ":" || $0 == " " || $0 == "-" || $0 == "T" }).compactMap { Int($0) }
        guard parts.count >= 6, parts[0] > 1900 else { return nil }
        let days = daysFromCivil(parts[0], parts[1], parts[2])
        var t = Double(days * 86_400 + parts[3] * 3_600 + parts[4] * 60 + parts[5])
        if let ss = subSec?.trimmingCharacters(in: .whitespaces), !ss.isEmpty, let v = Double("0." + ss) { t += v }
        return t
    }

    /// Howard Hinnant's days_from_civil.
    static func daysFromCivil(_ y0: Int, _ m: Int, _ d: Int) -> Int {
        let y = m <= 2 ? y0 - 1 : y0
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let doy = (153 * (m > 2 ? m - 3 : m + 9) + 2) / 5 + d - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146_097 + doe - 719_468
    }
}

/// Identity of an exposure that survives Capture One renaming and is shared by the card file and
/// the crxp stub: (DateTimeOriginal+SubSec, body, exact byte size).
public struct FrameKey: Hashable, Codable, Sendable, CustomStringConvertible {
    public let time: String
    public let body: String
    public let size: UInt64

    public init(time: String, body: String, size: UInt64) {
        self.time = time; self.body = body; self.size = size
    }

    public init?(metadata: CaptureMetadata?, size: UInt64) {
        guard let m = metadata, let dto = m.dateTimeOriginal, !dto.isEmpty else { return nil }
        time = dto + "." + (m.subSecTimeOriginal ?? "")
        // Fallback when a body writes no serial: include exposure settings to reduce collisions.
        if m.bodySerial?.isEmpty == false {
            body = m.bodyID
        } else {
            body = [m.bodyID, m.exposureTime.map { String($0) }, m.fNumber.map { String($0) }, m.iso.map { String($0) }]
                .compactMap { $0 }.joined(separator: "~")
        }
        self.size = size
    }

    /// Same moment from the same body, ignoring size.
    public var moment: String { "\(time)|\(body)" }
    public var description: String { "\(time)|\(body)|\(size)" }
}

public struct Inspection: Codable, Sendable, Hashable {
    public var header: HeaderKind
    public var size: UInt64
    public var metadata: CaptureMetadata?
    public var structureOK: Bool
    public var zeroSamples: Int
    public var samples: Int
    /// Which version of Parity's reader produced this. A cached inspection from an older one lacks values
    /// added since, so the session scan reads that file again once.
    public var revision: Int?

    /// 1: shot counters.
    static let currentRevision = 1

    public var health: FileHealth {
        switch header {
        case .crxpStub: return .proxyStub
        case .cr3:
            if !structureOK { return .truncated }
            if zeroSamples >= 2 { return .corrupt }
            return .intact
        case .empty: return .corrupt
        default: return .notCR3
        }
    }

    public var key: FrameKey? { FrameKey(metadata: metadata, size: size) }
}

public enum CR3Inspector {
    static let canonUUID = Data(hex: "85c0b687820f11e08111f4ce462b6a48")!
    static let previewUUID = Data(hex: "eaf42b5e1c984b88b9fbb7dc406e4d16")!

    public static func headerKind(_ head: Data) -> HeaderKind {
        guard head.count >= 12 else { return head.isEmpty ? .empty : .unknown }
        let t = head.fourCC(4), brand = head.fourCC(8)
        if t == "ftyp" && brand == "crx " { return .cr3 }
        if t == "crxp" && brand == "crxp" { return .crxpStub }
        if t == "ftyp" { return .otherISO }
        if head.isAllZero { return .empty }
        return .unknown
    }

    /// How much of a file to read up front. A CR3's `ftyp`, `moov` and box headers up to `mdat` sit in
    /// roughly its first 220 KB: one read instead of eight separate small ones, each of which costs a
    /// full command on a card reader.
    static let headPrefetch = 256 << 10

    public static func inspect(url: URL, noCache: Bool = false) throws -> Inspection {
        try inspect(HeadPrefetchedSource(FileReader(url: url, noCache: noCache), count: headPrefetch))
    }

    public static func inspect(_ src: ByteSource) throws -> Inspection {
        let size = src.size
        let head = try src.read(at: 0, count: 12)
        let kind = size == 0 ? .empty : headerKind(head)
        var result = Inspection(header: kind, size: size, metadata: nil, structureOK: false, zeroSamples: 0, samples: 0,
                                revision: Inspection.currentRevision)
        guard kind == .cr3 || kind == .crxpStub else { return result }

        let walk = try ISOBMFF.walk(src, from: 0, to: size)
        result.structureOK = walk.endsCleanly && walk.boxes.contains { $0.type == "mdat" }

        if let moov = walk.boxes.first(where: { $0.type == "moov" }), moov.payloadSize < 16 << 20 {
            let payload = try src.read(at: moov.payloadOffset, count: Int(moov.payloadSize))
            result.metadata = parseCanonMetadata(moovPayload: payload)
        }

        // Payload sampling: catches zero-filled files that still carry an `ftyp` header.
        if kind == .cr3, size > 1 << 20 {
            let fractions: [Double] = [0.1, 0.2, 0.3, 0.4, 0.5, 0.6, 0.7, 0.8, 0.9, 0.98]
            var singleZeroOffset: UInt64?
            for f in fractions {
                let off = UInt64(Double(size) * f) & ~4095
                let block = try src.read(at: off, count: 4096)
                result.samples += 1
                if block.isAllZero {
                    result.zeroSamples += 1
                    singleZeroOffset = off
                }
            }
            // If exactly one sample was all zeros (e.g. a zero-filled tail smaller than 10% of the file),
            // probe neighboring 4 KB blocks around it and only confirm corruption if the zero run continues.
            if result.zeroSamples == 1, let off = singleZeroOffset {
                var probes: [UInt64] = []
                if off >= (16 << 10) { probes.append(off - (16 << 10)) }
                if off + (8 << 10) + 4096 <= size { probes.append(off + (8 << 10)) }
                if off + (16 << 10) + 4096 <= size { probes.append(off + (16 << 10)) }
                for probeOff in probes {
                    let block = try src.read(at: probeOff, count: 4096)
                    result.samples += 1
                    if block.isAllZero {
                        result.zeroSamples += 1
                        break
                    }
                }
            }
        }
        return result
    }

    static func parseCanonMetadata(moovPayload d: Data) -> CaptureMetadata? {
        for box in ISOBMFF.children(d, from: 0, to: d.count) where box.type == "uuid" {
            let p = Int(box.payloadOffset)
            guard d.slice(p, 16) == canonUUID else { continue }
            var m = CaptureMetadata()
            var imageID: Data?
            for child in ISOBMFF.children(d, from: p + 16, to: Int(box.end)) {
                let tiff = d.slice(Int(child.payloadOffset), Int(child.payloadSize))
                switch child.type {
                case "CMT1":
                    let t = TIFF.parseIFD0(tiff)
                    m.make = t[0x010F]?.string
                    m.model = t[0x0110]?.string
                case "CMT2":
                    let t = TIFF.parseIFD0(tiff)
                    m.dateTimeOriginal = t[0x9003]?.string
                    m.subSecTimeOriginal = t[0x9291]?.string
                    m.offsetTimeOriginal = t[0x9011]?.string
                    m.bodySerial = t[0xA431]?.string
                    m.lensModel = t[0xA434]?.string
                    m.exposureTime = t[0x829A]?.double
                    m.fNumber = t[0x829D]?.double
                    m.iso = t[0x8827]?.int.map(Int.init)
                case "CMT3":
                    let t = TIFF.parseIFD0(tiff)
                    m.fileNumber = t[0x0008]?.int
                    m.internalSerial = t[0x0096]?.string
                    if case .bytes(let id) = t[0x0028] { imageID = id }
                default: break
                }
            }
            if let n = m.fileNumber, ShotCounter.linearFileNumber(n) != nil {
                m.shotCounter = ShotCounter(encoding: .canonFileNumber, value: n)
            } else if let imageID {
                m.shotCounter = .canonImageID(imageID, cameraTime: m.cameraTime)
            }
            return m.dateTimeOriginal == nil && m.model == nil ? nil : m
        }
        return nil
    }

    /// Embedded JPEG preview: the PRVW uuid box (~1620px), falling back to THMB (160px).
    public static func previewJPEG(url: URL) throws -> Data? {
        let src = try FileReader(url: url)
        let walk = try ISOBMFF.walk(src, from: 0, to: src.size)
        for box in walk.boxes where box.type == "uuid" && box.payloadSize < 8 << 20 {
            let data = try src.read(at: box.payloadOffset, count: Int(box.payloadSize))
            if data.slice(0, 16) == previewUUID, let jpeg = data.extractJPEG() { return jpeg }
        }
        if let moov = walk.boxes.first(where: { $0.type == "moov" }), moov.payloadSize < 16 << 20 {
            let d = try src.read(at: moov.payloadOffset, count: Int(moov.payloadSize))
            for box in ISOBMFF.children(d, from: 0, to: d.count) where box.type == "uuid" {
                for child in ISOBMFF.children(d, from: Int(box.payloadOffset) + 16, to: Int(box.end)) where child.type == "THMB" {
                    return d.slice(Int(child.payloadOffset), Int(child.payloadSize)).extractJPEG()
                }
            }
        }
        return nil
    }
}
