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
                        .help(laneHelp(lane))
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
        Canvas { ctx, size in
            let track = Path(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: size.height / 2)
            ctx.fill(track, with: .color(.secondary.opacity(0.12)))

            let span = max(end.timeIntervalSince(start), 60)
            // Draw incomplete segments last so they stay visible.
            for seg in lane.segments.sorted(by: { $0.coverage < $1.coverage }) {
                let x0 = CGFloat(seg.start.timeIntervalSince(start) / span) * size.width
                let x1 = CGFloat(seg.end.timeIntervalSince(start) / span) * size.width
                let w = max(x1 - x0, 3)
                let rect = CGRect(x: min(x0, size.width - w), y: 0, width: w, height: size.height)
                ctx.fill(Path(roundedRect: rect, cornerRadius: 2), with: .color(seg.coverage.color))
            }
        }
    }
}
