import Foundation

public enum Coverage: Int, Sendable, Comparable {
    /// Session copy is intact and the frame has been seen on a scanned card.
    case verified
    /// Session copy is intact, but the card that held it was wiped before Parity saw it and the
    /// operator chose to skip verification.
    case waived
    /// Session copy is intact but no scanned card has held this frame yet.
    case unseen
    /// Session only holds a crxp proxy (or a damaged copy).
    case proxy

    public static func < (a: Coverage, b: Coverage) -> Bool { a.rawValue < b.rawValue }
}

public struct TimelineSegment: Sendable, Hashable {
    public var start: Date
    public var end: Date
    public var coverage: Coverage
    public var frames: Int
    /// Session copies of this segment's frames (the one counted for each frame).
    public var files: [URL] = []

    /// The session folder holding most of this segment's frames, and the frames in it: what to show
    /// in Finder.
    public var revealTarget: (folder: URL, files: [URL])? {
        let byFolder = Dictionary(grouping: files) { $0.deletingLastPathComponent() }
        guard let best = byFolder.max(by: { ($0.value.count, $1.key.path) < ($1.value.count, $0.key.path) }) else { return nil }
        return (best.key, best.value)
    }
}

/// A run of frames sharing the same state on the session's backups.
public struct BackupSegment: Sendable, Hashable {
    public var start: Date
    public var end: Date
    public var state: BackupFrameState
    public var frames: Int
}

public struct BodyLane: Sendable, Identifiable, Hashable {
    public var id: String
    public var label: String
    public var segments: [TimelineSegment]
    public var frames: Int
    public var proxies: Int
    public var unseen: Int
    public var waived: Int
    /// Backup state of this lane's frames; empty when none of them belongs to a session with a
    /// connected backup.
    public var backupSegments: [BackupSegment] = []
    public var backupCounts: [BackupFrameState: Int] = [:]
}

public struct DayTimeline: Sendable, Identifiable, Hashable {
    public var id: Date { day }
    public var day: Date
    public var start: Date
    public var end: Date
    public var lanes: [BodyLane]
    public var frames: Int { lanes.reduce(0) { $0 + $1.frames } }
    public var proxies: Int { lanes.reduce(0) { $0 + $1.proxies } }
    public var unseen: Int { lanes.reduce(0) { $0 + $1.unseen } }
    public var waived: Int { lanes.reduce(0) { $0 + $1.waived } }
    public var hasBackups: Bool { lanes.contains { !$0.backupSegments.isEmpty } }
}

/// "Insert the card from this body that covers this time range."
public struct CardRequest: Sendable, Identifiable, Hashable {
    public var id: String { "\(body)|\(start.timeIntervalSince1970)" }
    public var body: String
    public var label: String
    public var start: Date
    public var end: Date
    public var frames: Int
    public var proxies: Int
    /// Frame keys of the unchecked (intact, never seen on a card) frames in this request: the ones
    /// verification can be skipped for. Incomplete frames are never skippable.
    public var uncheckedKeys: [String]
    public var unchecked: Int { frames - proxies }
}

public enum TimelineBuilder {
    /// Gap after which a lane starts a new block.
    static let breakGap: TimeInterval = 10 * 60

