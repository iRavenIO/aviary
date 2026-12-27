import SwiftUI

/// The state of a run as an icon and a word on 10 percent of its colour, such as "Running".
/// The icon has the state's colour, the word the text's.
public struct StatusPill: View {
    let state: RunState
    let queueReason: QueueReason?

    public init(state: RunState, queueReason: QueueReason? = nil) {
        self.state = state
        self.queueReason = queueReason
    }

    /// The icon of a connection or a request that was blocked.
    static let blockedSymbol = Tokens.Icons.State.refused.symbol

    public var body: some View {
        StatePill(
            word: ComponentText.stateText(state, queueReason: queueReason),
            sign: .symbol(state.symbol), tone: Color.av.state(state)
        )
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(ComponentText.stateSpoken(state, queueReason: queueReason))
    }
}

#Preview("StatusPill · Dark") {
    PreviewPanel(scheme: .dark) { StatusPillGallery() }
}

#Preview("StatusPill · Light") {
    PreviewPanel(scheme: .light) { StatusPillGallery() }
}

private struct StatusPillGallery: View {
    var body: some View {
        HStack(spacing: Tokens.Spacing.s) {
            ForEach(RunState.allCases, id: \.self) { state in
                StatusPill(state: state)
            }
        }
    }
}
