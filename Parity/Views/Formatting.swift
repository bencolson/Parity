import SwiftUI
import ParityCore

@MainActor
enum Fmt {
    static let time: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .none
        f.timeStyle = .short
        return f
    }()

    static let day: DateFormatter = {
        let f = DateFormatter()
        f.setLocalizedDateFormatFromTemplate("EEE d MMM")
        return f
    }()

    static func range(_ a: Date, _ b: Date) -> String {
        let s = time.string(from: a), e = time.string(from: b)
        return s == e ? s : "\(s)–\(e)"
    }

    static func plural(_ n: Int, _ one: String, _ many: String? = nil) -> String {
        "\(n.formatted()) \(n == 1 ? one : (many ?? one + "s"))"
    }

    /// "14 days behind", "1 hr ahead"
    static func clockOffset(_ seconds: Double) -> String {
        let f = DateComponentsFormatter()
        f.unitsStyle = .full
        f.maximumUnitCount = 2
        f.allowedUnits = [.day, .hour, .minute]
        let mag = f.string(from: abs(seconds)) ?? "\(Int(abs(seconds)))s"
        return seconds > 0 ? "\(mag) behind" : "\(mag) ahead"
    }
}

extension Coverage {
    var color: Color {
        switch self {
        case .verified: return .green
        case .unseen: return Color.secondary.opacity(0.45)
        case .proxy: return .red
        }
    }
}

extension Verdict {
    var title: String {
        switch self {
        case .intact: return "In session"
        case .trashed: return "In Trash"
        case .repair: return "Proxy → rebuild"
        case .missing: return "Never arrived"
        case .anomaly: return "Anomaly"
        case .ignored: return "Other shoots"
        case .unreadable: return "Unreadable"
        }
    }
    var color: Color {
        switch self {
        case .intact: return .green
        case .trashed: return .gray
        case .repair: return .red
        case .missing: return .orange
        case .anomaly, .unreadable: return .purple
        case .ignored: return .secondary
        }
    }
}

struct Chip: View {
    let count: Int
    let title: String
    let color: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(count.formatted()).font(.system(.body, design: .rounded).weight(.semibold)).monospacedDigit()
                .foregroundStyle(count == 0 ? .secondary : color)
            Text(title).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 8).padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 6).fill(.quaternary.opacity(0.5)))
    }
}

struct SectionHeader: View {
    let title: String
    var trailing: String?
    var body: some View {
        HStack {
            Text(title.uppercased()).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            Spacer()
            if let trailing { Text(trailing).font(.caption).foregroundStyle(.secondary) }
        }
    }
}
