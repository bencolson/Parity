import Foundation

public enum Coverage: Int, Sendable, Comparable {
    /// Session copy is intact and the frame has been seen on a scanned card.
    case verified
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
}

public struct BodyLane: Sendable, Identifiable, Hashable {
    public var id: String
    public var label: String
    public var segments: [TimelineSegment]
    public var frames: Int
    public var proxies: Int
    public var unseen: Int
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
}

public enum TimelineBuilder {
    /// Gap after which a lane starts a new block.
    static let breakGap: TimeInterval = 10 * 60

    /// - seen: frame keys found on any card scanned so far.
    /// - available: frame keys on cards mounted right now (never requested — they're actionable already).
    /// - proxyGracePeriod: ignore proxy stubs modified more recently than this (transfers still in flight).
    public static func build(_ project: ProjectSnapshot, seen: Set<String>, available: Set<String> = [],
                             proxyGracePeriod: TimeInterval = 0) -> (days: [DayTimeline], requests: [CardRequest]) {
        struct Frame { var time: Date; var coverage: Coverage; var available: Bool }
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
                cov = seen.contains(k.description) ? .verified : .unseen
            } else {
                cov = .proxy
            }
            grouped[cal.startOfDay(for: real), default: [:]][m.bodyID, default: []].append(Frame(time: real, coverage: cov, available: available.contains(k.description)))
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
                        last.end = fr.time; last.frames += 1
                        segs[segs.count - 1] = last
                    } else {
                        segs.append(TimelineSegment(start: fr.time, end: fr.time, coverage: fr.coverage, frames: 1))
                    }
                }
                dayStart = min(dayStart, frames.first!.time)
                dayEnd = max(dayEnd, frames.last!.time)
                let lane = BodyLane(id: body, label: labels[body] ?? body, segments: segs, frames: frames.count,
                                    proxies: frames.filter { $0.coverage == .proxy }.count,
                                    unseen: frames.filter { $0.coverage == .unseen }.count)
                lanes.append(lane)

                // Merge consecutive frames still needing a card into one request.
                var current: CardRequest?
                for fr in frames {
                    if fr.coverage == .verified || fr.available {
                        if fr.coverage == .verified, let c = current { requests.append(c); current = nil }
                        continue
                    }
                    let proxy = fr.coverage == .proxy ? 1 : 0
                    if var c = current {
                        c.end = fr.time; c.frames += 1; c.proxies += proxy
                        current = c
                    } else {
                        current = CardRequest(body: body, label: lane.label, start: fr.time, end: fr.time, frames: 1, proxies: proxy)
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
