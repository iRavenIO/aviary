import SwiftUI

/// The agent's name on a capsule in the agent colour, as at the right of a RunRow (5.2). It
/// stands in tables where the row has no RunRow, such as the Dashboard's recent runs.
public struct AgentBadge: View {
    let name: String
    let colour: Color

    public init(_ name: String, colour: Color) {
        self.name = name
        self.colour = colour
    }

    public var body: some View {
        Text(name)
            .avTextStyle("badge")
            .foregroundStyle(colour)
            .lineLimit(1)
            .padding(.horizontal, Tokens.Spacing.s)
            .padding(.vertical, Tokens.Spacing.xs)
            .background(colour.opacity(ComponentMetrics.tintOpacity), in: Capsule())
    }
}
