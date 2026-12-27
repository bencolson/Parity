import Foundation

/// The number a camera gives each exposure, as read from one file. Consecutive exposures step by one, so
/// a jump means the camera counted a shot that isn't in the session. File names can't show that: Capture
/// One renames frames and numbers only the ones it received.
public struct ShotCounter: Codable, Sendable, Hashable {
    public enum Encoding: String, Codable, Sendable {
        /// Counts up by one.
        case plain
        /// Canon FileNumber: folder × 10,000 + frame (1…9999).
        case canonFileNumber
        /// Canon ImageUniqueID (EOS R5 and later): a counter XORed with a key that differs per body.
        case canonImageID
    }

    public var encoding: Encoding
    /// The value as stored in the file. For `.canonImageID` it only means something once `ShotSequence`
    /// has worked out the body's key.
    public var value: UInt32
    /// Counters are only comparable within a series (one body can't change its own).
    public var series: String
    /// `.canonImageID` only: identical for every frame of a body when the layout is what we think it is.
    public var check: UInt32

    public init(encoding: Encoding, value: UInt32, series: String = "", check: UInt32 = 0) {
        self.encoding = encoding; self.value = value; self.series = series; self.check = check
    }

    static let imageIDBits = 17

    /// Reads Canon's 16-byte ImageUniqueID (MakerNote 0x0028). Little-endian, from the low bits up: a
    /// 17-bit shot counter, the capture time in whole seconds (31 bits), then 10 bytes fixed per body,
    /// all XORed with a per-body key. XORing the known capture time back out gives the key's clock bits,
    /// which `ShotSequence` uses to confirm the layout before trusting the counter.
    static func canonImageID(_ id: Data, cameraTime: Double?) -> ShotCounter? {
        guard id.count == 16, !id.isAllZero, let cameraTime, cameraTime > 0 else { return nil }
        let low = UInt64(id.le32(0)) | UInt64(id.le16(4)) << 32
        let clock = UInt32(truncatingIfNeeded: low >> UInt64(imageIDBits)) & 0x7FFF_FFFF
        let seconds = UInt32(truncatingIfNeeded: Int64(cameraTime)) & 0x7FFF_FFFF
        return ShotCounter(encoding: .canonImageID, value: UInt32(low & (1 << UInt64(imageIDBits) - 1)),
                           series: id.slice(6, 10).map { String(format: "%02x", $0) }.joined(), check: clock ^ seconds)
    }

    /// Canon folder × 10,000 + frame as a continuous count, so 1009999 → 1010001 is one step.
    static func linearFileNumber(_ n: UInt32) -> Int64? {
        let folder = Int64(n / 10_000), frame = Int64(n % 10_000)
        guard folder > 0, frame >= 1 else { return nil }
        return folder * 9_999 + (frame - 1)
    }
}

/// Counts the shots between frames, per camera body.
///
/// Canon's per-body key isn't documented, but the frames give it away. A body's counter only goes up, so
/// between two frames in capture order the highest bit that differs must have gone from 0 to 1; what the
/// earlier file stores there is that bit of the key. A few dozen frames settle every bit that matters.
/// Bits the frames don't settle, or disagree on, make a distance unknown rather than a guess.
struct ShotSequence {
    struct Line: Hashable { var body: String; var encoding: ShotCounter.Encoding; var series: String }
    private struct Key {
        var bits: UInt32 = 0
        var known: UInt32 = 0
        /// Counter bits that held the same value on every frame in the line.
        var constantMask: UInt32 = 0
        var constantValue: UInt32 = 0
    }
    private var keys: [Line: Key] = [:]

    static func line(_ m: CaptureMetadata) -> Line? {
        m.shotCounter.map { Line(body: m.bodyID, encoding: $0.encoding, series: $0.series) }
    }

