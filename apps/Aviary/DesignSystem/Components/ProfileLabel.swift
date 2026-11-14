import SwiftUI

/// "Strict", "Open network", "Direct", "Full access" or "Custom", as plain text before the
/// posture strip; never coloured green (4.6, UX-8).
public struct ProfileLabel: View {
    let profile: ProfileName

    public init(_ profile: ProfileName) { self.profile = profile }

    /// The name for four dimensions: a profile name only while all four match, else Custom.
    public init(dimensions: ProfileDimensions) {
        self.profile = ProfileName.matching(dimensions)
    }

    public var body: some View {
        Text(ComponentText.profileText(profile))
            .font(Font.av(Tokens.textStyle("bodyStrong")))
            .foregroundStyle(Color.av.textPrimary)
            .accessibilityLabel(ComponentText.profileSpoken(profile))
    }
}

#Preview("ProfileLabel · Dark") {
    PreviewPanel(scheme: .dark) { ProfileLabelGallery() }
}

#Preview("ProfileLabel · Light") {
    PreviewPanel(scheme: .light) { ProfileLabelGallery() }
}

private struct ProfileLabelGallery: View {
    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            ForEach(ProfileName.allCases, id: \.self) { ProfileLabel($0) }
        }
    }
}
