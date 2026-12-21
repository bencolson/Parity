import Foundation

/// How fast a backup drive took one sync's data, sampled over time. Kept in the log to show whether and
/// when a drive slows down partway through a long copy.
public struct WriteSpeed: Codable, Sendable, Hashable {
    /// Writing time each sample covers. Longer than the few-second dips healthy drives show.
    public static let sampleSeconds = 5.0
    /// A stretch slower than half the drive's normal speed is worth noting once it has lasted this long.
    static let slowSeconds = 30.0

    /// Average MB/s over each `sampleSeconds` of writing, in order.
    public var samples: [Int]
    /// Free space on the drive when the sync began: SSDs often slow down as they fill.
    public var freeBytes: UInt64?

    public init(samples: [Int], freeBytes: UInt64? = nil) {
        self.samples = samples; self.freeBytes = freeBytes
    }

    public struct Slowdown: Sendable, Hashable {
        public var afterBytes: UInt64
        public var seconds: Double
        public var megabytesPerSecond: Int
    }

    /// The best speed the drive held for `slowSeconds`. Not the average or median: once a drive has spent
    /// most of a long copy slowed down, those are the slow speed.
    public var normal: Int {
        let width = min(samples.count, Int(Self.slowSeconds / Self.sampleSeconds))
        guard width > 0 else { return 0 }
        return (0...samples.count - width).map { samples[$0..<$0 + width].reduce(0, +) / width }.max() ?? 0
    }

    /// The longest stretch below half the normal speed.
    public var slowdown: Slowdown? {
        let normal = normal
        var longest: Range<Int>?
        var start: Int?
        for i in 0...samples.count {
            if i < samples.count, samples[i] * 2 < normal { start = start ?? i; continue }
            if let s = start, i - s > longest?.count ?? 0 { longest = s..<i }
            start = nil
        }
        guard let r = longest, Double(r.count) * Self.sampleSeconds >= Self.slowSeconds else { return nil }
        let before = samples[..<r.lowerBound].reduce(0, +)
        return Slowdown(afterBytes: UInt64(Double(before) * Self.sampleSeconds * 1_000_000), seconds: Double(r.count) * Self.sampleSeconds,
                        megabytesPerSecond: samples[r].reduce(0, +) / r.count)
    }

    /// For the readable log, e.g. "drive wrote at 437 MB/s; slowed to 120 MB/s after 48 GB, for 2 min".
    public var summary: String? {
        guard !samples.isEmpty else { return nil }
        var text = "drive wrote at \(normal) MB/s"
        if let s = slowdown {
            let length = s.seconds < 120 ? "\(Int(s.seconds)) s" : "\(Int((s.seconds / 60).rounded())) min"
            text += "; slowed to \(s.megabytesPerSecond) MB/s after "
                + "\(ByteCountFormatter.string(fromByteCount: Int64(clamping: s.afterBytes), countStyle: .file)), for \(length)"
        }
        if let freeBytes { text += "; \(ByteCountFormatter.string(fromByteCount: Int64(clamping: freeBytes), countStyle: .file)) free at start" }
        return text
    }

    /// A fan-out sync writes shared files first, then each drive's own; together they're one run.
    static func joined(_ a: WriteSpeed?, _ b: WriteSpeed?) -> WriteSpeed? {
        guard let a, let b else { return a ?? b }
        return WriteSpeed(samples: a.samples + b.samples, freeBytes: a.freeBytes ?? b.freeBytes)
    }
}

/// Collects `WriteSpeed` samples for one drive. Counts only time spent inside write calls, so a slow
/// source, a pause or checksum work doesn't look like a slow drive. Read-back checks of earlier files
/// share the drive with these writes, so the figures run below what a plain copy would reach.
final class WriteSpeedRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private let freeBytes: UInt64?
    private var samples: [Int] = []
    private var bytes: UInt64 = 0
    private var seconds = 0.0

    init(freeBytes: UInt64? = nil) { self.freeBytes = freeBytes }

    /// A reading of the clock to pass to `add(bytes:since:)`. Stops while the Mac sleeps.
    static func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }

    func add(bytes n: Int, since start: UInt64) {
        add(bytes: n, seconds: Double(Self.now() - start) / 1e9)
    }

    func add(bytes n: Int, seconds s: Double) {
        lock.lock(); defer { lock.unlock() }
        bytes += UInt64(max(0, n)); seconds += s
        if seconds >= WriteSpeed.sampleSeconds { closeSample() }
    }

    private func closeSample() {
        samples.append(Int((Double(bytes) / 1_000_000 / seconds).rounded()))
        bytes = 0; seconds = 0
    }

    /// nil when too little was written to say anything.
    func finish() -> WriteSpeed? {
        lock.lock(); defer { lock.unlock() }
        if seconds >= WriteSpeed.sampleSeconds / 2 { closeSample() }
        return samples.isEmpty ? nil : WriteSpeed(samples: samples, freeBytes: freeBytes)
    }
}
