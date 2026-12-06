import SwiftUI

/// The mark of the app: the iRaven raven, beak to the right (amendment C14). The picture is
/// used as it is, in both appearances. The asset is one 512 px image of a single scale (C64),
/// so every size the app shows (16 pt in the sidebar to 64 pt in Setup) is drawn down from it,
/// never scaled up, on a 1x and a 2x screen alike.
/// Its strokes are drawn about twice as thick as the brand file's (owner's request, 6 December
/// 2026: the thin lines looked faint at 24 and 32 pt in the sidebar); the colours are the brand's.
public struct RavenMark: View {
    public init() {}

    public var body: some View {
        Image("RavenMark", bundle: .module)
            .resizable()
            .interpolation(.high)
            .aspectRatio(contentMode: .fit)
            .accessibilityHidden(true)
    }
}
