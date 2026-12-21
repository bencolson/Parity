import Foundation

/// How fast a backup drive took one sync's data, sampled over time. Kept in the log to show whether and
/// when a drive slows down partway through a long copy.
public struct WriteSpeed: Codable, Sendable, Hashable {
    /// Writing time each sample covers. Longer than the few-second dips healthy drives show.
    public static let sampleSeconds = 5.0
    /// A stretch slower than half the drive's normal speed is worth noting once it has lasted this long.
    static let slowSeconds = 30.0
    static let slowSamples = Int(slowSeconds / sampleSeconds)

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
        let width = min(samples.count, Self.slowSamples)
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
    private var slowSpeed: Int?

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

    /// The drive's recent slow speed in MB/s, or nil while it writes normally. Starts once the drive has been
    /// below half its normal speed for `slowSeconds` and ends only when it has been faster for as long:
    /// a drive with a full cache alternates between short fast bursts and long slow stretches.
    var slowedTo: Int? {
        lock.lock(); defer { lock.unlock() }
        return slowSpeed
    }

    private func closeSample() {
        samples.append(Int((Double(bytes) / 1_000_000 / seconds).rounded()))
        bytes = 0; seconds = 0
        let normal = WriteSpeed(samples: samples).normal
        let recent = samples.suffix(WriteSpeed.slowSamples)
        guard recent.count == WriteSpeed.slowSamples else { return }
        let slowNow = recent.filter { $0 * 2 < normal }.count
        if slowNow == 0 { slowSpeed = nil; return }
        guard slowSpeed != nil || slowNow == recent.count else { return }
        let slow = samples.filter { $0 * 2 < normal }.suffix(WriteSpeed.slowSamples)
        slowSpeed = slow.reduce(0, +) / slow.count
    }

    /// nil when too little was written to say anything.
    func finish() -> WriteSpeed? {
        lock.lock(); defer { lock.unlock() }
        if seconds >= WriteSpeed.sampleSeconds / 2 { closeSample() }
        return samples.isEmpty ? nil : WriteSpeed(samples: samples, freeBytes: freeBytes)
    }
}

/// Decides when a slowed backup drive is worth a notification.
public struct SlowDriveAlerts: Sendable {
    public struct Alert: Sendable, Hashable {
        public var title: String
        public var body: String
    }

    /// Less than this left and the backup is done before the news is any use.
    static let minimumSecondsLeft = 120.0
    /// Automatic backups stop and start with shooting; one long copy shouldn't alert on every restart.
    static let repeatInterval: TimeInterval = 3600

    private var alertedAt: [String: Date] = [:]

    public init() {}

    public mutating func alert(for p: BackupSyncProgress, now: Date = Date()) -> Alert? {
        guard let speed = p.slowedTo, let left = p.estimatedSecondsRemaining, left >= Self.minimumSecondsLeft else { return nil }
        if let last = alertedAt[p.destinationID], now.timeIntervalSince(last) < Self.repeatInterval { return nil }
        alertedAt[p.destinationID] = now
        return Alert(title: "\(p.volumeName) Has Slowed Down",
                     body: "It's now writing at \(speed) MB/s, probably because its write cache is full. "
                        + "The backup is still running, with about \(Self.duration(left)) left. Keep the drive plugged in.")
    }

    /// Rounded to 5 minutes past the first 10: the estimate is no better than that.
    static func duration(_ seconds: Double) -> String {
        let step = seconds > 600 ? 300.0 : 60.0
        let f = DateComponentsFormatter()
        f.unitsStyle = .full
        f.allowedUnits = [.day, .hour, .minute]
        f.maximumUnitCount = 2
        return f.string(from: (seconds / step).rounded() * step) ?? "\(Int(seconds / 60)) minutes"
    }
}
