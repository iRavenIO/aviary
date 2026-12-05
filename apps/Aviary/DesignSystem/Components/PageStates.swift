import SwiftUI

// The states a page or a card shows while it has nothing, while it works and when it is done
// (ruling G9): the empty view, the spinner with one sentence, the named steps, and the one
// line that says what happened.

/// The sizes the state views read.
enum PageStateMetrics {
    // Spec is silent: the room above and below an empty view, and the widest its sentence runs.
    static let emptyPadding = Tokens.Spacing.xl
    static let emptySpacing = Tokens.Spacing.m
    static let messageWidth = 420.0
    // Spec is silent: Preen's progress bar is a capsule; here a thin one of 4 pt.
    static let barHeight = 4.0
    static let stepSpacing = Tokens.Spacing.m
    static let stepSymbolSize = 12.0
    static let lineSpacing = Tokens.Spacing.s
}

/// The view of a page or card that has nothing to show yet: a large tile, a title, one sentence
/// and, when there is one, the action that fills it.
public struct EmptyStateView: View {
    let symbol: String
    let tint: CategoryTint
    let title: String
    let message: String
    let actionTitle: String?
    let busy: Bool
    let action: (() -> Void)?

    public init(
        symbol: String, tint: CategoryTint, title: String, message: String,
        actionTitle: String? = nil, busy: Bool = false, action: (() -> Void)? = nil
    ) {
        self.symbol = symbol
        self.tint = tint
        self.title = title
        self.message = message
        self.actionTitle = actionTitle
        self.busy = busy
        self.action = action
    }

    public var body: some View {
        VStack(spacing: PageStateMetrics.emptySpacing) {
            IconTile(symbol: symbol, tint: tint, size: .large)
            Text(title)
                .avTextStyle("title")
                .foregroundStyle(Color.av.textPrimary)
                .accessibilityAddTraits(.isHeader)
            Text(message)
                .avTextStyle("body")
                .foregroundStyle(Color.av.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: PageStateMetrics.messageWidth)
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .buttonStyle(.primaryPill(busy: busy))
            }
        }
        .multilineTextAlignment(.center)
        .padding(.vertical, PageStateMetrics.emptyPadding)
        .frame(maxWidth: .infinity)
    }
}

/// Work of unknown length (ruling G9): a spinner with one sentence. VoiceOver reads the
/// sentence; the spinner itself is hidden.
public struct LoadingStateView: View {
    let sentence: String

    public init(sentence: String) { self.sentence = sentence }

