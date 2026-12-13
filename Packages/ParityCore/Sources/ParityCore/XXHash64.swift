import Foundation

/// Streaming xxHash64 (reference algorithm, seed 0 by default). Used for full-file verification of
/// every byte Parity writes or deletes.
public struct XXHash64: Sendable {
    static let p1: UInt64 = 11_400_714_785_074_694_791
    static let p2: UInt64 = 14_029_467_366_897_019_727
    static let p3: UInt64 = 1_609_587_929_392_839_161
    static let p4: UInt64 = 9_650_029_242_287_828_579
    static let p5: UInt64 = 2_870_177_450_012_600_261

    private var v1: UInt64, v2: UInt64, v3: UInt64, v4: UInt64
    private let seed: UInt64
    private var totalLength: UInt64 = 0
    private var buffer = [UInt8](repeating: 0, count: 32)
    private var buffered = 0

    public init(seed: UInt64 = 0) {
        self.seed = seed
        v1 = seed &+ Self.p1 &+ Self.p2
        v2 = seed &+ Self.p2
        v3 = seed
        v4 = seed &- Self.p1
    }

    @inline(__always) static func rotl(_ x: UInt64, _ r: UInt64) -> UInt64 { (x << r) | (x >> (64 - r)) }
    @inline(__always) static func round(_ acc: UInt64, _ input: UInt64) -> UInt64 {
        rotl(acc &+ input &* p2, 31) &* p1
    }
    @inline(__always) static func merge(_ acc: UInt64, _ val: UInt64) -> UInt64 {
        (acc ^ round(0, val)) &* p1 &+ p4
    }

    @inline(__always) private mutating func stripe(_ p: UnsafeRawPointer) {
        v1 = Self.round(v1, UInt64(littleEndian: p.loadUnaligned(fromByteOffset: 0, as: UInt64.self)))
        v2 = Self.round(v2, UInt64(littleEndian: p.loadUnaligned(fromByteOffset: 8, as: UInt64.self)))
        v3 = Self.round(v3, UInt64(littleEndian: p.loadUnaligned(fromByteOffset: 16, as: UInt64.self)))
        v4 = Self.round(v4, UInt64(littleEndian: p.loadUnaligned(fromByteOffset: 24, as: UInt64.self)))
    }

    public mutating func update(_ input: UnsafeRawBufferPointer) {
        guard let base = input.baseAddress, input.count > 0 else { return }
        let len = input.count
        totalLength &+= UInt64(len)
        var pos = 0

        if buffered + len < 32 {
            buffer.withUnsafeMutableBytes { b in
                (b.baseAddress! + buffered).copyMemory(from: base, byteCount: len)
            }
            buffered += len
            return
        }
        if buffered > 0 {
            let fill = 32 - buffered
            buffer.withUnsafeMutableBytes { b in
                (b.baseAddress! + buffered).copyMemory(from: base, byteCount: fill)
            }
            let copy = buffer
            copy.withUnsafeBytes { stripe($0.baseAddress!) }
            pos = fill
            buffered = 0
        }
        while pos + 32 <= len {
            stripe(base + pos)
            pos += 32
        }
        if pos < len {
            let rest = len - pos
            buffer.withUnsafeMutableBytes { b in
                b.baseAddress!.copyMemory(from: base + pos, byteCount: rest)
            }
            buffered = rest
        }
    }

    public mutating func update(_ data: Data) {
        data.withUnsafeBytes { update($0) }
    }

