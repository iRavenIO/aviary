import SwiftUI

/// Dot and word on a tinted capsule, such as "Running" (4.6). Running uses the running pill
/// colours of 4.3; other states use their square colour, or the agent colour for Queued and
/// Starting.
public struct StatusPill: View {
    let state: RunState
    let agent: Color
    let queueReason: QueueReason?

    public init(state: RunState, agent: Color, queueReason: QueueReason? = nil) {
        self.state = state
        self.agent = agent
        self.queueReason = queueReason
    }

    public var body: some View {
        let isRunning = state == .running
        let foreground =
            isRunning ? Color.av.runningPillText : Color.av.square(for: state, agent: agent)
        let background =
            isRunning
            ? Color.av.runningPillBackground
            : foreground.opacity(ComponentMetrics.tintOpacity)
        HStack(spacing: Tokens.Spacing.xs + ComponentMetrics.tightPadding) {
            Circle().fill(foreground)
                .frame(width: ComponentMetrics.pillDotSize, height: ComponentMetrics.pillDotSize)
            Text(ComponentText.stateText(state, queueReason: queueReason))
                .avTextStyle("badge")
                .foregroundStyle(foreground)
        }
        .padding(.horizontal, Tokens.Spacing.s)
        .padding(.vertical, Tokens.Spacing.xs)
        .background(background, in: Capsule())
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
                StatusPill(state: state, agent: Color.av.agentClaudeCode)
            }
        }
    }
}
