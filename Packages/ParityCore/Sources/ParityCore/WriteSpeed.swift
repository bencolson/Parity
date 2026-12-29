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
    /// MB/s this drive normally reached in earlier backups, when known.
    public var usual: Int?

    public init(samples: [Int], freeBytes: UInt64? = nil, usual: Int? = nil) {
        self.samples = samples; self.freeBytes = freeBytes; self.usual = usual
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

    /// Samples under this are slow: half this run's normal speed, or a third of the usual one. The second is
    /// stricter because earlier backups may have had the drive or its USB hub to themselves.
    var slowBelow: Double { max(Double(normal) / 2, Double(usual ?? 0) / 3) }

    /// The longest slow stretch.
    public var slowdown: Slowdown? {
        let limit = slowBelow
        var longest: Range<Int>?
        var start: Int?
        for i in 0...samples.count {
            if i < samples.count, Double(samples[i]) < limit { start = start ?? i; continue }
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
        if let usual, normal * 3 < usual {
            text += ", far below its usual \(usual) MB/s"
        } else if let s = slowdown {
            let length = s.seconds < 120 ? "\(Int(s.seconds)) s" : "\(Int((s.seconds / 60).rounded())) min"
            text += s.afterBytes == 0 ? "; started at \(s.megabytesPerSecond) MB/s, for \(length)"
                : "; slowed to \(s.megabytesPerSecond) MB/s after "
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
    /// Identifies the drive between backups.
    let driveID: String?
    private let usual: Int?
    private var samples: [Int] = []
    private var bytes: UInt64 = 0
    private var seconds = 0.0
    private var slow: SlowDrive?

    init(freeBytes: UInt64? = nil, driveID: String? = nil, usual: Int? = nil) {
        self.freeBytes = freeBytes; self.driveID = driveID; self.usual = usual
    }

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

    /// nil while the drive writes normally. Starts once it has been slow for `slowSeconds` and ends only when
    /// it has been faster for as long: a drive with a full cache alternates between short fast bursts and
    /// long slow stretches.
    var slowDrive: SlowDrive? {
        lock.lock(); defer { lock.unlock() }
        return slow
    }

    private func closeSample() {
        let rate = Int((Double(bytes) / 1_000_000 / seconds).rounded())
        // A single stalled write lasting e.g. 30–60 s spans multiple sample intervals; emit proportional
        // samples (capped so a sleep/wake anomaly can't flood the history) so SlowDrive fires promptly.
        let count = min(max(1, Int((seconds / WriteSpeed.sampleSeconds).rounded(.down))), WriteSpeed.slowSamples * 4)
        for _ in 0..<count {
            samples.append(rate)
        }
        bytes = 0; seconds = 0
        let limit = WriteSpeed(samples: samples, usual: usual).slowBelow
        let recent = samples.suffix(WriteSpeed.slowSamples)
        guard recent.count == WriteSpeed.slowSamples else { return }
        let slowNow = recent.filter { Double($0) < limit }.count
        if slowNow == 0 { slow = nil; return }
        guard slow != nil || slowNow == recent.count else { return }
        let slowSamples = samples.filter { Double($0) < limit }
        let latest = slowSamples.suffix(WriteSpeed.slowSamples)
        slow = SlowDrive(speed: latest.reduce(0, +) / latest.count, usual: slowSamples.count == samples.count ? usual : nil)
    }

    /// nil when too little was written to say anything.
    func finish() -> WriteSpeed? {
        lock.lock(); defer { lock.unlock() }
        if seconds >= WriteSpeed.sampleSeconds / 2 { closeSample() }
        return samples.isEmpty ? nil : WriteSpeed(samples: samples, freeBytes: freeBytes, usual: usual)
    }
}

/// A drive writing far below its normal speed.
public struct SlowDrive: Sendable, Hashable {
    /// Recent MB/s.
    public var speed: Int
    /// Set when the drive has been slow since the backup began: the MB/s it reached in earlier backups.
    public var usual: Int?

    public init(speed: Int, usual: Int? = nil) {
        self.speed = speed; self.usual = usual
    }

    /// One line for the backup panel.
    public var summary: String {
        if let usual {
            return "Drive is writing at \(speed) MB/s, usually \(usual) MB/s. Its write cache may still be full, or it's on a slower cable or port."
        }
        return "Drive slowed to \(speed) MB/s. Its write cache is probably full, so keep it plugged in."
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
        guard let slow = p.slowDrive, let left = p.estimatedSecondsRemaining, left >= Self.minimumSecondsLeft else { return nil }
        if let last = alertedAt[p.destinationID], now.timeIntervalSince(last) < Self.repeatInterval { return nil }
        alertedAt[p.destinationID] = now
        let running = "The backup is still running, with about \(Self.duration(left)) left."
        if let usual = slow.usual {
            return Alert(title: "\(p.volumeName) Is Slower Than Usual",
                         body: "It's writing at \(slow.speed) MB/s, usually \(usual) MB/s. Its write cache may still be full, "
                            + "or it's on a slower cable or port. \(running)")
        }
        return Alert(title: "\(p.volumeName) Has Slowed Down",
                     body: "It's now writing at \(slow.speed) MB/s, probably because its write cache is full. \(running) "
                        + "Keep the drive plugged in.")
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
