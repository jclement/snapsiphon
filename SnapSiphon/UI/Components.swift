import SwiftUI

/// A compact gauge: icon + big value + small caption, in a pill. Used in rows
/// on the dashboard to nerd out on live metrics.
struct GaugePill: View {
    let systemImage: String
    let value: String
    let caption: String
    var accent: Color = Theme.teal
    /// What VoiceOver says when the visible text is abbreviated ("eta", "4m").
    var spokenCaption: String? = nil
    var spokenValue: String? = nil
    /// Symbols differ in height, so a shared one keeps a row's text level.
    @ScaledMetric(relativeTo: .footnote) private var iconHeight: CGFloat = 18

    var body: some View {
        VStack(spacing: 4) {
            Image(systemName: systemImage)
                .font(Theme.text(13, weight: .semibold))
                .foregroundStyle(accent)
                .frame(height: iconHeight)
            Text(value)
                .font(Theme.mono(15, weight: .bold))
                .foregroundStyle(Theme.textPrimary)
                .minimumScaleFactor(0.5).lineLimit(1)
            Text(caption.uppercased())
                .font(Theme.mono(8, weight: .medium)).tracking(0.8)
                .foregroundStyle(Theme.textSecondary)
                .minimumScaleFactor(0.7).lineLimit(1)
        }
        .padding(.vertical, 11)
        // Fills its row (see `gaugeTiles`), because a shrunken value is
        // shorter than its neighbours.
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Theme.surface))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Theme.hairline, lineWidth: 1))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spokenCaption ?? caption)
        .accessibilityValue(spokenValue ?? (value == "—" ? "Not available" : value))
        // VoiceOver reads the current value when asked instead of on every tick.
        .accessibilityAddTraits(.updatesFrequently)
    }
}

/// The five kinds of stored content, with ONE color definition shared by the
/// donut segments, the legend, and the upload lanes — they can never drift.
enum MediaKind: String, CaseIterable, Identifiable {
    case photo, hiddenPhoto, clip, video, hiddenVideo
    var id: String { rawValue }

    var label: String {
        switch self {
        case .photo: return "Photos"
        case .hiddenPhoto: return "Hidden photos"
        case .clip: return "Live clips"
        case .video: return "Videos"
        case .hiddenVideo: return "Hidden videos"
        }
    }

    var color: Color {
        switch self {
        case .photo: return Theme.teal
        case .hiddenPhoto: return Theme.teal.opacity(0.38)
        case .clip: return Color.cyan.opacity(0.85)
        case .video: return Theme.violet
        case .hiddenVideo: return Theme.violet.opacity(0.38)
        }
    }

    var isVideo: Bool { self == .video || self == .hiddenVideo || self == .clip }

    static func of(record: AssetRecord) -> MediaKind {
        if AssetRecord.isLiveMotion(record.localIdentifier) { return .clip }
        switch record.mediaType {
        case .video: return record.hidden ? .hiddenVideo : .video
        default: return record.hidden ? .hiddenPhoto : .photo
        }
    }
}

/// The dashboard hero. Two concentric layers:
/// - **Outer ring:** overall file-count progress (uploaded / total files).
/// - **Inner donut:** stored bytes segmented by kind — photos, Live Photo
///   clips, videos, with fainter shades for their Hidden-album portions.
///   Squared (butt-capped) segment ends with thin gaps, pie-instrument style.
/// Centre shows the overall backed-up percentage.
struct MediaBackupRing: View {
    /// One donut wedge. Fainter colors = hidden portions.
    struct Segment: Identifiable {
        let kind: MediaKind
        let bytes: Int64
        let count: Int
        var id: String { kind.id }
        var label: String { kind.label }
        var color: Color { kind.color }
    }

    let fileProgress: Double     // 0…1, outer ring
    let segments: [Segment]
    let centerTitle: String

    var outerWidth: CGFloat = 12
    var innerWidth: CGFloat = 20

