import SwiftUI

/// Any state as a sign and a word on a flat tint, such as the state of the background service.
/// The colour stands on the sign and only repeats the word. Give a symbol where one says
/// the state; without it the sign is a dot.
public struct StateBadge: View {
    let word: String
    let tone: Color
    let symbol: String?

    public init(_ word: String, tone: Color, symbol: String? = nil) {
        self.word = word
        self.tone = tone
        self.symbol = symbol
    }

    public var body: some View {
        StatePill(word: word, sign: symbol.map { .symbol($0) } ?? .dot, tone: tone)
            .fixedSize()
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(word)
    }
}

#Preview("StateBadge · Dark") {
    PreviewPanel(scheme: .dark) {
        HStack {
            StateBadge("Running", tone: Color.av.stateRunning, symbol: "play.circle")
            StateBadge(
                "Not reachable", tone: Color.av.degraded, symbol: Tokens.Icons.State.failed.symbol)
        }
    }
}

#Preview("StateBadge · Light") {
    PreviewPanel(scheme: .light) { StateBadge("Starting", tone: Color.av.relaxed) }
}
