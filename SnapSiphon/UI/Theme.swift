import SwiftUI

/// Shared visual language: SnapSiphon is "polished and nerdy" — deep charcoal
/// canvas, solid teal/violet accents, and monospaced type for the parts that
/// should feel like a terminal (keys, hashes, throughput). The teal→violet
/// gradient is reserved for ONE thing: the progress rings.
enum Theme {
    static let teal = Color("BrandTeal")   // steel blue (name kept for churn-free refs)
    static let violet = Color("BrandViolet")

    static let canvas = Color(red: 0.043, green: 0.055, blue: 0.078)
    static let surface = Color(red: 0.086, green: 0.098, blue: 0.129)
    static let surfaceHi = Color(red: 0.125, green: 0.141, blue: 0.180)
    static let hairline = Color.white.opacity(0.07)
    static let textPrimary = Color.white.opacity(0.95)
    // Both clear WCAG AA (4.5:1) on every surface, `surfaceHi` included:
    // secondary is at least 6.8:1 and tertiary at least 4.9:1.
    static let textSecondary = Color.white.opacity(0.62)
    static let textTertiary = Color.white.opacity(0.50)
    /// Brand violet is only 3.9:1 on `surfaceHi`: fine for fills, too dark for
    /// text. This lighter shade is for violet text and glyphs.
    static let violetText = Color(red: 0.68, green: 0.58, blue: 0.97)

    /// Rings only — everywhere else uses solid `teal`/`violet`.
    static let brandGradient = LinearGradient(
        colors: [teal, violet],
        startPoint: .topLeading, endPoint: .bottomTrailing)

    /// A font that keeps its exact design size at the default text size and
    /// scales with Dynamic Type. `Font.system(size:)` never scales, so every
    /// view uses one of the three helpers below.
    struct ScalableFont {
        let size: CGFloat
        let weight: Font.Weight
        let design: Font.Design

        /// Follows the growth curve of the nearest system style, so small
        /// captions grow faster than headlines that are already large.
        var textStyle: Font.TextStyle {
            switch size {
            case ..<13: return .caption
            case ..<15: return .footnote
            case ..<20: return .body
            case ..<30: return .title2
            default: return .largeTitle
            }
        }
    }

    static func mono(_ size: CGFloat, weight: Font.Weight = .regular) -> ScalableFont {
        ScalableFont(size: size, weight: weight, design: .monospaced)
    }

    static func rounded(_ size: CGFloat, weight: Font.Weight = .regular) -> ScalableFont {
        ScalableFont(size: size, weight: weight, design: .rounded)
    }

    /// Body copy and SF Symbols, in the standard system design.
    static func text(_ size: CGFloat, weight: Font.Weight = .regular) -> ScalableFont {
        ScalableFont(size: size, weight: weight, design: .default)
    }
}

private struct ScalableFontModifier: ViewModifier {
    @ScaledMetric private var size: CGFloat
    private let font: Theme.ScalableFont

    init(_ font: Theme.ScalableFont) {
        self.font = font
        _size = ScaledMetric(wrappedValue: font.size, relativeTo: font.textStyle)
    }

    func body(content: Content) -> some View {
        content.font(.system(size: size, weight: font.weight, design: font.design))
    }
}

extension View {
    /// Applies a Theme font that follows the user's text size.
    func font(_ font: Theme.ScalableFont) -> some View {
        modifier(ScalableFontModifier(font))
    }
}

// MARK: - Accessibility helpers

/// A row that becomes a column at accessibility text sizes, where its items no
/// longer fit side by side.
struct AdaptiveStack<Content: View>: View {
    var alignment: VerticalAlignment = .center
    var spacing: CGFloat? = nil
    @ViewBuilder var content: Content
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        if typeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: spacing) { content }
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            HStack(alignment: alignment, spacing: spacing) { content }
        }
    }
}

/// Fills the screen as a plain stack would, and scrolls only when large text
/// makes the content taller than the space available.
struct FittingScrollView<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        GeometryReader { geo in
            ScrollView {
                content
                    .frame(maxWidth: .infinity, minHeight: geo.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
    }
}

/// Shows its content at the largest text size that fits along `axis`, from the
/// user's own size down to the default. It never shrinks accessibility sizes,
/// which have their own layouts, or sizes already at or below the default. If
/// nothing fits, it uses the smallest of those sizes, and scrolls if asked to.
struct FittingTextSize<Content: View>: View {
    let axis: Axis.Set
    var scrolls = false
    @ViewBuilder var content: Content
    @Environment(\.dynamicTypeSize) private var typeSize

    private var sizes: [DynamicTypeSize] {
        guard typeSize > .large, !typeSize.isAccessibilitySize else { return [typeSize] }
        return DynamicTypeSize.allCases.filter { $0 >= .large && $0 <= typeSize }.reversed()
    }

    var body: some View {
        ViewThatFits(in: axis) {
            ForEach(sizes, id: \.self) { content.dynamicTypeSize($0) }
            if scrolls, let smallest = sizes.last {
                FittingScrollView { content }.dynamicTypeSize(smallest)
            }
        }
    }
}

extension View {
    /// Speaks a long job's result ("✓ …", "✗ …" or "⚠ …"). The fast-changing
    /// progress text that comes before it is never announced.
    func announcesOutcome(_ status: String?) -> some View {
        onChange(of: status) { _, new in
            guard let new, let mark = new.first, "✓✗⚠".contains(mark) else { return }
            AccessibilityNotification.Announcement(Format.spokenStatus(new)).post()
        }
    }

