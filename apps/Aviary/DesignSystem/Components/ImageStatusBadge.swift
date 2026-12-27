import SwiftUI

enum ImageStatusText {
    /// "Ready · v4": the status word and the version, when there is one.
    static func label(_ status: ImageStatus, version: String?) -> String {
        guard let version else { return status.rawValue }
        return "\(status.rawValue) · \(version)"
    }

    /// "3 in use", shown at the right when the image is used.
    static func countText(_ count: Int) -> String { "\(count) in use" }

    /// The icon beside the word.
    static func symbol(_ status: ImageStatus) -> String {
        switch status {
        case .ready: Tokens.Icons.State.done.symbol
        case .building: "hammer"
        case .outdated: "clock.arrow.circlepath"
        case .buildFailed: Tokens.Icons.State.failed.symbol
        case .missing: "questionmark.circle"
        case .inUse: Tokens.Icons.State.running.symbol
        }
    }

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

/// The state of an image: an icon, the word and the version ("v4") on a flat tint; a ring for
/// the share while it is built; the count of runs that use it at the right. Ready is
/// neutral, Outdated relaxed, Build failed and Missing degraded.
public struct ImageStatusBadge: View {
    let status: ImageStatus
    let version: String?
    /// 0 to 1 while building; nil when the share is not known.
    let progress: Double?
    let inUse: Int?

    public init(
        _ status: ImageStatus, version: String? = nil, progress: Double? = nil,
        inUse: Int? = nil
    ) {
        self.status = status
        self.version = version
        self.progress = progress
        self.inUse = inUse
    }

    private var sign: StateSign {
        if status.showsProgressRing, let progress { return .progress(progress) }
        return .symbol(ImageStatusText.symbol(status))
    }

    public var body: some View {
        HStack(spacing: Tokens.Spacing.s) {
            StatePill(
                word: ImageStatusText.label(status, version: version), sign: sign,
                tone: Color.av.tone(status.tone)
            )
            .fixedSize()
            if let inUse {
                Spacer(minLength: Tokens.Spacing.s)
                Text(ImageStatusText.countText(inUse))
                    .avTextStyle("caption")
                    .foregroundStyle(Color.av.textSecondary)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            ImageStatusText.spoken(status, version: version, progress: progress, inUse: inUse))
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
