import SwiftUI

enum ImageStatusText {
    /// "Ready · v4": the status word and the version, when there is one.
    static func label(_ status: ImageStatus, version: String?) -> String {
        guard let version else { return status.rawValue }
        return "\(status.rawValue) · \(version)"
    }

    /// "3 in use", shown at the right when the image is used.
    static func countText(_ count: Int) -> String { "\(count) in use" }

    static func spoken(
        _ status: ImageStatus, version: String?, progress: Double?, inUse: Int?
    ) -> String {
        var parts = ["Image \(status.rawValue.lowercased())"]
        if let version { parts.append("version \(version.drop(while: { $0 == "v" }))") }
        if status.showsProgressRing, let progress {
            parts.append("\(Int((progress * 100).rounded())) percent")
        }
        if let inUse { parts.append(countText(inUse)) }
        return parts.joined(separator: ", ")
    }
}

/// Status word, version ("v4") and, while building, a progress ring; the In use count at
/// the right (4.6). Ready is neutral, Outdated relaxed, Build failed and Missing degraded
/// (4.3).
public struct ImageStatusBadge: View {
    let status: ImageStatus
    let version: String?
    /// 0 to 1 while building; nil shows an indeterminate spinner.
    let progress: Double?
    let inUse: Int?

    // Spec is silent: size and stroke of the progress ring.
    private let ringSize = 12.0
    private let ringStroke = 2.0

    public init(
        _ status: ImageStatus, version: String? = nil, progress: Double? = nil,
        inUse: Int? = nil
    ) {
        self.status = status
        self.version = version
        self.progress = progress
        self.inUse = inUse
    }

    public var body: some View {
        let tone = Color.av.tone(status.tone)
        HStack(spacing: Tokens.Spacing.s) {
            HStack(spacing: Tokens.Spacing.xs + ComponentMetrics.tightPadding) {
                if status.showsProgressRing { ring(tone) }
                Text(ImageStatusText.label(status, version: version))
                    .font(Font.av(Tokens.textStyle("caption")))
                    .foregroundStyle(tone)
            }
            .padding(.horizontal, Tokens.Spacing.s)
            .padding(.vertical, Tokens.Spacing.xs)
            .background(
                tone.opacity(ComponentMetrics.tintOpacity),
                in: RoundedRectangle(cornerRadius: Tokens.Radius.badge))
            if let inUse {
                Spacer(minLength: Tokens.Spacing.s)
                Text(ImageStatusText.countText(inUse))
                    .font(Font.av(Tokens.textStyle("caption")))
                    .foregroundStyle(Color.av.textSecondary)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            ImageStatusText.spoken(status, version: version, progress: progress, inUse: inUse))
    }

    @ViewBuilder private func ring(_ color: Color) -> some View {
        if let progress {
            ZStack {
                Circle().stroke(
                    color.opacity(ComponentMetrics.tintOpacity * 2), lineWidth: ringStroke)
                Circle().trim(from: 0, to: min(max(progress, 0), 1))
                    .stroke(color, style: StrokeStyle(lineWidth: ringStroke, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
            .frame(width: ringSize, height: ringSize)
        } else {
            ProgressView().controlSize(.mini)
        }
    }
}

#Preview("ImageStatusBadge · Dark") {
    PreviewPanel(scheme: .dark) { ImageStatusBadgeGallery() }
}

#Preview("ImageStatusBadge · Light") {
    PreviewPanel(scheme: .light) { ImageStatusBadgeGallery() }
}

private struct ImageStatusBadgeGallery: View {
    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            ImageStatusBadge(.ready, version: "v4", inUse: 2)
            ImageStatusBadge(.building, version: "v5", progress: 0.4)
            ImageStatusBadge(.outdated, version: "v3")
            ImageStatusBadge(.buildFailed)
            ImageStatusBadge(.missing)
            ImageStatusBadge(.inUse, version: "v4", inUse: 3)
        }
        .frame(maxWidth: 300)
    }
}
