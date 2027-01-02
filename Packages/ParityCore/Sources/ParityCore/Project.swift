import Foundation

// MARK: - Sessions

public enum Bucket: String, Codable, Sendable {
    case capture, selects, trash, other
}

public struct SessionRef: Hashable, Codable, Sendable, Identifiable {
    public var url: URL
    public var name: String
    public var id: String { url.path }
    public var captureFolder: URL { url.appendingPathComponent("Capture", isDirectory: true) }
    /// Where Parity puts shots that never transferred.
    public var recoveredFolder: URL { captureFolder.appendingPathComponent("Recovered", isDirectory: true) }

    public init(url: URL) {
        self.url = url.standardizedFileURL.resolvingSymlinksInPath()
        self.name = url.lastPathComponent
    }
}

public struct SessionFile: Hashable, Sendable, Identifiable {
    public var url: URL
    public var session: SessionRef
    public var bucket: Bucket
    /// Folder relative to the session root, e.g. "Capture/StudioA".
    public var relativeFolder: String
    public var size: UInt64
    public var created: Date?
    public var modified: Date
    /// `lstat(2)` stamp captured during scanning (including `ctime`) so card checksum verifications
    /// invalidate automatically if the session copy is rewritten in place.
    public var stamp: FileStamp? = nil
    /// nil when the file is an online-only cloud placeholder (not read, to avoid triggering a download).
    public var inspection: Inspection?

    public var id: String { url.path }
    public var key: FrameKey? { inspection?.key }
    public var health: FileHealth? { inspection?.health }
    public var metadata: CaptureMetadata? { inspection?.metadata }
    public var isOffline: Bool { inspection == nil }
    public var isRecoveredCopy: Bool { url.pathComponents.contains("Recovered") }
}

public enum SessionLocator {
    /// Finds Capture One sessions (folders holding a `.cosessiondb`) at or below each root.
    public static func sessions(under roots: [URL], maxDepth: Int = 4) -> [SessionRef] {
        var found: [String: SessionRef] = [:]
        let fm = FileManager.default
        func visit(_ dir: URL, depth: Int) {
            guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else { return }
            if items.contains(where: { $0.pathExtension.lowercased() == "cosessiondb" }) {
                let s = SessionRef(url: dir)
                found[s.id] = s
                return
            }
            guard depth < maxDepth else { return }
            for item in items where (try? item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                let name = item.lastPathComponent
                if ["CaptureOne", "Output", "Cache", "DCIM"].contains(name) || name.hasSuffix(".app") { continue }
                visit(item, depth: depth + 1)
            }
        }
        for root in roots { visit(root.standardizedFileURL, depth: 0) }
        return found.values.sorted { $0.url.path < $1.url.path }
    }

    /// Walks up from a file or folder to the session folder containing a `.cosessiondb`.
    public static func session(containing url: URL) -> SessionRef? {
        if url.pathExtension.lowercased() == "cosessiondb" {
            return FileManager.default.fileExists(atPath: url.path) ? SessionRef(url: url.deletingLastPathComponent()) : nil
        }
        var dir = url.hasDirectoryPath ? url : url.deletingLastPathComponent()
        for _ in 0..<6 {
            if let items = try? FileManager.default.contentsOfDirectory(atPath: dir.path),
               items.contains(where: { $0.lowercased().hasSuffix(".cosessiondb") }) {
                return SessionRef(url: dir)
            }
            let parent = dir.deletingLastPathComponent()
            if parent.path == dir.path { break }
            dir = parent
        }
        return nil
    }

    /// True when a session holds nothing but what Capture One creates for a new one: its database, its own
    /// `CaptureOne` folders and empty folders. Any other file counts as use, whatever its type or folder.
    /// False when the session can't be read in full (an unplugged drive is not an empty session).
    public static func isUntouched(_ session: SessionRef) -> Bool {
        let fm = FileManager.default
        guard let top = try? fm.contentsOfDirectory(atPath: session.url.path),
              top.contains(where: { $0.lowercased().hasSuffix(".cosessiondb") }) else { return false }
        var readFailed = false
        guard let e = fm.enumerator(at: session.url, includingPropertiesForKeys: [.isDirectoryKey],
                                    options: [.skipsHiddenFiles],
                                    errorHandler: { _, _ in readFailed = true; return false }) else { return false }
        for case let url as URL in e {
            let name = url.lastPathComponent
            guard let isDirectory = try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory else { return false }
            if isDirectory {
                if name == "CaptureOne" { e.skipDescendants() }
                continue
            }
            if Noise.isNoise(name) || name.lowercased().contains(".cosessiondb") { continue }
            return false
        }
        return !readFailed
    }
}

