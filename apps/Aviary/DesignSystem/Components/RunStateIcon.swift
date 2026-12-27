import SwiftUI

/// The icon of a run's state in its colour, 16 pt. It never stands
/// alone: the state's word is beside it, so VoiceOver reads the word and not the icon.
public struct RunStateIcon: View {
    let state: RunState

    public init(_ state: RunState) { self.state = state }

    public var body: some View {
        LineIcon(state.symbol)
            .foregroundStyle(Color.av.state(state))
            .accessibilityHidden(true)
    }
}

/// The second line of a run in a list: the state's icon, then the state and its time, such as
/// "Running · 46m 13s". A long text goes on in a second line, the icon stays at the first.
public struct RunStateLine: View {
    let state: RunState
    let text: String
    let lines: Int

    public init(_ state: RunState, _ text: String, lines: Int = 1) {
        self.state = state
        self.text = text
        self.lines = lines
    }

    public var body: some View {
        HStack(alignment: .top, spacing: Tokens.Spacing.xs + ComponentMetrics.tightPadding) {
            RunStateIcon(state)
            Text(verbatim: text)
                .avTextStyle("caption")
                .foregroundStyle(Color.av.textSecondary)
                .lineLimit(lines)
        }
    }
}

#Preview("RunStateIcon · Dark") {
    PreviewPanel(scheme: .dark) { RunStateIconGallery() }
}

#Preview("RunStateIcon · Light") {
    PreviewPanel(scheme: .light) { RunStateIconGallery() }
}

private struct RunStateIconGallery: View {
    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            ForEach(RunState.allCases, id: \.self) { RunStateLine($0, $0.word) }
        }
    }
}
