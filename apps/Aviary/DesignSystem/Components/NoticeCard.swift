import SwiftUI

/// The sizes a notice reads.
enum NoticeMetrics {
    static let radius = Tokens.Radius.card
    static let horizontalPadding = Tokens.Spacing.l
    static let verticalPadding = Tokens.Spacing.m
    static let symbolSize = Tokens.SymbolSize.place
    // With less room than this beside the buttons, they stand under the words.
    static let wordsBesideActions = 300.0
}

/// A notice that stays on its page: a symbol in the state's colour, a title, a sentence and,
/// where there is something to do, its buttons, on a card like any other: the state's colour is on
/// the symbol alone. While `busy` a ring turns in place of the symbol; with Reduce Motion it stands
/// still. It has no close control.
/// VoiceOver reads the words as one sentence, then the buttons.
public struct NoticeCard<Actions: View>: View {
    let title: String
    let message: String?
    let symbol: String
    let tone: Color
    let busy: Bool
    let actions: Actions
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(
        title: String, message: String? = nil, symbol: String, tone: Color, busy: Bool = false,
        @ViewBuilder actions: () -> Actions
    ) {
        self.title = title
        self.message = message
        self.symbol = symbol
        self.tone = tone
        self.busy = busy
        self.actions = actions()
    }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: NoticeMetrics.radius, style: .continuous)
        content
            .padding(.horizontal, NoticeMetrics.horizontalPadding)
            .padding(.vertical, NoticeMetrics.verticalPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.av.bgCard, in: shape)
            .overlay(shape.strokeBorder(Color.av.separator, lineWidth: PageLayout.cardBorder))
            .accessibilityElement(children: .contain)
    }

    @ViewBuilder private var content: some View {
        if Actions.self == EmptyView.self {
            words
        } else {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: Tokens.Spacing.l) {
                    words.frame(
                        minWidth: 0, idealWidth: NoticeMetrics.wordsBesideActions,
                        maxWidth: .infinity, alignment: .leading)
                    buttons
                }
                VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
                    words
                    buttons
                }
            }
        }
    }

    private var buttons: some View {
        HStack(spacing: Tokens.Spacing.m) { actions }.fixedSize()
    }

    private var words: some View {
        HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.m) {
            sign
            VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                Text(title)
                    .avTextStyle("bodyStrong")
                    .foregroundStyle(Color.av.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                if let message {
                    Text(message)
                        .avTextStyle("body")
                        .foregroundStyle(Color.av.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .readableLine()
                }
            }
        }
        .accessibilityElement(children: .combine)
    }

    /// The symbol keeps its place, so the words do not move when the work ends.
    private var sign: some View {
        Image(systemName: symbol)
            .font(.system(size: NoticeMetrics.symbolSize, weight: .semibold))
            .foregroundStyle(busy ? Color.clear : tone)
            .overlay {
                if busy {
                    WorkingRing(side: NoticeMetrics.symbolSize, reduceMotion: reduceMotion)
                        .foregroundStyle(tone)
                }
            }
            .accessibilityHidden(true)
    }
}

extension NoticeCard where Actions == EmptyView {
    public init(
        title: String, message: String? = nil, symbol: String, tone: Color, busy: Bool = false
    ) {
        self.init(
            title: title, message: message, symbol: symbol, tone: tone, busy: busy,
            actions: { EmptyView() })
    }
}

#Preview("NoticeCard · Dark") {
    PreviewPanel(scheme: .dark) {
        NoticeCard(
            title: "Open network", message: "A run has an open network.",
            symbol: "exclamationmark.triangle", tone: Color.av.relaxed)
    }
}

#Preview("NoticeCard · Light") {
    PreviewPanel(scheme: .light) {
        NoticeCard(
            title: "Open network", message: "A run has an open network.",
            symbol: "exclamationmark.triangle", tone: Color.av.relaxed)
    }
}