    /// Canonical segments shared with the dashboard legend.
    static func build(_ s: BackupIndex.StoredSegments) -> [Segment] {
        [
            Segment(kind: .photo, bytes: s.photoBytes, count: s.photoCount),
            Segment(kind: .hiddenPhoto, bytes: s.hiddenPhotoBytes, count: s.hiddenPhotoCount),
            Segment(kind: .clip, bytes: s.clipBytes, count: s.clipCount),
            Segment(kind: .video, bytes: s.videoBytes, count: s.videoCount),
            Segment(kind: .hiddenVideo, bytes: s.hiddenVideoBytes, count: s.hiddenVideoCount),
        ].filter { $0.bytes > 0 || $0.count > 0 }
    }

    var body: some View {
        GeometryReader { geo in
            let side = min(geo.size.width, geo.size.height)
            let rOuter = (side - outerWidth) / 2
            let rInner = rOuter - outerWidth / 2 - 11 - innerWidth / 2
            let center = CGPoint(x: geo.size.width / 2, y: geo.size.height / 2)
            // Widest the label can be without touching the donut, at any text size.
            let labelWidth = max(0, (rInner - innerWidth / 2) * 2 * 0.78)
            ZStack {
                Canvas { ctx, _ in
                    drawInner(ctx, center: center, radius: rInner)
                    drawOuter(ctx, center: center, radius: rOuter)
                }
                VStack(spacing: 1) {
                    Text(centerTitle)
                        .font(Theme.rounded(42, weight: .bold))
                        .foregroundStyle(Theme.textPrimary)
                        .contentTransition(.numericText())
                    Text("BACKED UP")
                        .font(Theme.mono(10, weight: .medium)).tracking(1.5)
                        .foregroundStyle(Theme.textSecondary)
                }
                .lineLimit(1)
                .minimumScaleFactor(0.3)
                .frame(maxWidth: labelWidth, maxHeight: labelWidth)
                // Centred on the same point as the rings, which the Canvas draws itself.
                .position(center)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Backup progress")
        .accessibilityValue("\(centerTitle) backed up")
        .accessibilityAddTraits(.updatesFrequently)
    }

    private let top = -Double.pi / 2

    /// Inner donut: squared-off segments sized by stored bytes per kind, with
    /// a thin gap between neighbours. Hidden portions render fainter.
    private func drawInner(_ ctx: GraphicsContext, center: CGPoint, radius: CGFloat) {
        let live = segments.filter { $0.bytes > 0 }
        let total = live.reduce(Int64(0)) { $0 + $1.bytes }
        guard total > 0 else {
            arc(ctx, center, radius, from: top, to: top + 2 * .pi, .color(Theme.surfaceHi), innerWidth, cap: .butt)
            return
        }
        let gap = live.count > 1 ? 0.045 : 0.0
        let available = 2 * .pi - gap * Double(live.count)
        var cursor = top
        for segment in live {
            let sweep = available * Double(segment.bytes) / Double(total)
            arc(ctx, center, radius, from: cursor, to: cursor + sweep,
                .color(segment.color), innerWidth, cap: .butt)
            cursor += sweep + gap
        }
    }

    /// Outer ring: file-count progress over a faint track.
    private func drawOuter(_ ctx: GraphicsContext, center: CGPoint, radius: CGFloat) {
        arc(ctx, center, radius, from: top, to: top + 2 * .pi, .color(Theme.surfaceHi), outerWidth)
        let p = max(0, min(fileProgress, 1))
        guard p > 0 else { return }
        let shading = GraphicsContext.Shading.linearGradient(
            Gradient(colors: [Theme.teal, Theme.violet]),
            startPoint: CGPoint(x: center.x - radius, y: center.y - radius),
            endPoint: CGPoint(x: center.x + radius, y: center.y + radius))
        arc(ctx, center, radius, from: top, to: top + 2 * .pi * p, shading, outerWidth)
    }

    private func arc(_ ctx: GraphicsContext, _ center: CGPoint, _ radius: CGFloat,
                     from: Double, to: Double, _ shading: GraphicsContext.Shading, _ width: CGFloat,
                     cap: CGLineCap = .round) {
        var path = Path()
        path.addArc(center: center, radius: radius,
                    startAngle: .radians(from), endAngle: .radians(to), clockwise: false)
        ctx.stroke(path, with: shading, style: StrokeStyle(lineWidth: width, lineCap: cap))
    }
}

/// A dense one-line upload row: phase icon, filename (left), size (right), with
/// the row background itself filling left-to-right as the upload progresses.
/// The leading glyph tells you what the lane is doing right now — pulling from
/// iCloud, encrypting, or on the wire.
struct UploadRow: View {
    let filename: String
    let byteSize: Int64
    let progress: Double
    let kind: MediaKind          // lane color = donut segment color
    var phase: AssetProcessor.Phase = .uploading
    /// A lane waiting for its next file: there is nothing to report but that.
    var isIdle = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize

    private var spokenPhase: String {
        switch phase {
        case .exporting: return "Getting from Photos"
        case .encrypting: return "Encrypting"
        case .uploading: return "Uploading"
        }
    }

    private var spokenValue: String {
        let percent = Int((max(0, min(progress, 1)) * 100).rounded())
        let size = byteSize > 0 ? ", \(Format.bytes(byteSize))" : ""
        return "\(spokenPhase), \(percent) percent\(size)"
    }

    private var phaseIcon: (name: String, color: Color) {
        switch phase {
        case .exporting: return ("icloud.and.arrow.down", .cyan)
        case .encrypting: return ("lock.fill", .orange)
        case .uploading:
            let name = kind == .clip ? "livephoto.play" : (kind.isVideo ? "video.fill" : "photo.fill")
            return (name, kind.color)
        }
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: phaseIcon.name)
                .font(Theme.text(11))
                .foregroundStyle(phaseIcon.color)
                .frame(minWidth: 15)
                .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
            AdaptiveStack(spacing: typeSize.isAccessibilitySize ? 2 : 8) {
                Text(filename)
                    .font(Theme.mono(12)).foregroundStyle(Theme.textPrimary)
                    .lineLimit(1).truncationMode(.middle)
                    .minimumScaleFactor(typeSize.isAccessibilitySize ? 0.6 : 1)
                if !typeSize.isAccessibilitySize { Spacer(minLength: 6) }
                Text(byteSize > 0 ? Format.bytes(byteSize) : "—")
                    .font(Theme.mono(11)).foregroundStyle(Theme.textSecondary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 4)
        .frame(minHeight: 32)
        .background(alignment: .leading) {
            GeometryReader { geo in
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(kind.color.opacity(0.30))
                    .frame(width: max(6, geo.size.width * max(0, min(progress, 1))))
                    .animation(reduceMotion ? nil : .linear(duration: 0.25), value: progress)
            }
        }
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Theme.surfaceHi))
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).stroke(Theme.hairline, lineWidth: 1))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(isIdle ? "Idle upload lane" : filename)
        .accessibilityValue(isIdle ? "" : spokenValue)
        .accessibilityAddTraits(.updatesFrequently)
    }
}

