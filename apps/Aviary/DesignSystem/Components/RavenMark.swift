import SwiftUI

/// The mark of the app: the iRaven raven, beak to the right (amendment C14). The picture is
/// used as it is, in both appearances.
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