    public var body: some View {
        HStack(spacing: PageStateMetrics.lineSpacing) {
            ProgressView()
                .controlSize(.small)
                .accessibilityHidden(true)
            Text(sentence)
                .avTextStyle("body")
                .foregroundStyle(Color.av.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }
}

/// Where one named step stands.
public enum ProgressStepState: String, Sendable, Equatable {
    case done, current, pending
}

/// Work whose steps are known: the named steps (finished ones with a check, the current one
/// with a spinner, later ones dim), a thin progress bar and an optional sentence.
public struct ProgressStepsView: View {
    let steps: [String]
    let current: Int
    let sentence: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(steps: [String], current: Int, sentence: String? = nil) {
        self.steps = steps
        self.current = current
        self.sentence = sentence
    }

    /// The state of step `step` when step `current` is running. A `current` below 0 counts as
    /// 0; a `current` at or past `count` means every step is done.
    public nonisolated static func state(of step: Int, current: Int, count: Int)
        -> ProgressStepState
    {
        let current = max(current, 0)
        if current >= count || step < current { return .done }
        return step == current ? .current : .pending
    }

    /// The part of the bar that is filled: the finished steps out of all, from 0 to 1.
    public nonisolated static func fraction(current: Int, count: Int) -> Double {
        guard count > 0 else { return 0 }
        return Double(min(max(current, 0), count)) / Double(count)
    }

    /// What VoiceOver reads for one step.
    nonisolated static func accessibilityText(
        step: Int, name: String, count: Int, state: ProgressStepState
    )
        -> String
    {
        let word =
            switch state {
            case .done: "done"
            case .current: "in progress"
            case .pending: "not started"
            }
        return "Step \(step + 1) of \(count), \(name), \(word)"
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: PageStateMetrics.lineSpacing) {
            HStack(spacing: PageStateMetrics.stepSpacing) {
                ForEach(Array(steps.enumerated()), id: \.offset) { index, name in
                    stepView(index: index, name: name)
                }
            }
            bar
            if let sentence {
                Text(sentence)
                    .avTextStyle("caption")
                    .foregroundStyle(Color.av.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .contain)
    }

    private func stepView(index: Int, name: String) -> some View {
        let state = Self.state(of: index, current: current, count: steps.count)
        return HStack(spacing: Tokens.Spacing.xs) {
            Group {
                switch state {
                case .done:
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(Color.av.stateCompleted)
                case .current:
                    ProgressView().controlSize(.mini)
                case .pending:
                    Image(systemName: "circle")
                        .foregroundStyle(Color.av.textTertiary)
                }
            }
            .font(.system(size: PageStateMetrics.stepSymbolSize))
            .frame(width: PageStateMetrics.stepSymbolSize, height: PageStateMetrics.stepSymbolSize)
            .accessibilityHidden(true)
            Text(name)
                .avTextStyle(state == .current ? "bodyStrong" : "body")
                .foregroundStyle(
                    state == .pending ? Color.av.textTertiary : Color.av.textPrimary
                )
                .lineLimit(1)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            Self.accessibilityText(step: index, name: name, count: steps.count, state: state))
    }

    private var bar: some View {
        let fraction = Self.fraction(current: current, count: steps.count)
        return GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.av.bgRaised)
                Capsule()
                    .fill(Color.av.accent)
                    .frame(width: geometry.size.width * fraction)
            }
        }
        .frame(height: PageStateMetrics.barHeight)
        .animation(.av(Tokens.Motion.riseIn, reduceMotion: reduceMotion), value: fraction)
        .accessibilityHidden(true)
    }
}

/// The one line that says what happened at the end of an action: a symbol in a status colour
/// and the sentence.
public struct ResultLine: View {
    public enum Tone: String, Sendable, CaseIterable {
        case success, failure, neutral
    }

    let text: String
    let tone: Tone

    public init(text: String, tone: Tone) {
        self.text = text
        self.tone = tone
    }

    nonisolated static func symbol(_ tone: Tone) -> String {
        switch tone {
        case .success: "checkmark.circle.fill"
        case .failure: "xmark.octagon.fill"
        case .neutral: "info.circle"
        }
    }

    /// The colour token of the symbol. The sentence stays in the text colour, so it keeps
    /// 4.5 to 1 on any card.
    nonisolated static func colourToken(_ tone: Tone) -> String {
        switch tone {
        case .success: "stateCompleted"
        case .failure: "stateFailed"
        case .neutral: "textSecondary"
        }
    }

    public var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.xs) {
            Image(systemName: Self.symbol(tone))
                .foregroundStyle(Color.av.named(Self.colourToken(tone)))
                .accessibilityHidden(true)
            Text(text)
                .avTextStyle("body")
                .foregroundStyle(Color.av.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }
}

#Preview("PageStates · Dark") {
    PreviewPanel(scheme: .dark) { PageStatesGallery() }
}

#Preview("PageStates · Light") {
    PreviewPanel(scheme: .light) { PageStatesGallery() }
}

private struct PageStatesGallery: View {
    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
            EmptyStateView(
                symbol: "shippingbox", tint: .violet, title: "No base image",
                message: "Build the base image once, then every run starts from it.",
                actionTitle: "Build the base image"
            ) {}
            .pageCard()
            LoadingStateView(sentence: "Reading the runs.").pageCard()
            ProgressStepsView(
                steps: ["Fetch", "Unpack", "Verify", "Install"], current: 2,
                sentence: "Checking the image against its signature."
            )
            .pageCard()
            VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                ResultLine(text: "The image is ready.", tone: .success)
                ResultLine(text: "The download stopped.", tone: .failure)
                ResultLine(text: "Nothing to change.", tone: .neutral)
            }
            .pageCard()
        }
    }
}