/// A labelled slider row used across settings.
struct SliderRow: View {
    let title: String
    let subtitle: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    var step: Double = 1
    /// Spoken value for symbols and abbreviations ("∞", "30d"). Defaults to `valueLabel`.
    var spokenValue: ((Double) -> String)? = nil
    let valueLabel: (Double) -> String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            AdaptiveStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(Theme.rounded(16, weight: .medium)).foregroundStyle(Theme.textPrimary)
                    Text(subtitle).font(Theme.text(12)).foregroundStyle(Theme.textSecondary)
                }
                Spacer()
                Text(valueLabel(value))
                    .font(Theme.mono(14, weight: .semibold))
                    .foregroundStyle(Theme.teal)
            }
            .accessibilityHidden(true)   // the slider itself carries all of this
            Slider(value: $value, in: range, step: step)
                .tint(Theme.teal)
                .accessibilityLabel(title)
                .accessibilityValue((spokenValue ?? valueLabel)(value))
                .accessibilityHint(subtitle)
        }
    }
}

/// A toggle row with title + explanation.
struct ToggleRow: View {
    let title: String
    let subtitle: String
    @Binding var isOn: Bool
    var body: some View {
        Toggle(isOn: $isOn) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(Theme.rounded(16, weight: .medium)).foregroundStyle(Theme.textPrimary)
                Text(subtitle).font(Theme.text(12)).foregroundStyle(Theme.textSecondary)
            }
        }
        .tint(Theme.teal)
        .accessibilityLabel(title)
        .accessibilityHint(subtitle)
    }
}