/// Files Parity never treats as images.
enum Noise {
    static let sidecarExtensions: Set<String> = ["cos", "cop", "cot", "cof", "comask", "ctg", "xmp", "ds_store"]
    static func isNoise(_ name: String) -> Bool {
        name.hasPrefix("._") || name == ".DS_Store" || name.hasPrefix(".") || sidecarExtensions.contains((name as NSString).pathExtension.lowercased())
    }
    static func isRaw(_ url: URL) -> Bool { url.pathExtension.lowercased() == "cr3" && !isNoise(url.lastPathComponent) }
    /// Camera files other than CR3, read only for their shot counter.
    static func isCountedImage(_ url: URL) -> Bool {
        ShotCounterReader.extensions.contains(url.pathExtension.lowercased()) && !isNoise(url.lastPathComponent)
    }
}

// MARK: - Project snapshot

public struct ProjectSnapshot: Sendable {
    public let sessions: [SessionRef]
    public let files: [SessionFile]
    /// Camera files other than CR3 (other makes' raws, JPEGs). Only dropped-frame detection reads these:
    /// they aren't matched to cards, checked for damage or counted as frames.
    public let otherImages: [SessionFile]
    public let clock: ClockModel
    /// `clock` for the bodies in `otherImages`.
    let otherClock: ClockModel
    public let window: ShootWindow
    /// The time grace periods are measured against: when the files were last read, advanced by the app
    /// while it waits for an in-flight transfer to settle.
    public var scannedAt: Date
    public let byKey: [FrameKey: [SessionFile]]
    public let byMoment: [String: [SessionFile]]
    /// Per body, non-trash identified frames sorted by camera time (for neighbour lookups).
    public let byBody: [String: [SessionFile]]
    /// Capture One proxy stubs (incomplete wireless transfers), computed once per scan.
    public let stubs: [SessionFile]
    /// Every camera body with at least one identified frame in the project (Trash included).
    public let bodies: Set<String>

    public init(sessions: [SessionRef], files: [SessionFile], otherImages: [SessionFile] = [], scannedAt: Date = Date()) {
        self.sessions = sessions
        self.files = files
        self.otherImages = otherImages
        self.otherClock = ClockModel.calibrate(otherImages)
        self.scannedAt = scannedAt
        let clock = ClockModel.calibrate(files)
        self.clock = clock
        self.window = ShootWindow.build(files: files, clock: clock)
        var byKey: [FrameKey: [SessionFile]] = [:]
        var byMoment: [String: [SessionFile]] = [:]
        var byBody: [String: [SessionFile]] = [:]
        var stubs: [SessionFile] = []
        var bodies = Set<String>()
        for f in files {
            if f.health == .proxyStub { stubs.append(f) }
            if let m = f.metadata {
                bodies.insert(m.bodyID)
                if f.bucket != .trash, f.key != nil { byBody[m.bodyID, default: []].append(f) }
            }
            guard let k = f.key else { continue }
            byKey[k, default: []].append(f)
            byMoment[k.moment, default: []].append(f)
        }
        for (b, list) in byBody {
            // Sort on times read once: reading them in the comparator copies each file's metadata.
            byBody[b] = list.map { ($0.metadata?.cameraTime ?? 0, $0) }.sorted { $0.0 < $1.0 }.map(\.1)
        }
        self.byKey = byKey
        self.byMoment = byMoment
        self.byBody = byBody
        self.stubs = stubs
        self.bodies = bodies
    }

    public var damaged: [SessionFile] { files.filter { $0.health == .corrupt || $0.health == .truncated } }
    public var offline: [SessionFile] { files.filter(\.isOffline) }
    public var identifiedCount: Int { files.reduce(0) { $0 + ($1.key == nil ? 0 : 1) } }

    public func realTime(_ f: SessionFile) -> Date? {
        guard let m = f.metadata, let t = m.cameraTime else { return nil }
        return clock.realTime(cameraTime: t, body: m.bodyID)
    }
}

public enum ProjectScanner {
    public struct Progress: Sendable { public var done: Int; public var total: Int }

