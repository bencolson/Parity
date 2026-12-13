import SwiftUI
import ParityCore

/// One shoot day: a lane per camera body showing verified, unchecked, and incomplete segments.
struct DayTimelineView: View {
    let day: DayTimeline

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(Fmt.day.string(from: day.day))
                    .font(.subheadline.weight(.semibold))
                Text(Fmt.plural(day.frames, "frame"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                Spacer()
                if day.proxies > 0 {
                    Label("\(day.proxies.formatted()) incomplete", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                        .monospacedDigit()
                } else if day.unseen == 0 && day.waived == 0 {
                    Label("Verified", systemImage: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.green)
                }
            }

            ForEach(day.lanes) { lane in
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text(lane.label)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        if lane.unseen > 0 {
                            Text("\(lane.unseen.formatted()) unchecked")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                                .monospacedDigit()
                        }
                    }
                    LaneBar(lane: lane, start: day.start, end: day.end)
                        .frame(height: 8)
                        .help(laneHelp(lane) + "\nClick a segment to show its frames in Finder.")
                }
            }

            HStack {
                Text(Fmt.time.string(from: day.start))
                Spacer()
                Text(Fmt.time.string(from: day.end))
            }
            .font(.caption2)
            .foregroundStyle(.tertiary)
            .monospacedDigit()
        }
    }

    private func laneHelp(_ lane: BodyLane) -> String {
        lane.segments.filter { $0.coverage != .verified }.map {
            "\(Fmt.range($0.start, $0.end)): \($0.coverage.helpLabel) (\($0.frames.formatted()))"
        }.joined(separator: "\n")
    }
}

private extension Coverage {
    var helpLabel: String {
        switch self {
        case .verified: return "verified"
        case .waived: return "skipped (card wiped)"
        case .unseen: return "unchecked"
        case .proxy: return "incomplete"
        }
    }
}

struct LaneBar: View {
    let lane: BodyLane
    let start: Date
    let end: Date

    var body: some View {
        GeometryReader { geo in
            canvas
                .contentShape(Rectangle())
                .onTapGesture(coordinateSpace: .local) { point in
                    if let seg = segment(atX: point.x, width: geo.size.width), let target = seg.revealTarget {
                        reveal(target.files)
                    }
                }
                .linkPointer()
        }
    }

    private var span: TimeInterval { max(end.timeIntervalSince(start), 60) }

    private func xRange(_ seg: TimelineSegment, width: CGFloat) -> ClosedRange<CGFloat> {
        let x0 = CGFloat(seg.start.timeIntervalSince(start) / span) * width
        let x1 = CGFloat(seg.end.timeIntervalSince(start) / span) * width
        let w = max(x1 - x0, 3)
        let lo = min(x0, width - w)
        return lo...(lo + w)
    }

    /// The segment under the click, preferring the most urgent one (as drawn on top), else the nearest
    /// within a few points so thin segments stay clickable.
    private func segment(atX x: CGFloat, width: CGFloat) -> TimelineSegment? {
        let ordered = lane.segments.sorted { $0.coverage > $1.coverage }
        if let hit = ordered.first(where: { xRange($0, width: width).contains(x) }) { return hit }
        let nearest = lane.segments.min { distance(x, xRange($0, width: width)) < distance(x, xRange($1, width: width)) }
        return nearest.flatMap { distance(x, xRange($0, width: width)) <= 4 ? $0 : nil }
    }

    private func distance(_ x: CGFloat, _ r: ClosedRange<CGFloat>) -> CGFloat {
        r.contains(x) ? 0 : min(abs(x - r.lowerBound), abs(x - r.upperBound))
    }

    private var canvas: some View {
        Canvas { ctx, size in
            let track = Path(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: size.height / 2)
            ctx.fill(track, with: .color(.secondary.opacity(0.12)))

            // Draw incomplete segments last so they stay visible.
            for seg in lane.segments.sorted(by: { $0.coverage < $1.coverage }) {
                let r = xRange(seg, width: size.width)
                let rect = CGRect(x: r.lowerBound, y: 0, width: r.upperBound - r.lowerBound, height: size.height)
                ctx.fill(Path(roundedRect: rect, cornerRadius: 2), with: .color(seg.coverage.color))
            }
        }
    }
}

private extension View {
    @ViewBuilder
    func linkPointer() -> some View {
        if #available(macOS 15, *) {
            pointerStyle(.link)
        } else {
            onContinuousHover { phase in
                if case .active = phase { NSCursor.pointingHand.set() } else { NSCursor.arrow.set() }
            }
        }
    }
}