    /// Enlarges a small icon button's touch target without moving its neighbours.
    func iconTapTarget() -> some View {
        contentShape(Rectangle().inset(by: -8))
    }
}

// MARK: - Reusable surfaces

/// A rounded "card" panel used throughout the app.
struct Card<Content: View>: View {
    var padding: CGFloat = 16
    @ViewBuilder var content: Content

    var body: some View {
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .fill(Theme.surface)
                    .overlay(
                        RoundedRectangle(cornerRadius: 20, style: .continuous)
                            .stroke(Theme.hairline, lineWidth: 1))
            )
    }
}

/// Section header with a small caption above bold rounded title.
struct SectionHeader: View {
    let caption: String
    let title: String
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(caption.uppercased())
                .font(Theme.mono(11, weight: .medium))
                .tracking(1.5)
                .foregroundStyle(Theme.teal)
            Text(title)
                .font(Theme.rounded(22, weight: .bold))
                .foregroundStyle(Theme.textPrimary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title), \(caption)")
        .accessibilityAddTraits(.isHeader)
    }
}

/// The small teal capitals above a card. VoiceOver reads the original words
/// rather than the capitals, and can jump between them as headings.
struct GroupCaption: View {
    let title: String
    init(_ title: String) { self.title = title }

    var body: some View {
        Text(title.uppercased())
            .font(Theme.mono(11, weight: .medium)).tracking(1.5)
            .foregroundStyle(Theme.teal)
            .accessibilityLabel(title)
            .accessibilityAddTraits(.isHeader)
    }
}

/// The result line under a long-running action, coloured by its leading mark.
struct StatusLine: View {
    let status: String
    init(_ status: String) { self.status = status }

    var body: some View {
        Text(status)
            .font(Theme.mono(12))
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .foregroundStyle(status.hasPrefix("✓") ? .green
                             : status.hasPrefix("✗") ? .red : Theme.textSecondary)
            .accessibilityLabel(Format.spokenStatus(status))
    }
}

/// A big gradient call-to-action button.
struct PrimaryButton: View {
    let title: String
    var systemImage: String? = nil
    var enabled: Bool = true
    let action: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if let systemImage, !typeSize.isAccessibilitySize {
                    Image(systemName: systemImage).accessibilityHidden(true)
                }
                Text(title).font(Theme.rounded(17, weight: .semibold))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 15)
            .foregroundStyle(.black)
            .background(Theme.teal)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .opacity(enabled ? 1 : 0.35)
        }
        .disabled(!enabled)
    }
}

/// A secondary (outlined) button.
struct GhostButton: View {
    let title: String
    var systemImage: String? = nil
    var tint: Color = Theme.textPrimary
    let action: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if let systemImage, !typeSize.isAccessibilitySize {
                    Image(systemName: systemImage).accessibilityHidden(true)
                }
                Text(title).font(Theme.rounded(16, weight: .medium))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 13)
            .foregroundStyle(tint)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(Theme.hairline, lineWidth: 1)
                    .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Theme.surfaceHi)))
        }
    }
}

// MARK: - Formatting helpers

enum Format {
    static func bytes(_ count: Int64) -> String {
        let f = ByteCountFormatter()
        f.countStyle = .file
        f.allowsNonnumericFormatting = false   // "0 KB", not "Zero KB"
        return f.string(fromByteCount: count)
    }
    static func bytesPerSecond(_ bps: Double) -> String {
        guard bps > 1 else { return "—" }
        return ByteCountFormatter.string(fromByteCount: Int64(bps), countStyle: .file) + "/s"
    }
    static func count(_ n: Int) -> String {
        NumberFormatter.localizedString(from: NSNumber(value: n), number: .decimal)
    }
    /// "✓ Done" becomes "Success: Done", so VoiceOver doesn't read out the symbol.
    static func spokenStatus(_ status: String) -> String {
        let marks: [(mark: String, spoken: String)] = [("✓", "Success: "), ("✗", "Failed: "), ("⚠", "Warning: ")]
        guard let match = marks.first(where: { status.hasPrefix($0.mark) }) else { return status }
        let rest = status.dropFirst().trimmingCharacters(in: .whitespaces)
        return match.spoken + rest
    }

    /// Full words for VoiceOver: "1 hour, 4 minutes" rather than "1h 4m".
    static func spokenDuration(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "Not available" }
        let f = DateComponentsFormatter()
        f.unitsStyle = .full
        f.allowedUnits = seconds < 60 ? [.second] : [.hour, .minute]
        return f.string(from: seconds) ?? duration(seconds)
    }

    static func percent(_ ratio: Double) -> String {
        String(format: "%.1f%%", ratio * 100)
    }

    /// Compact duration: "45s", "12m", "1h 4m".
    static func duration(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "—" }
        let s = Int(seconds.rounded())
        if s < 60 { return "\(s)s" }
        if s < 3600 { return "\(s / 60)m" }
        let h = s / 3600, m = (s % 3600) / 60
        return m == 0 ? "\(h)h" : "\(h)h \(m)m"
    }

    private static let relativeFormatter: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .abbreviated
        return f
    }()

    static func relative(_ date: Date?, now: Date = Date()) -> String {
        guard let date else { return "never" }
        if now.timeIntervalSince(date) < 5 { return "just now" }
        return relativeFormatter.localizedString(for: date, relativeTo: now)
    }
}