    /// - seen: frame keys found on any card scanned so far.
    /// - available: frame keys on cards mounted right now (never requested — they're actionable already).
    /// - waived: frame keys whose card was wiped unverified; they stop being requested.
    /// - backup: each frame's weakest state across connected backups (see `BackupVerifier.combinedFrames`).
    /// - proxyGracePeriod: ignore proxy stubs modified more recently than this (transfers still in flight).
    public static func build(_ project: ProjectSnapshot, seen: Set<String>, available: Set<String> = [],
                             waived: Set<String> = [], backup: [String: BackupFrameState] = [:],
                             proxyGracePeriod: TimeInterval = 0) -> (days: [DayTimeline], requests: [CardRequest]) {
        struct Frame { var time: Date; var coverage: Coverage; var available: Bool; var key: String; var url: URL }
        let cal = Calendar.current
        var grouped: [Date: [String: [Frame]]] = [:]
        var labels: [String: String] = [:]
        var dedupe = Set<FrameKey>()

        // One entry per unique frame; prefer the healthiest session copy.
        let ordered = project.files.sorted { rank($0) < rank($1) }
        for f in ordered {
            guard let k = f.key, let m = f.metadata, let t = m.cameraTime, dedupe.insert(k).inserted else { continue }
            let real = project.clock.realTime(cameraTime: t, body: m.bodyID)
            let isInFlightProxy = f.health == .proxyStub && proxyGracePeriod > 0
                && project.scannedAt.timeIntervalSince(f.modified) <= proxyGracePeriod
            let cov: Coverage
            if f.health == .intact || isInFlightProxy {
                let id = k.description
                cov = seen.contains(id) ? .verified : waived.contains(id) ? .waived : .unseen
            } else {
                cov = .proxy
            }
            grouped[cal.startOfDay(for: real), default: [:]][m.bodyID, default: []].append(Frame(time: real, coverage: cov, available: available.contains(k.description), key: k.description, url: f.url))
            labels[m.bodyID] = m.bodyLabel
        }

        var days: [DayTimeline] = []
        var requests: [CardRequest] = []
        for (day, bodies) in grouped {
            var lanes: [BodyLane] = []
            var dayStart = Date.distantFuture, dayEnd = Date.distantPast
            for (body, framesUnsorted) in bodies {
                let frames = framesUnsorted.sorted { $0.time < $1.time }
                var segs: [TimelineSegment] = []
                for fr in frames {
                    if var last = segs.last, last.coverage == fr.coverage, fr.time.timeIntervalSince(last.end) < breakGap {
                        last.end = fr.time; last.frames += 1; last.files.append(fr.url)
                        segs[segs.count - 1] = last
                    } else {
                        segs.append(TimelineSegment(start: fr.time, end: fr.time, coverage: fr.coverage, frames: 1, files: [fr.url]))
                    }
                }
                dayStart = min(dayStart, frames.first!.time)
                dayEnd = max(dayEnd, frames.last!.time)
                var backupSegs: [BackupSegment] = []
                var backupCounts: [BackupFrameState: Int] = [:]
                if !backup.isEmpty {
                    for fr in frames {
                        guard let state = backup[fr.key] else { continue }
                        backupCounts[state, default: 0] += 1
                        if var last = backupSegs.last, last.state == state, fr.time.timeIntervalSince(last.end) < breakGap {
                            last.end = fr.time; last.frames += 1
                            backupSegs[backupSegs.count - 1] = last
                        } else {
                            backupSegs.append(BackupSegment(start: fr.time, end: fr.time, state: state, frames: 1))
                        }
                    }
                }
                var lane = BodyLane(id: body, label: labels[body] ?? body, segments: segs, frames: frames.count,
                                    proxies: frames.filter { $0.coverage == .proxy }.count,
                                    unseen: frames.filter { $0.coverage == .unseen }.count,
                                    waived: frames.filter { $0.coverage == .waived }.count)
                lane.backupSegments = backupSegs
                lane.backupCounts = backupCounts
                lanes.append(lane)

                // Merge consecutive frames still needing a card into one request.
                var current: CardRequest?
                for fr in frames {
                    let settled = fr.coverage == .verified || fr.coverage == .waived
                    if settled || fr.available {
                        if settled, let c = current { requests.append(c); current = nil }
                        continue
                    }
                    let proxy = fr.coverage == .proxy ? 1 : 0
                    let keys = fr.coverage == .unseen ? [fr.key] : []
                    if var c = current {
                        c.end = fr.time; c.frames += 1; c.proxies += proxy; c.uncheckedKeys += keys
                        current = c
                    } else {
                        current = CardRequest(body: body, label: lane.label, start: fr.time, end: fr.time,
                                              frames: 1, proxies: proxy, uncheckedKeys: keys)
                    }
                }
                if let c = current { requests.append(c) }
            }
            days.append(DayTimeline(day: day, start: dayStart, end: dayEnd, lanes: lanes.sorted { $0.label < $1.label }))
        }
        requests.sort { ($0.proxies > 0 ? 0 : 1, $0.start) < ($1.proxies > 0 ? 0 : 1, $1.start) }
        return (days.sorted { $0.day > $1.day }, requests)
    }