    /// Scans every session, reusing cached inspections for unchanged files. Proxy stubs are always
    /// re-inspected in case Capture One finished the transfer in the background.
    public static func scan(sessions: [SessionRef], store: IndexStore?, progress: (@Sendable (Progress) -> Void)? = nil) -> ProjectSnapshot {
        var collector = Collector()
        for session in sessions { collector.enumerate(session.url, in: session) }
        let files = process(collector.found, store: store, bypassCache: false, progress: progress)
        return ProjectSnapshot(sessions: sessions, files: files.filter { Noise.isRaw($0.url) },
                               otherImages: files.filter { !Noise.isRaw($0.url) })
    }

    static let resourceKeys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey, .creationDateKey, .isRegularFileKey]

    /// Folders inside a session that never hold shots Parity tracks (Capture One's own data, exports,
    /// Parity's backup archive, and NAS snapshot/recycle directories).
    static let excludedFolders: Set<String> = [
        "CaptureOne", "Output", "_Parity",
        "#snapshot", "@Recently-Snapshot", ".snapshot", "~snapshot", ".zfs",
        "@eaDir", "#recycle", "@Recycle", ".@__thumb",
    ]
    static func isExcludedFolder(_ name: String) -> Bool { excludedFolders.contains(name) }

    struct PendingFile: Sendable {
        var session: SessionRef; var url: URL; var size: UInt64; var mtime: Date?; var created: Date?
        var relativeFolder: String; var bucket: Bucket
    }

    /// Gathers camera files to inspect, resolving each folder's session-relative path once.
    struct Collector {
        var found: [PendingFile] = []
        var seen = Set<String>()
        // Resolving symlinks costs several syscalls, so do it once per directory rather than per file.
        private var folderInfo: [String: (relative: String, bucket: Bucket)] = [:]

        /// Adds every tracked camera file at or below `dir` (a folder inside `session`).
        mutating func enumerate(_ dir: URL, in session: SessionRef) {
            guard let e = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: ProjectScanner.resourceKeys,
                                                         options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return }
            for case let url as URL in e {
                if ProjectScanner.isExcludedFolder(url.lastPathComponent) { e.skipDescendants(); continue }
                add(url, in: session)
            }
        }

        /// Adds one file if it is a regular, tracked camera file.
        mutating func add(_ candidate: URL, in session: SessionRef) {
            // One path form for every file, whether it came from the enumerator (which reports
            // /private/var/...) or from FSEvents, so full scans and incremental updates agree.
            let url = URL(fileURLWithPath: ProjectScanner.normalize(candidate.path))
            // Read attributes from `candidate`: an enumerator's URL already holds them (fetched in bulk),
            // while `url` is new and would cost another stat, a network round trip on a NAS.
            guard Noise.isRaw(url) || Noise.isCountedImage(url), !seen.contains(url.path),
                  let rv = try? candidate.resourceValues(forKeys: Set(ProjectScanner.resourceKeys)), rv.isRegularFile == true else { return }
            let dir = url.deletingLastPathComponent()
            let cacheKey = session.id + "\u{0}" + dir.path
            let info: (relative: String, bucket: Bucket)
            if let cached = folderInfo[cacheKey] {
                info = cached
            } else {
                let rootParts = session.url.pathComponents
                let parts = dir.resolvingSymlinksInPath().pathComponents
                let rel = parts.starts(with: rootParts) ? parts.dropFirst(rootParts.count).joined(separator: "/") : ""
                info = (rel, ProjectScanner.bucket(forRelativeFolder: rel))
                folderInfo[cacheKey] = info
            }
            seen.insert(url.path)
            found.append(PendingFile(session: session, url: url, size: UInt64(rv.fileSize ?? 0),
                                     mtime: rv.contentModificationDate, created: rv.creationDate,
                                     relativeFolder: info.relative, bucket: info.bucket))
        }
    }

    /// Inspects pending files in parallel. `bypassCache` re-reads every file (used for paths FSEvents
    /// reported as changed, where the cached inspection may be stale even if size and mtime match).
    static func process(_ pending: [PendingFile], store: IndexStore?, bypassCache: Bool,
                        progress: (@Sendable (Progress) -> Void)? = nil) -> [SessionFile] {
        final class Accumulator: @unchecked Sendable {
            let lock = NSLock()
            var toStore: [(path: String, size: UInt64, mtime: Double, inspection: Inspection)] = []
            var done = 0
        }
        let total = pending.count
        let acc = Accumulator()
        var results = [SessionFile?](repeating: nil, count: total)

        results.withUnsafeMutableBufferPointer { out in
            nonisolated(unsafe) let out = out
            DispatchQueue.concurrentPerform(iterations: total) { i in
                let p = pending[i]
                let mtime = p.mtime?.timeIntervalSince1970 ?? 0
                let info = lstatInfo(p.url)
                var inspection: Inspection?
                if info.dataless {
                    inspection = nil
                } else if !bypassCache, let c = store?.cachedInspection(path: p.url.path, size: p.size, mtime: mtime),
                          c.health == .intact,
                          c.revision == Inspection.currentRevision {
                    inspection = c
                } else {
                    inspection = try? Noise.isRaw(p.url) ? CR3Inspector.inspect(url: p.url) : ShotCounterReader.inspect(url: p.url)
                    if let ins = inspection {
                        acc.lock.lock(); acc.toStore.append((p.url.path, p.size, mtime, ins)); acc.lock.unlock()
                    }
                }
                out[i] = SessionFile(url: p.url, session: p.session, bucket: p.bucket, relativeFolder: p.relativeFolder, size: p.size,
                                     created: p.created, modified: p.mtime ?? .distantPast, stamp: info.stamp, inspection: inspection)
                acc.lock.lock(); acc.done += 1; let d = acc.done; acc.lock.unlock()
                if d % 200 == 0 { progress?(Progress(done: d, total: total)) }
            }
        }
        store?.storeInspections(acc.toStore)
        store?.flushTouches()
        progress?(Progress(done: total, total: total))
        return results.compactMap { $0 }
    }

    static func bucket(forRelativeFolder rel: String) -> Bucket {
        switch rel.split(separator: "/").first {
        case "Trash": return .trash
        case "Selects": return .selects
        case "Capture": return .capture
        default: return .other
        }
    }

    /// Single `lstat(2)` returning both the dataless placeholder flag and the file's `FileStamp`.
    static func lstatInfo(_ url: URL) -> (dataless: Bool, stamp: FileStamp?) {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return (false, nil) }
        let SF_DATALESS: UInt32 = 0x4000_0000
        let dataless = st.st_flags & SF_DATALESS != 0
        let stamp: FileStamp? = (st.st_mode & S_IFMT) == S_IFREG
            ? FileStamp(
                size: UInt64(st.st_size),
                mtime: Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1e9,
                ctime: Double(st.st_ctimespec.tv_sec) + Double(st.st_ctimespec.tv_nsec) / 1e9)
            : nil
        return (dataless, stamp)
    }

    /// True for online-only placeholders (iCloud, Dropbox/LucidLink File Provider): reading would download.
    static func isDataless(_ url: URL) -> Bool {
        lstatInfo(url).dataless
    }
}

