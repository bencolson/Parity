import SwiftUI
import ParityCore

/// One shoot day: a lane per camera body. Green = checked against a card, grey = no card seen yet,
/// red = Capture One only has a proxy.
struct DayTimelineView: View {
    let day: DayTimeline

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(Fmt.day.string(from: day.day)).font(.subheadline.weight(.semibold))
                Text(Fmt.plural(day.frames, "frame")).font(.caption).foregroundStyle(.secondary)
                Spacer()
                if day.proxies > 0 {
                    Label(Fmt.plural(day.proxies, "proxy", "proxies"), systemImage: "exclamationmark.triangle.fill")
                        .font(.caption).foregroundStyle(.red)
                } else if day.unseen == 0 {
                    Label("All cards seen", systemImage: "checkmark.circle.fill").font(.caption).foregroundStyle(.green)
                }
            }
            ForEach(day.lanes) { lane in
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text(lane.label).font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        if lane.unseen > 0 {
                            Text("\(lane.unseen.formatted()) not on a scanned card").font(.caption2).foregroundStyle(.tertiary)
                        }
                    }
                    LaneBar(lane: lane, start: day.start, end: day.end)
                        .frame(height: 12)
                        .help(laneHelp(lane))
                }
            }
            HStack {
                Text(Fmt.time.string(from: day.start))
                Spacer()
                Text(Fmt.time.string(from: day.end))
            }
            .font(.caption2).foregroundStyle(.tertiary)
        }
    }

    private func laneHelp(_ lane: BodyLane) -> String {
        lane.segments.filter { $0.coverage != .verified }.map {
            "\(Fmt.range($0.start, $0.end)): \($0.coverage == .proxy ? "proxy" : "no card seen") (\($0.frames))"
        }.joined(separator: "\n")
    }
}

struct LaneBar: View {
    let lane: BodyLane
    let start: Date
    let end: Date

    var body: some View {
        Canvas { ctx, size in
            ctx.fill(Path(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: 3),
                     with: .color(.secondary.opacity(0.1)))
            let span = max(end.timeIntervalSince(start), 60)
            // Draw proxies last so they are never hidden.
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