    private static func rank(_ f: SessionFile) -> Int {
        switch f.health {
        case .intact: return f.bucket == .trash ? 1 : 0
        case .proxyStub: return 2
        default: return 3
        }
    }
}

/// Detected gap in Canon's per-body sequential MakerNote FileNumber counter, suggesting one or more
/// frames never arrived in Capture One (not even as a proxy or in Trash).
public struct FrameGap: Sendable, Identifiable, Hashable {
    public var id: String { "\(body)|\(afterFileNumber)-\(beforeFileNumber)" }
    public var body: String
    public var label: String
    public var afterFileNumber: UInt32
    public var beforeFileNumber: UInt32
    public var afterName: String
    public var beforeName: String
    public var startTime: Date
    public var endTime: Date
    public var missingCount: Int
}

public enum GapDetector {
    /// Converts Canon's folder*10000 + frame(1...9999) FileNumber into a continuous linear counter
    /// so folder rollovers (e.g. 1009999 -> 1010001) don't look like dropped frames.
    static func linearIndex(_ fileNumber: UInt32) -> Int64? {
        guard fileNumber > 0 else { return nil }
        let folder = Int64(fileNumber / 10_000)
        let frame = Int64(fileNumber % 10_000)
        guard frame >= 1, frame <= 9_999 else { return nil }
        return folder * 9_999 + (frame - 1)
    }

    /// Finds gaps in Canon MakerNote FileNumber per body across all session files (including Trash,
    /// since trashed frames did arrive). Ignores gaps whose trailing frame arrived within `gracePeriod`
    /// or that span more than 200 frames / different shoot days (camera counter resets or card swaps).
    public static func detect(_ project: ProjectSnapshot, gracePeriod: TimeInterval = 90) -> [FrameGap] {
        struct Entry {
            var fileNumber: UInt32
            var linear: Int64
            var name: String
            var realTime: Date
            var modified: Date
            var label: String
        }

        var byBody: [String: [UInt32: Entry]] = [:]
        for f in project.files {
            guard let m = f.metadata,
                  let num = m.fileNumber,
                  let lin = linearIndex(num),
                  let t = m.cameraTime else { continue }
            let real = project.clock.realTime(cameraTime: t, body: m.bodyID)
            if byBody[m.bodyID]?[num] == nil {
                byBody[m.bodyID, default: [:]][num] = Entry(
                    fileNumber: num,
                    linear: lin,
                    name: f.url.lastPathComponent,
                    realTime: real,
                    modified: f.modified,
                    label: m.bodyLabel
                )
            }
        }

        let cal = Calendar.current
        var gaps: [FrameGap] = []
        for (body, map) in byBody {
            let sorted = map.values.sorted { $0.linear < $1.linear }
            guard sorted.count >= 2 else { continue }
            for i in 1..<sorted.count {
                let prev = sorted[i - 1]
                let curr = sorted[i]
                let missing = Int(curr.linear - prev.linear - 1)
                guard missing >= 1, missing <= 200 else { continue }
                guard cal.isDate(prev.realTime, inSameDayAs: curr.realTime) else { continue }
                guard curr.realTime >= prev.realTime.addingTimeInterval(-5) else { continue }
                if gracePeriod > 0, project.scannedAt.timeIntervalSince(curr.modified) <= gracePeriod {
                    continue
                }
                gaps.append(FrameGap(
                    body: body,
                    label: curr.label,
                    afterFileNumber: prev.fileNumber,
                    beforeFileNumber: curr.fileNumber,
                    afterName: prev.name,
                    beforeName: curr.name,
                    startTime: prev.realTime,
                    endTime: curr.realTime,
                    missingCount: missing
                ))
            }
        }
        return gaps.sorted { $0.startTime > $1.startTime }
    }
}
