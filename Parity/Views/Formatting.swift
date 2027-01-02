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

    static let seconds: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .none
        f.timeStyle = .medium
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

    /// "just now", "5 min ago", "2 hr ago"
    static func relative(_ date: Date) -> String {
        if Date().timeIntervalSince(date) < 60 { return "just now" }
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .abbreviated
        return f.localizedString(for: date, relativeTo: Date())
    }

    static func plural(_ n: Int, _ one: String, _ many: String? = nil) -> String {
        "\(n.formatted()) \(n == 1 ? one : (many ?? one + "s"))"
    }

    static let byteCount: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.countStyle = .file
        return f
    }()

    static func bytes(_ n: UInt64) -> String {
        byteCount.string(fromByteCount: Int64(min(n, UInt64(Int64.max))))
    }

    static func speed(_ bytesPerSecond: Double) -> String {
        let clamped = max(0, bytesPerSecond)
        return "\(bytes(UInt64(clamped)))/s"
    }

    static func eta(_ seconds: Double) -> String {
        let s = Int(seconds.rounded())
        if s < 60 { return "\(max(1, s))s left" }
        let m = s / 60
        let rem = s % 60
        if m < 60 { return rem == 0 ? "\(m)m left" : "\(m)m \(rem)s left" }
        let h = m / 60
        return "\(h)h \(m % 60)m left"
    }

    /// e.g. "14 days behind", "1 hour ahead"
    static func clockOffset(_ seconds: Double) -> String {
        let f = DateComponentsFormatter()
        f.unitsStyle = .full
        f.maximumUnitCount = 2
        f.allowedUnits = [.day, .hour, .minute]
        let mag = f.string(from: abs(seconds)) ?? "\(Int(abs(seconds)))s"
        return seconds > 0 ? "\(mag) behind" : "\(mag) ahead"
    }
}

/// Shared `gift` SF Symbol for client drives: muted outline when inactive, pink multicolor gradient when active.
struct ClientDriveGiftIcon: View {
    var active: Bool
    var disabled: Bool = false

    private static let ribbonGradient = LinearGradient(
        colors: [
            Color(red: 1.0, green: 0.62, blue: 0.84),
            Color(red: 1.0, green: 0.28, blue: 0.62),
        ],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )

    private static let boxGradient = LinearGradient(
        colors: [
            Color(red: 0.98, green: 0.24, blue: 0.58),
            Color(red: 0.78, green: 0.14, blue: 0.52),
        ],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )

    var body: some View {
        if active {
            Image(systemName: "gift.fill")
                .symbolRenderingMode(.palette)
                .foregroundStyle(Self.ribbonGradient, Self.boxGradient)
        } else {
            Image(systemName: "gift")
                .foregroundStyle(disabled ? Color.secondary.opacity(0.35) : Color.secondary)
        }
    }
}

extension BackupFrameState {
    var color: Color {
        switch self {
        case .checksumVerified: return .green
        case .copied: return Color.secondary.opacity(0.35)
        case .notOnEveryDrive: return .yellow
        case .notCopied: return .orange
        case .problem: return .red
        }
    }
}

extension Coverage {
    var color: Color {
        switch self {
        case .verified: return .green
        case .waived: return .orange.opacity(0.6)
        case .exempt, .unseen: return Color.secondary.opacity(0.35)
        case .proxy: return .red
        }
    }
}

extension Verdict {
    var title: String {
        switch self {
        case .intact: return "In Session"
        case .trashed: return "In Trash"
        case .repair: return "Incomplete"
        case .missing: return "Missing"
        case .anomaly: return "Anomaly"
        case .ignored: return "Other Shoots"
        case .unreadable: return "Unreadable"
        }
    }

    var color: Color {
        switch self {
        case .intact: return .secondary
        case .trashed: return .secondary
        case .repair: return .red
        case .missing: return .orange
        case .anomaly, .unreadable: return .orange
        case .ignored: return .secondary
        }
    }
}

struct SectionHeader: View {
    let title: String
    var trailing: String?

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            Spacer()
            if let trailing {
                Text(trailing)
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .monospacedDigit()
            }
        }
    }
}

extension View {
    /// Subtle grouped inset container matching native macOS popover cards.
    func popoverGroup(padding: CGFloat = 10) -> some View {
        self
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(.quaternary.opacity(0.35))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(.separator.opacity(0.45), lineWidth: 0.5)
            )
    }
}

/// Native macOS menu-bar popover footer row with hover highlight and optional shortcut label.
struct MenuFooterRow: View {
    let title: String
    var shortcut: String?
    /// Shows a spinner in place of the shortcut while the action runs.
    var isWorking = false
    /// Shows a tick in place of the shortcut once the action has finished.
    var isDone = false
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack {
                Text(title)
                Spacer()
                if isWorking {
                    ProgressView()
                        .controlSize(.small)
                        .scaleEffect(0.7)
                        .frame(height: 12)
                } else if isDone {
                    Image(systemName: "checkmark")
                        .foregroundStyle(.green)
                } else if let shortcut {
                    Text(shortcut)
                        .foregroundStyle(.secondary)
                }
            }
            .font(.callout)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(isHovered && isEnabled ? Color.primary.opacity(0.08) : .clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}

#if DEBUG
#Preview("Section header and footer rows") {
    VStack(alignment: .leading, spacing: 8) {
        SectionHeader(title: "Backups", trailing: "2 drives")
        MenuFooterRow(title: "Copy Wrap Report", shortcut: "⇧⌘C") {}
        MenuFooterRow(title: "Preparing Wrap Report…", isWorking: true) {}
        MenuFooterRow(title: "Wrap Report Copied", isDone: true) {}
    }
    .frame(width: 320)
    .padding()
}
#endif