/// A pill badge (status chips).
struct Pill: View {
    let text: String
    var color: Color = Theme.teal
    var filled: Bool = false
    var body: some View {
        Text(text)
            .font(Theme.mono(11, weight: .semibold))
            .padding(.horizontal, 10).padding(.vertical, 5)
            .foregroundStyle(filled ? .black : color)
            .background(
                Capsule().fill(filled ? AnyShapeStyle(color) : AnyShapeStyle(color.opacity(0.15))))
    }
}

/// A labelled text field styled for the app.
struct FieldRow: View {
    let label: String
    var placeholder: String = ""
    @Binding var text: String
    var mono: Bool = false
    var secure: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label.uppercased())
                .font(Theme.mono(10, weight: .medium)).tracking(1)
                .foregroundStyle(Theme.textSecondary)
                .accessibilityHidden(true)   // the field below is labelled with it
            Group {
                if secure {
                    SecureField(placeholder, text: $text)
                } else {
                    TextField(placeholder, text: $text)
                }
            }
            .font(mono ? Theme.mono(14) : Theme.text(15))
            .foregroundStyle(Theme.textPrimary)
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            .accessibilityLabel(label)
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 12).fill(Theme.surfaceHi))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.hairline, lineWidth: 1))
        }
    }
}

/// A link to a setup screen, showing whether it's done. Problems inside that
/// screen appear here as `warning`.
struct SetupRow: View {
    let icon: String
    let title: String
    var subtitle: String? = nil
    let ok: Bool
    var warning: String? = nil
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        Card {
            if typeSize.isAccessibilitySize {
                // Icons above the text, so words get the full width and don't
                // break in the middle.
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 14) { leadingIcon; Spacer(); statusIcon; chevron }
                    labels
                }
            } else {
                HStack(spacing: 14) { leadingIcon; labels; Spacer(); statusIcon; chevron }
            }
        }
    }

    private var leadingIcon: some View {
        Image(systemName: icon).font(Theme.text(18)).foregroundStyle(Theme.teal)
            .frame(minWidth: 28)
            .accessibilityHidden(true)
    }

    private var labels: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(Theme.rounded(16, weight: .semibold)).foregroundStyle(Theme.textPrimary)
            if let subtitle {
                Text(subtitle).font(Theme.text(13)).foregroundStyle(Theme.textSecondary)
                    .lineLimit(typeSize.isAccessibilitySize ? nil : 1)
            }
            if let warning {
                Text(warning).font(Theme.text(12)).foregroundStyle(.orange)
            }
        }
        .multilineTextAlignment(.leading)
    }

    private var statusIcon: some View {
        Image(systemName: warning != nil ? "exclamationmark.triangle.fill"
                                         : ok ? "checkmark.circle.fill" : "circle.dashed")
            .foregroundStyle(warning != nil ? .orange : ok ? .green : Theme.textTertiary)
            .accessibilityLabel(warning != nil ? "Needs attention" : ok ? "Set up" : "Not set up")
    }

    private var chevron: some View {
        Image(systemName: "chevron.right").font(Theme.text(13)).foregroundStyle(Theme.textTertiary)
            .accessibilityHidden(true)
    }
}
