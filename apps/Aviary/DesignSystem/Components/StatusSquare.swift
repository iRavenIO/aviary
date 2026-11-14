import SwiftUI

/// 14 pt rounded square coloured per run state (4.3, 4.6). Queued and Starting are hollow
/// with a 1.5 pt stroke in the agent colour; Starting pulses slowly unless Reduce Motion is
/// on. VoiceOver reads the state.
public struct StatusSquare: View {
    let state: RunState
    let agent: Color
    let queueReason: QueueReason?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dim = false

    public init(state: RunState, agent: Color, queueReason: QueueReason? = nil) {
        self.state = state
        self.agent = agent
        self.queueReason = queueReason
    }

    public var body: some View {
        let colour = Color.av.square(for: state, agent: agent)
        let shape = RoundedRectangle(cornerRadius: Tokens.Radius.statusSquare)
        Group {
            if state.squareIsHollow {
                shape.strokeBorder(colour, lineWidth: Tokens.StatusSquareMetrics.hollowStroke)
            } else {
                shape.fill(colour)
            }
        }
        .frame(
            width: Tokens.StatusSquareMetrics.size, height: Tokens.StatusSquareMetrics.size
        )
        .opacity(state.squarePulses && dim ? 0.4 : 1)
        .onAppear {
            guard state.squarePulses, !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 1.6).repeatForever(autoreverses: true)) {
                dim = true
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(ComponentText.stateSpoken(state, queueReason: queueReason))
    }
}

#Preview("StatusSquare · Dark") {
    PreviewPanel(scheme: .dark) { StatusSquareGallery() }
}

#Preview("StatusSquare · Light") {
    PreviewPanel(scheme: .light) { StatusSquareGallery() }
}

private struct StatusSquareGallery: View {
    var body: some View {
        HStack(spacing: Tokens.Spacing.m) {
            ForEach(RunState.allCases, id: \.self) { state in
                StatusSquare(state: state, agent: Color.av.agentClaudeCode)
            }
        }
    }
}
