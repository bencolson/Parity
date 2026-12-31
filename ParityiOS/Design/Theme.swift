import ParityCompanionProtocol
import SwiftUI

// The look of paritycapture.com: pure black, Inter Tight, uppercase mono labels, pill buttons and
// hairline rules. Status uses the same green / orange / red as the Mac's menu, so the two read alike.

enum Theme {
    static let background = Color.black
    static let surface = Color(white: 0x0e / 255)
    static let surface2 = Color(white: 0x18 / 255)
    static let line = Color(white: 0x26 / 255)
    static let text = Color(white: 0xf2 / 255)
    static let textDim = Color(white: 0x8c / 255)
    static let textFaint = Color(white: 0x5e / 255)

    static let ok = Color(red: 0.19, green: 0.82, blue: 0.35)
    static let warning = Color(red: 1.0, green: 0.62, blue: 0.04)
    static let problem = Color(red: 1.0, green: 0.27, blue: 0.23)
    static let info = Color(red: 0.04, green: 0.52, blue: 1.0)

    static let gutter: CGFloat = 20
    static let cardRadius: CGFloat = 14

    static func color(_ tone: CompanionTone) -> Color {
        switch tone {
        case .ok: ok
        case .warning: warning
        case .problem: problem
        case .info: info
        case .neutral: textDim
        }
    }

    static func symbol(_ tone: CompanionTone) -> String {
        switch tone {
        case .ok: "checkmark.circle.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .problem: "xmark.octagon.fill"
        case .info: "arrow.triangle.2.circlepath"
        case .neutral: "circle"
        }
    }
}

extension Font {
    /// Inter Tight, the site's typeface. It's a variable font, so every weight comes from one file.
    static func inter(_ size: CGFloat, _ weight: Font.Weight = .regular, relativeTo style: Font.TextStyle = .body) -> Font {
        .custom("Inter Tight", size: size, relativeTo: style).weight(weight)
    }

    /// The site's `.mono` readouts.
    static func readout(_ size: CGFloat = 11) -> Font {
        .system(size: size, weight: .regular, design: .monospaced)
    }
}

// MARK: - Text styles

/// "01 · BACKUPS": the numbered section label from the site.
struct Eyebrow: View {
    var index: Int?
    var title: String
    var trailing: String?

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(index.map { String(format: "%02d · ", $0) + title } ?? title)
            Spacer(minLength: 8)
            if let trailing { Text(trailing) }
        }
        .font(.readout())
        .textCase(.uppercase)
        .tracking(0.6)
        .foregroundStyle(Theme.textFaint)
        .monospacedDigit()
    }
}

/// A mono, uppercase, faint line of facts: "1 SESSION · 1,482 FRAMES · UPDATED 05:31".
struct Readout: View {
    var parts: [String]

    var body: some View {
        Text(parts.joined(separator: " · "))
            .font(.readout())
            .textCase(.uppercase)
            .tracking(0.5)
            .foregroundStyle(Theme.textFaint)
            .monospacedDigit()
    }
}

// MARK: - Containers

/// A site section: hairline rule on top, eyebrow, then content.
struct SectionBlock<Content: View>: View {
    var index: Int?
    var title: String
    var trailing: String?
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Rectangle().fill(Theme.line).frame(height: 1)
            Eyebrow(index: index, title: title, trailing: trailing)
            content
        }
    }
}

/// The rounded group the Mac's menu draws around cards and backups.
struct Panel<Content: View>: View {
    var padding: CGFloat = 14
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) { content }
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous).strokeBorder(Theme.line))
    }
}

struct Hairline: View {
    var body: some View { Rectangle().fill(Theme.line).frame(height: 1) }
}

// MARK: - Buttons

/// The site's `.pill`: a capsule with a hairline border, or solid white when `primary`.
struct PillButtonStyle: ButtonStyle {
    var primary = false
    var compact = false
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.inter(compact ? 14 : 15, .medium))
            .lineLimit(1)
            .padding(.horizontal, compact ? 14 : 20)
            .frame(minHeight: compact ? 36 : 44)
            .foregroundStyle(primary ? Theme.background : Theme.text)
            .background(
                Capsule().fill(primary ? Theme.text : (configuration.isPressed ? Theme.surface2 : .clear))
            )
            .overlay(Capsule().strokeBorder(primary ? Theme.text : Theme.line))
            .opacity(isEnabled ? 1 : 0.35)
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(.easeOut(duration: 0.2), value: configuration.isPressed)
            .contentShape(Capsule())
    }
}

extension ButtonStyle where Self == PillButtonStyle {
    static var pill: PillButtonStyle { PillButtonStyle() }
    static var primaryPill: PillButtonStyle { PillButtonStyle(primary: true) }
    static var compactPill: PillButtonStyle { PillButtonStyle(compact: true) }
}

/// The Parity mark from the menu bar, with the wordmark beside it.
struct Wordmark: View {
    var subtitle: String?

    var body: some View {
        HStack(spacing: 9) {
            Image("ParityMark")
                .resizable()
                .renderingMode(.template)
                .frame(width: 20, height: 20)
                .foregroundStyle(Theme.text)
                .accessibilityHidden(true)
            Text("Parity").font(.inter(15, .medium)).foregroundStyle(Theme.text)
            if let subtitle {
                Text(subtitle).font(.inter(15)).foregroundStyle(Theme.textDim).lineLimit(1)
            }
        }
    }
}

/// A thin bar made of coloured runs, like the Mac's timeline.
struct SegmentBar: View {
    var segments: [(value: Int, color: Color)]
    var height: CGFloat = 6

    var body: some View {
        GeometryReader { geo in
            let total = max(1, segments.reduce(0) { $0 + $1.value })
            HStack(spacing: 2) {
                ForEach(Array(segments.enumerated()), id: \.offset) { _, s in
                    if s.value > 0 {
                        Capsule()
                            .fill(s.color)
                            .frame(width: max(height, (geo.size.width - CGFloat(segments.count - 1) * 2) * CGFloat(s.value) / CGFloat(total)))
                    }
                }
            }
        }
        .frame(height: height)
    }
}

/// Widths for iPad. An iPad mini is 744 points wide in portrait and 1133 in landscape.
enum Layout {
    /// The widest a single column of text and panels gets before it's hard to read.
    static let readableWidth: CGFloat = 640
    /// Screen width from which the status screen splits into two columns.
    static let twoColumnWidth: CGFloat = 960
}

extension View {
    func screenBackground() -> some View {
        background(Theme.background.ignoresSafeArea())
    }

    /// Caps the width and centres the content, so it doesn't stretch across an iPad.
    func readableWidth(_ width: CGFloat = Layout.readableWidth) -> some View {
        frame(maxWidth: width, alignment: .leading)
            .frame(maxWidth: .infinity)
    }
}
