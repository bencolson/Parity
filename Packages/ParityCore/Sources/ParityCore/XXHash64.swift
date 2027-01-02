import CParityHash
import Foundation

/// Streaming xxHash64 backed by a thin C implementation (`CParityHash`) for zero-bounds-check
/// throughput on Apple Silicon. Used for full-file verification of every byte Parity writes or deletes.
public struct XXHash64: Sendable {
    private var state = parity_xxh64_state_t()

    public init(seed: UInt64 = 0) {
        parity_xxh64_init(&state, seed)
    }

    public mutating func update(_ input: UnsafeRawBufferPointer) {
        guard let base = input.baseAddress, input.count > 0 else { return }
        parity_xxh64_update(&state, base, input.count)
    }

    public mutating func update(_ data: Data) {
        data.withUnsafeBytes { update($0) }
    }

    public func digest() -> UInt64 {
        var copy = state
        return parity_xxh64_digest(&copy)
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
        for val in [state.v1, state.v2, state.v3, state.v4, state.seed, state.total_len] {
            var le = val.littleEndian
            withUnsafeBytes(of: &le) { out.append(contentsOf: $0) }
        }
        var bufCount = state.memsize.littleEndian
        withUnsafeBytes(of: &bufCount) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: state.mem64) { out.append(contentsOf: $0) }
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
        let bufCount = readU32(56)
        guard bufCount < 32 else { return nil }

        state.v1 = readU64(8)
        state.v2 = readU64(16)
        state.v3 = readU64(24)
        state.v4 = readU64(32)
        state.seed = readU64(40)
        state.total_len = readU64(48)
        state.memsize = bufCount
        state.reserved = 0
        withUnsafeMutableBytes(of: &state.mem64) { dst in
            data.withUnsafeBytes { src in
                dst.copyMemory(from: UnsafeRawBufferPointer(start: src.baseAddress! + 60, count: 32))
            }
        }
    }

    /// Full-file hash. Uses F_NOCACHE by default; note this only avoids *populating* the cache — pages
    /// already resident are still served from RAM (see `PosixIOHints.evictFromCache`).
    /// `chunkSize` defaults to 8 MiB on local sequential reads.
    /// `shouldStop` is polled between chunks so a long file (a multi-gigabyte clip) can be abandoned
    /// mid-read; it then throws `HashCancelled`.
    public static func hashFile(_ url: URL, noCache: Bool = true, readAhead: Bool = false, chunkSize: Int = 8 << 20,
                                shouldStop: (() -> Bool)? = nil,
                                onChunk: ((Int) -> Bool)? = nil) throws -> UInt64 {
        let reader = try FileReader(url: url, noCache: noCache, readAhead: readAhead)
        var h = XXHash64()
        try reader.stream(chunkSize: chunkSize) { chunk in
            if let shouldStop, shouldStop() { throw HashCancelled() }
            h.update(chunk)
            if let onChunk, !onChunk(chunk.count) { throw HashCancelled() }
        }
        return h.digest()
    }

    /// Thrown by `hashFile` when its `shouldStop` returns true.
    public struct HashCancelled: Error, Sendable {}
}

extension UInt64 {
    /// 16-digit hex, as xxhsum prints it.
    public var hex16: String {
        let s = String(self, radix: 16)
        return String(repeating: "0", count: Swift.max(0, 16 - s.count)) + s
    }
}