// MARK: - Clock skew

public struct BodyClock: Sendable, Codable, Hashable {
    public var body: String
    public var label: String
    /// realTime − cameraTime, in seconds.
    public var offset: Double
    public var samples: Int
    /// Median absolute deviation of the per-file offsets.
    public var spread: Double
    public var isReliable: Bool { samples >= 3 && spread < 180 }
    /// Worth telling the user about (beyond normal transfer latency).
    public var isSignificant: Bool { isReliable && abs(offset) >= 120 }

    /// How far the offset may move from the one a notice was dismissed at before it shows again.
    /// Wide enough to absorb transfer-latency wobble in the estimate, narrow enough that a reset or
    /// re-set camera clock is noticed.
    public static let dismissalTolerance: Double = 300

    /// True when a notice dismissed at `dismissedOffset` should stay hidden for this clock: same
    /// direction (ahead/behind) and within `dismissalTolerance` of it.
    public func staysDismissed(dismissedOffset: Double?) -> Bool {
        guard let dismissedOffset else { return false }
        return (offset < 0) == (dismissedOffset < 0) && abs(offset - dismissedOffset) < Self.dismissalTolerance
    }
}

/// Wireless tethering lands each file on the Mac seconds after exposure, so the file's creation time
/// is a reliable reference clock. The median gap per body is that camera's clock error — e.g. a body
/// set to the wrong timezone, or two weeks in the past.
public struct ClockModel: Sendable {
    public var bodies: [String: BodyClock]

    public func offset(for body: String) -> Double {
        guard let b = bodies[body], b.isReliable else { return 0 }
        return abs(b.offset) < 90 ? 0 : b.offset
    }