    public func digest() -> UInt64 {
        var h: UInt64
        if totalLength >= 32 {
            h = Self.rotl(v1, 1) &+ Self.rotl(v2, 7) &+ Self.rotl(v3, 12) &+ Self.rotl(v4, 18)
            h = Self.merge(h, v1)
            h = Self.merge(h, v2)
            h = Self.merge(h, v3)
            h = Self.merge(h, v4)
        } else {
            h = seed &+ Self.p5
        }
        h &+= totalLength

        buffer.withUnsafeBytes { raw in
            let p = raw.baseAddress!
            var i = 0
            while i + 8 <= buffered {
                let k = Self.round(0, UInt64(littleEndian: p.loadUnaligned(fromByteOffset: i, as: UInt64.self)))
                h ^= k
                h = Self.rotl(h, 27) &* Self.p1 &+ Self.p4
                i += 8
            }
            if i + 4 <= buffered {
                h ^= UInt64(UInt32(littleEndian: p.loadUnaligned(fromByteOffset: i, as: UInt32.self))) &* Self.p1
                h = Self.rotl(h, 23) &* Self.p2 &+ Self.p3
                i += 4
            }
            while i < buffered {
                h ^= UInt64(raw[i]) &* Self.p5
                h = Self.rotl(h, 11) &* Self.p1
                i += 1
            }
        }

        h ^= h >> 33
        h &*= Self.p2
        h ^= h >> 29
        h &*= Self.p3
        h ^= h >> 32
        return h
    }

    public static func hash(_ data: Data, seed: UInt64 = 0) -> UInt64 {
        var h = XXHash64(seed: seed)
        h.update(data)
        return h.digest()
    }

    /// Serializes the internal streaming state into a compact 92-byte blob so a cleanly paused transfer
    /// can resume mid-file with zero re-reading of already-copied bytes.
    public func serializeState() -> Data {
        var out = Data()
        out.reserveCapacity(92)
        out.append(contentsOf: [0x58, 0x58, 0x36, 0x34]) // "XX64"
        var version = UInt32(1).littleEndian
        withUnsafeBytes(of: &version) { out.append(contentsOf: $0) }
        for val in [v1, v2, v3, v4, seed, totalLength] {
            var le = val.littleEndian
            withUnsafeBytes(of: &le) { out.append(contentsOf: $0) }
        }
        var bufCount = UInt32(buffered).littleEndian
        withUnsafeBytes(of: &bufCount) { out.append(contentsOf: $0) }
        out.append(contentsOf: buffer)
        return out
    }

    /// Restores a streaming hasher from a blob previously produced by `serializeState()`.
    public init?(serializedState data: Data) {
        guard data.count == 92 else { return nil }
        guard data[data.startIndex] == 0x58,
              data[data.startIndex + 1] == 0x58,
              data[data.startIndex + 2] == 0x36,
              data[data.startIndex + 3] == 0x34 else { return nil }

        func readU32(_ offset: Int) -> UInt32 {
            data.withUnsafeBytes { raw in
                UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
            }
        }
        func readU64(_ offset: Int) -> UInt64 {
            data.withUnsafeBytes { raw in
                UInt64(littleEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt64.self))
            }
        }

        guard readU32(4) == 1 else { return nil }
        let bufCount = Int(readU32(56))
        guard bufCount >= 0 && bufCount < 32 else { return nil }

        self.v1 = readU64(8)
        self.v2 = readU64(16)
        self.v3 = readU64(24)
        self.v4 = readU64(32)
        self.seed = readU64(40)
        self.totalLength = readU64(48)
        self.buffered = bufCount
        self.buffer = Array(data.subdata(in: (data.startIndex + 60)..<(data.startIndex + 92)))
    }

    /// Full-file hash. Uses F_NOCACHE by default so the bytes come from the device.
    public static func hashFile(_ url: URL, noCache: Bool = true) throws -> UInt64 {
        let reader = try FileReader(url: url, noCache: noCache)
        var h = XXHash64()
        try reader.stream { h.update($0) }
        return h.digest()
    }
}

extension UInt64 {
    /// 16-digit hex, as xxhsum prints it.
    public var hex16: String {
        let s = String(self, radix: 16)
        return String(repeating: "0", count: Swift.max(0, 16 - s.count)) + s
    }
}
