import Foundation

/// Errors surfaced by ParityCore. Messages are user-facing.
public enum ParityError: Error, LocalizedError, Sendable, Equatable {
    case io(String, Int32)
    /// I/O failure reading the *source* (primary) side of a copy. Kept distinct from `.io` so a bad
    /// sector on the primary is never mistaken for the backup drive being disconnected.
    case sourceIO(String, Int32)
    case preflight(String)
    /// The only connected, verified backup for a card frame lives on the same physical drive as the
    /// session. Refused by default; callers may offer an explicit user override.
    case sameDriveBackupOnly(String)
    case verification(String)
    case unsupported(String)

    public var errorDescription: String? {
        switch self {
        case .io(let what, let code), .sourceIO(let what, let code): return "\(what): \(String(cString: strerror(code)))"
        case .preflight(let why), .sameDriveBackupOnly(let why): return "Safety check failed: \(why)"
        case .verification(let why): return "Verification failed: \(why)"
        case .unsupported(let why): return why
        }
    }
}

/// Random-access byte source (a file on disk, or in-memory data in tests).
public protocol ByteSource {
    var size: UInt64 { get }
    func read(at offset: UInt64, count: Int) throws -> Data
}

public struct DataSource: ByteSource {
    public let data: Data
    public init(_ data: Data) { self.data = data }
    public var size: UInt64 { UInt64(data.count) }
    public func read(at offset: UInt64, count: Int) throws -> Data {
        guard offset < size, count > 0 else { return Data() }
        let start = data.startIndex + Int(offset)
        let end = min(data.endIndex, start + count)
        return data.subdata(in: start..<end)
    }
}

/// Reads the first `count` bytes of `inner` once and serves reads that fall inside them from memory.
/// Reads that reach past them go to `inner`, so results are the same as reading `inner` directly.
public struct HeadPrefetchedSource: ByteSource {
    public let inner: ByteSource
    private let head: Data

    public init(_ inner: ByteSource, count: Int) throws {
        self.inner = inner
        self.head = try inner.read(at: 0, count: count)
    }

    public var size: UInt64 { inner.size }

    public func read(at offset: UInt64, count: Int) throws -> Data {
        guard count > 0, offset < size else { return Data() }
        let headEnd = UInt64(head.count)
        // Inside the head, or the head holds the whole file (a read past the end stops at it either way).
        if offset + UInt64(count) <= headEnd || (headEnd == size && offset < headEnd) {
            let start = head.startIndex + Int(offset)
            return head.subdata(in: start..<min(head.endIndex, start + count))
        }
        return try inner.read(at: offset, count: count)
    }
}

/// POSIX file reader using pread. `noCache` sets F_NOCACHE so verification reads hit the device,
/// and so large card scans don't evict the user's working set from the page cache.
public final class FileReader: ByteSource, @unchecked Sendable {
    public let url: URL
    public let size: UInt64
    private let fd: Int32

    public init(url: URL, noCache: Bool = false, readAhead: Bool = false) throws {
        self.url = url
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else { throw ParityError.io("Open \(url.lastPathComponent)", errno) }
        if noCache { _ = fcntl(fd, F_NOCACHE, 1) }
        if readAhead { _ = fcntl(fd, F_RDAHEAD, 1) }
        var st = stat()
        guard fstat(fd, &st) == 0 else {
            let err = errno
            close(fd)
            throw ParityError.io("Stat \(url.lastPathComponent)", err)
        }
        self.fd = fd
        self.size = UInt64(st.st_size)
    }

    deinit { close(fd) }

    public func read(at offset: UInt64, count: Int) throws -> Data {
        guard count > 0, offset < size else { return Data() }
        let n = Int(min(UInt64(count), size - offset))
        var data = Data(count: n)
        let got: Int = try data.withUnsafeMutableBytes { buf in
            var total = 0
            while total < n {
                let r = pread(fd, buf.baseAddress! + total, n - total, off_t(offset) + off_t(total))
                if r < 0 {
                    if errno == EINTR { continue }
                    throw ParityError.io("Read \(url.lastPathComponent)", errno)
                }
                if r == 0 { break }
                total += r
            }
            return total
        }
        if got < n { data.removeSubrange(got..<n) }
        return data
    }

    /// Streams the whole file sequentially in fixed-size chunks.
    public func stream(chunkSize: Int = 4 << 20, _ body: (UnsafeRawBufferPointer) throws -> Void) throws {
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: chunkSize, alignment: 16)
        defer { buffer.deallocate() }
        var offset: off_t = 0
        while true {
            let r = pread(fd, buffer, chunkSize, offset)
            if r < 0 {
                if errno == EINTR { continue }
                throw ParityError.io("Read \(url.lastPathComponent)", errno)
            }
            if r == 0 { break }
            try body(UnsafeRawBufferPointer(start: buffer, count: r))
            offset += off_t(r)
        }
    }
}

extension Data {
    @inline(__always) func u8(_ i: Int) -> UInt8 { self[startIndex + i] }
    func be16(_ i: Int) -> UInt16 { UInt16(u8(i)) << 8 | UInt16(u8(i + 1)) }
    func be32(_ i: Int) -> UInt32 {
        UInt32(u8(i)) << 24 | UInt32(u8(i + 1)) << 16 | UInt32(u8(i + 2)) << 8 | UInt32(u8(i + 3))
    }
    func be64(_ i: Int) -> UInt64 { UInt64(be32(i)) << 32 | UInt64(be32(i + 4)) }
    func le16(_ i: Int) -> UInt16 { UInt16(u8(i)) | UInt16(u8(i + 1)) << 8 }
    func le32(_ i: Int) -> UInt32 {
        UInt32(u8(i)) | UInt32(u8(i + 1)) << 8 | UInt32(u8(i + 2)) << 16 | UInt32(u8(i + 3)) << 24
    }
    func fourCC(_ i: Int) -> String {
        String(decoding: subdata(in: startIndex + i..<startIndex + i + 4), as: UTF8.self)
    }
    func slice(_ i: Int, _ n: Int) -> Data {
        let s = startIndex + Swift.max(0, i)
        let e = Swift.min(endIndex, s + Swift.max(0, n))
        return s < e ? subdata(in: s..<e) : Data()
    }
    var isAllZero: Bool { allSatisfy { $0 == 0 } }

    init?(hex: String) {
        var out = Data()
        var it = hex.makeIterator()
        while let a = it.next() {
            guard let b = it.next(), let v = UInt8(String([a, b]), radix: 16) else { return nil }
            out.append(v)
        }
        self = out
    }

    /// Finds a JPEG (SOI … EOI) inside this buffer.
    func extractJPEG() -> Data? {
        guard count > 4 else { return nil }
        var soi: Int?
        for i in 0..<(count - 2) where u8(i) == 0xFF && u8(i + 1) == 0xD8 && u8(i + 2) == 0xFF {
            soi = i; break
        }
        guard let start = soi else { return nil }
        var end: Int?
        var i = count - 2
        while i > start {
            if u8(i) == 0xFF && u8(i + 1) == 0xD9 { end = i + 2; break }
            i -= 1
        }
        guard let stop = end, stop - start > 1024 else { return nil }
        return slice(start, stop - start)
    }
}