    public func realTime(cameraTime: Double, body: String) -> Date {
        // cameraTime is naive (UTC-interpreted) wall-clock; shift into local wall-clock first.
        let naiveDate = Date(timeIntervalSince1970: cameraTime)
        let local = naiveDate.addingTimeInterval(-Double(TimeZone.current.secondsFromGMT(for: naiveDate)))
        return local.addingTimeInterval(offset(for: body))
    }

    static func calibrate(_ files: [SessionFile]) -> ClockModel {
        var deltas: [String: [Double]] = [:]
        var labels: [String: String] = [:]
        for f in files where !f.isRecoveredCopy {
            guard let m = f.metadata, let t = m.cameraTime, let created = f.created else { continue }
            let naive = Date(timeIntervalSince1970: t)
            let local = naive.addingTimeInterval(-Double(TimeZone.current.secondsFromGMT(for: naive)))
            deltas[m.bodyID, default: []].append(created.timeIntervalSince(local))
            labels[m.bodyID] = m.bodyLabel
        }
        var out: [String: BodyClock] = [:]
        for (body, d) in deltas {
            let med = median(d)
            let mad = median(d.map { abs($0 - med) })
            out[body] = BodyClock(body: body, label: labels[body] ?? body, offset: med, samples: d.count, spread: mad)
        }
        return ClockModel(bodies: out)
    }

    static func median(_ v: [Double]) -> Double {
        guard !v.isEmpty else { return 0 }
        let s = v.sorted()
        return s.count % 2 == 1 ? s[s.count / 2] : (s[s.count / 2 - 1] + s[s.count / 2]) / 2
    }
}

// MARK: - Shoot window

/// `Calendar.startOfDay` goes through ICU and dominated per-frame loops. A shoot spans a handful of
/// days, so remember each day's interval once it's been looked up.
struct DayCache {
    let calendar: Calendar
    private var days: [DateInterval] = []

    init(_ calendar: Calendar = .current) { self.calendar = calendar }

    mutating func startOfDay(for date: Date) -> Date {
        for day in days where day.start <= date && date < day.end { return day.start }
        guard let day = calendar.dateInterval(of: .day, for: date) else { return calendar.startOfDay(for: date) }
        days.append(day)
        return day.start
    }
}

/// The days this project covers. Card files outside it (older shoots on reused cards) are ignored.
public struct ShootWindow: Sendable {
    public var intervals: [ClosedRange<Date>]
    public var days: [Date]

    public func contains(_ d: Date) -> Bool { intervals.contains { $0.contains(d) } }

    /// Like `contains`, widened by `tolerance` on both sides of every interval.
    public func contains(_ d: Date, tolerance: TimeInterval) -> Bool {
        intervals.contains { d >= $0.lowerBound.addingTimeInterval(-tolerance) && d <= $0.upperBound.addingTimeInterval(tolerance) }
    }

    /// Maximum gap between two tethered shoot days in the same project that is bridged into one
    /// continuous shoot window, so an untethered day between Day 1 and Day 3 isn't ignored as "Other Shoots".
    public static let maxBridgeGap: TimeInterval = 7 * 24 * 3600

    static func build(files: [SessionFile], clock: ClockModel, buffer: TimeInterval = 3 * 3600) -> ShootWindow {
        let cal = Calendar.current
        var dayCache = DayCache(cal)
        var perDay: [Date: (Date, Date)] = [:]
        for f in files {
            guard let m = f.metadata, let t = m.cameraTime else { continue }
            let real = clock.realTime(cameraTime: t, body: m.bodyID)
            let day = dayCache.startOfDay(for: real)
            let cur = perDay[day] ?? (real, real)
            perDay[day] = (min(cur.0, real), max(cur.1, real))
        }
        var ranges: [ClosedRange<Date>] = perDay.map { day, span in
            let dayEnd = cal.date(byAdding: .day, value: 1, to: day)!.addingTimeInterval(-0.001)
            let lo = min(day, span.0).addingTimeInterval(-buffer)
            let hi = max(dayEnd, span.1).addingTimeInterval(buffer)
            return lo...hi
        }.sorted { $0.lowerBound < $1.lowerBound }
        var merged: [ClosedRange<Date>] = []
        for r in ranges {
            if let last = merged.last, r.lowerBound.timeIntervalSince(last.upperBound) <= maxBridgeGap {
                merged[merged.count - 1] = last.lowerBound...max(last.upperBound, r.upperBound)
            } else { merged.append(r) }
        }
        ranges = merged
        return ShootWindow(intervals: ranges, days: perDay.keys.sorted())
    }
}