    init(_ frames: some Sequence<CaptureMetadata>) {
        var masked: [Line: [(time: Double, value: UInt32, check: UInt32)]] = [:]
        for m in frames {
            guard let c = m.shotCounter, c.encoding == .canonImageID, let t = m.cameraTime, let line = Self.line(m) else { continue }
            masked[line, default: []].append((t, c.value, c.check))
        }
        for (line, list) in masked {
            // Not the layout we know unless the clock decodes to the same key bits on (nearly) every frame.
            var checks: [UInt32: Int] = [:]
            for f in list { checks[f.check, default: 0] += 1 }
            guard let agreeing = checks.values.max(), agreeing * 10 >= list.count * 9 else { continue }
            keys[line] = Self.solve(list.sorted { $0.time < $1.time }.map { ($0.time, $0.value) })
        }
    }

    private static func solve(_ frames: [(time: Double, value: UInt32)]) -> Key {
        var votes = [(zero: Int, one: Int)](repeating: (0, 0), count: ShotCounter.imageIDBits)
        for (a, b) in zip(frames, frames.dropFirst()) where a.time < b.time && a.value != b.value {
            let bit = 31 - (a.value ^ b.value).leadingZeroBitCount
            if a.value >> UInt32(bit) & 1 == 0 { votes[bit].zero += 1 } else { votes[bit].one += 1 }
        }
        var key = Key()
        let fullMask: UInt32 = (1 << UInt32(ShotCounter.imageIDBits)) - 1
        if let first = frames.first?.value {
            var varying: UInt32 = 0
            for f in frames.dropFirst() { varying |= (f.value ^ first) }
            key.constantMask = (~varying) & fullMask
            key.constantValue = first & key.constantMask
        }
        for (bit, v) in votes.enumerated() where max(v.zero, v.one) > 4 * min(v.zero, v.one) {
            // A camera can repeat numbers after losing power, so accept a few contrary votes.
            key.known |= 1 << UInt32(bit)
            if v.one > v.zero { key.bits |= 1 << UInt32(bit) }
        }
        return key
    }

    /// Where a frame sits in its body's count. Positions compare only when `group` matches too.
    struct Position { var line: Line; var group: UInt32; var index: Int64 }

    func position(_ m: CaptureMetadata) -> Position? {
        guard let c = m.shotCounter, let line = Self.line(m) else { return nil }
        switch c.encoding {
        case .plain:
            return Position(line: line, group: 0, index: Int64(c.value))
        case .canonFileNumber:
            return ShotCounter.linearFileNumber(c.value).map { Position(line: line, group: 0, index: $0) }
        case .canonImageID:
            guard let key = keys[line], key.known != 0 else { return nil }
            // Only the contiguous low-bit prefix forms a continuous counter: a varying unknown bit
            // below a known bit would split consecutive shots into separate groups with fake gaps.
            // Unresolved bits below the highest known bit that are constant across the entire line
            // cancel out in `(b ^ key) - (a ^ key)`, so bridging through them preserves exact distances.
            let fullMask: UInt32 = (1 << UInt32(ShotCounter.imageIDBits)) - 1
            let highestKnown = 31 - key.known.leadingZeroBitCount
            let lowBitsMask: UInt32 = highestKnown >= ShotCounter.imageIDBits
                ? fullMask
                : (1 << UInt32(highestKnown + 1)) - 1
            let effectiveKnown = key.known | (key.constantMask & lowBitsMask)
            let lowestUnknown = (~effectiveKnown).trailingZeroBitCount
            let contiguousMask: UInt32 = lowestUnknown >= ShotCounter.imageIDBits
                ? fullMask
                : (1 << UInt32(lowestUnknown)) - 1
            guard contiguousMask != 0 else { return nil }
            let bridgedConstant = (key.constantMask & contiguousMask) & ~key.known
            guard (c.value & bridgedConstant) == (key.constantValue & bridgedConstant) else { return nil }
            return Position(line: line, group: c.value & ~contiguousMask, index: Int64((c.value ^ key.bits) & contiguousMask))
        }
    }

    /// Shots the camera counted after `a` up to and including `b`, or nil when the frames can't settle it.
    func distance(from a: CaptureMetadata, to b: CaptureMetadata) -> Int64? {
        guard let p = position(a), let q = position(b), p.line == q.line, p.group == q.group else { return nil }
        return q.index - p.index
    }
}
