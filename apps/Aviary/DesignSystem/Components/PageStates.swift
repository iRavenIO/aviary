import SwiftUI

// The states a page or a card shows:
// nothing yet, loading, failed, no permission, offline, nothing found, the named steps of a
// long work, and the one line that says what happened.

/// The sizes the state views read.
enum PageStateMetrics {
    // The room above and below an empty view, and the widest its sentence runs.
    static let emptyPadding = Tokens.Spacing.xl
    /// The icon, the words and the button stand 16 pt apart, the title and its sentence 8 pt.
    static let emptySpacing = Tokens.Spacing.l
    static let wordsSpacing = Tokens.Spacing.s
    static let messageWidth = 420.0
    // The icon of a tab's empty view and of a problem.
    static let tabSymbolSize = Tokens.SymbolSize.empty
    // The thin bar over the steps.
    static let barHeight = 4.0
    static let stepSpacing = Tokens.Spacing.m
    static let stepSymbolSize = Tokens.SymbolSize.regular
    static let lineSpacing = Tokens.Spacing.s
    /// Loading shows after 400 ms, so a quick answer shows no loading at all.
    static let loadingDelay = 0.4
    // The bars that stand for text, and how the shape breathes.
    static let boneHeight = 10.0
    /// What a time of day takes in the code font.
    static let boneTimeWidth = 58.0
    static let boneBigHeight = 20.0
    static let boneBreath = 0.9
    static let boneWeakest = 0.75
}

// MARK: - Empty

/// First use: the view of a page or card that has nothing to show yet. A line icon, a title, one
/// sentence and the button that fills it.
public struct EmptyStateView: View {
    let symbol: String
    let title: String
    let message: String
    let actionTitle: String?
    let busy: Bool
    let action: (() -> Void)?

    public init(
        symbol: String, title: String, message: String,
        actionTitle: String? = nil, busy: Bool = false, action: (() -> Void)? = nil
    ) {
        self.symbol = symbol
        self.title = title
        self.message = message
        self.actionTitle = actionTitle
        self.busy = busy
        self.action = action
    }

    public var body: some View {
        VStack(spacing: PageStateMetrics.emptySpacing) {
            StateIcon(symbol: symbol)
            VStack(spacing: PageStateMetrics.wordsSpacing) {
                StateTitle(title)
                StateSentence(message)
            }
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .buttonStyle(.primaryPill(busy: busy))
                    .padding(.top, Tokens.Spacing.xs)
            }
        }
        .multilineTextAlignment(.center)
        .padding(.vertical, PageStateMetrics.emptyPadding)
        .frame(maxWidth: .infinity)
    }
}

extension View {
    /// The place of a state that stands for a whole page or tab: the middle of all the room that is
    /// left. Not inside a scroll view, which has no height to fill; a state inside a card of
    /// other content does not take it.
    public func fillsPage() -> some View {
        frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// The line icon over the words of a state, quiet unless the state has a colour.
private struct StateIcon: View {
    let symbol: String
    var token = "textTertiary"

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: PageStateMetrics.tabSymbolSize, weight: .light))
            .foregroundStyle(Color.av.named(token))
            .accessibilityHidden(true)
    }
}

private struct StateTitle: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(verbatim: text)
            .avTextStyle("cardTitle")
            .foregroundStyle(Color.av.textPrimary)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)
    }
}

private struct StateSentence: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(verbatim: text)
            .avTextStyle("body")
            .foregroundStyle(Color.av.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: PageStateMetrics.messageWidth)
    }
}

/// The calm empty view of a run's tab, centred in the place the tab fills: an
/// icon, a title, one line and an optional button, a quiet one, because the page around the tab has
/// its own main action.
public struct TabEmptyState: View {
    let symbol: String
    let title: String?
    let line: String
    let actionTitle: String?
    let action: (() -> Void)?

    public init(
        symbol: String, title: String? = nil, line: String, actionTitle: String? = nil,
        action: (() -> Void)? = nil
    ) {
        self.symbol = symbol
        self.title = title
        self.line = line
        self.actionTitle = actionTitle
        self.action = action
    }

    public var body: some View {
        VStack(spacing: PageStateMetrics.emptySpacing) {
            VStack(spacing: PageStateMetrics.emptySpacing) {
                StateIcon(symbol: symbol)
                VStack(spacing: PageStateMetrics.wordsSpacing) {
                    if let title { StateTitle(title) }
                    StateSentence(line)
                }
            }
            .accessibilityElement(children: .combine)
            if let actionTitle, let action {
                Button(actionTitle, action: action).buttonStyle(.secondaryPill)
            }
        }
        .multilineTextAlignment(.center)
        .padding(PageStateMetrics.emptyPadding)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Failed, no permission, offline, nothing found

/// Something stands between the person and the content. It says what happened, what was not lost
/// and what to do now. Its button is a plain one, because the page may have its own main action.
public struct ProblemStateView: View {
    public enum Kind: String, Sendable, CaseIterable {
        case failed, noPermission, offline, nothingFound

        var symbol: String {
            switch self {
            case .failed: Tokens.Icons.State.failed.symbol
            case .noPermission: "lock"
            case .offline: "bolt.horizontal.circle"
            case .nothingFound: "magnifyingglass"
            }
        }

        /// The colour token of the symbol. The words beside it stay in the text's colours.
        var colourToken: String {
            switch self {
            case .failed: "degraded"
            case .noPermission, .offline: "relaxed"
            case .nothingFound: "textTertiary"
            }
        }
    }

    let kind: Kind
    let title: String
    let message: String
    let kept: String?
    let actionTitle: String?
    let busy: Bool
    let action: (() -> Void)?

    /// `title` says what happened, `message` why or what to do, `kept` what was not lost.
    public init(
        _ kind: Kind, title: String, message: String, kept: String? = nil,
        actionTitle: String? = nil, busy: Bool = false, action: (() -> Void)? = nil
    ) {
        self.kind = kind
        self.title = title
        self.message = message
        self.kept = kept
        self.actionTitle = actionTitle
        self.busy = busy
        self.action = action
    }

    /// The title of a search that finds nothing.
    nonisolated static func nothingFoundTitle(_ query: String) -> String {
        let words = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return words.isEmpty ? "Nothing found" : "Nothing found for \u{201C}\(words)\u{201D}"
    }

    /// A search or a filter that finds nothing, with the button that clears it.
    public static func nothingFound(
        _ query: String = "", message: String = "Try other words, or clear the search.",
        actionTitle: String = "Clear the search", onClear: @escaping () -> Void
    ) -> ProblemStateView {
        ProblemStateView(
            .nothingFound, title: nothingFoundTitle(query), message: message,
            actionTitle: actionTitle, action: onClear)
    }

    public var body: some View {
        VStack(spacing: PageStateMetrics.emptySpacing) {
            VStack(spacing: PageStateMetrics.emptySpacing) {
                StateIcon(symbol: kind.symbol, token: kind.colourToken)
                VStack(spacing: PageStateMetrics.wordsSpacing) {
                    StateTitle(title)
                    VStack(spacing: Tokens.Spacing.xs) {
                        StateSentence(message)
                        if let kept { StateSentence(kept) }
                    }
                }
            }
            .accessibilityElement(children: .combine)
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .buttonStyle(.secondaryPill(busy: busy))
            }
        }
        .multilineTextAlignment(.center)
        .padding(.vertical, PageStateMetrics.emptyPadding)
        .frame(maxWidth: .infinity)
    }
}

// MARK: - Loading

/// The shape of what comes while it loads.
public enum LoadingShape: Sendable, Equatable {
    /// A spinner with the sentence, for work that brings no list, such as starting a machine.
    case sentence
    case rows(Int)
    /// Rows of a record: the time, the badge and one line.
    case log(Int)
    case tiles(Int)
    case text(lines: Int)
}

private struct LoadingDelayKey: EnvironmentKey {
    static let defaultValue = PageStateMetrics.loadingDelay
}

extension EnvironmentValues {
    /// How long loading stays unseen, in seconds. A picture of a view sets it to 0, because time
    /// does not pass there.
    public var avLoadingDelay: Double {
        get { self[LoadingDelayKey.self] }
        set { self[LoadingDelayKey.self] = newValue }
    }
}

/// Loading: the shape of what comes, or a spinner with one sentence. It is seen only
/// after 400 ms, but takes its place at once, so nothing jumps. VoiceOver reads the sentence; so
/// does everyone with Reduce Motion, where the shape stands still.
public struct LoadingStateView: View {
    let sentence: String
    let shape: LoadingShape
    @Environment(\.avLoadingDelay) private var delay
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var waited = false
    @State private var weak = false

    public init(sentence: String, shape: LoadingShape = .sentence) {
        self.sentence = sentence
        self.shape = shape
    }

    private var visible: Bool { waited || delay <= 0 }

    public var body: some View {
        content
            .opacity(visible ? 1 : 0)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(sentence)
            .accessibilityHidden(!visible)
            .task {
                try? await Task.sleep(for: .seconds(max(delay, 0)))
                guard !Task.isCancelled else { return }
                waited = true
            }
    }

    @ViewBuilder private var content: some View {
        if shape == .sentence {
            HStack(spacing: PageStateMetrics.lineSpacing) {
                ProgressView().controlSize(.small)
                words
            }
            .frame(maxWidth: .infinity)
        } else {
            VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
                if reduceMotion { words }
                bones
                    .onAppear {
                        guard !reduceMotion else { return }
                        withAnimation(
                            .easeInOut(duration: PageStateMetrics.boneBreath)
                                .repeatForever(autoreverses: true)
                        ) { weak = true }
                    }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var words: some View {
        Text(verbatim: sentence)
            .avTextStyle("body")
            .foregroundStyle(Color.av.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// The bars breathe; the card under them does not.
    private var breath: Double { weak ? PageStateMetrics.boneWeakest : 1 }

    @ViewBuilder private var bones: some View {
        switch shape {
        case .sentence: EmptyView()
        case .rows(let count):
            VStack(spacing: 0) {
                ForEach(0..<max(count, 0), id: \.self) { index in
                    HStack(spacing: Tokens.Spacing.m) {
                        RoundedRectangle(cornerRadius: Tokens.Radius.bone, style: .continuous)
                            .fill(BoneColor())
                            .frame(
                                width: PageStateMetrics.boneBigHeight,
                                height: PageStateMetrics.boneBigHeight)
                        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
                            Bone(width: Self.boneWidth(index))
                            Bone(width: Self.boneWidth(index + 1) * 0.6)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, RowCardMetrics.horizontalPadding)
                    .frame(height: CardPartMetrics.tallRowHeight)
                }
            }
            .opacity(breath)
        case .log(let count):
            VStack(spacing: 0) {
                ForEach(0..<max(count, 0), id: \.self) { index in
                    HStack(spacing: Tokens.Spacing.s) {
                        Bone(width: PageStateMetrics.boneTimeWidth)
                            .frame(width: TimeRail.width, alignment: .leading)
                        Bone(
                            width: ComponentMetrics.typeBadgeWidth,
                            height: PageStateMetrics.boneBigHeight
                        )
                        .frame(width: ComponentMetrics.typeBadgeWidth)
                        Bone(width: Self.boneWidth(index))
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, Tokens.Spacing.s)
                    .frame(height: Tokens.RowHeight.timeline)
                }
            }
            .opacity(breath)
        case .tiles(let count):
            StatTileBand {
                ForEach(0..<max(count, 0), id: \.self) { index in
                    VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
                        Bone(width: Self.boneWidth(index) * 0.4)
                        Bone(width: 72, height: PageStateMetrics.boneBigHeight)
                    }
                    .opacity(breath)
                    .statTileCell(hovered: false)
                }
            }
        case .text(let lines):
            VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
                ForEach(0..<max(lines, 0), id: \.self) { index in
                    Bone(width: Self.boneWidth(index) * 2)
                }
            }
            .opacity(breath)
        }
    }

    /// Lines of text end at different places, always at the same ones.
    nonisolated static func boneWidth(_ index: Int) -> Double {
        [240.0, 190, 270, 210][abs(index) % 4]
    }

    /// One bar that stands for a word or a line. It gets narrower when there is no room.
    fileprivate struct Bone: View {
        let width: Double
        var height = PageStateMetrics.boneHeight

        var body: some View {
            Capsule()
                .fill(BoneColor())
                .frame(maxWidth: width)
                .frame(height: height)
        }
    }
}

/// A still bar in the place of one word or number that is not known yet, for a line whose other
/// words are there. Its view says for VoiceOver that something loads.
public struct WordBone: View {
    let width: Double

    public init(width: Double = 40) { self.width = width }

    public var body: some View {
        LoadingStateView.Bone(width: width)
            .frame(width: width)
            .accessibilityHidden(true)
    }
}

/// A small bar in the place of one value that is not there yet. It shows after the same wait as
/// every other loading.
public struct LoadingMark: View {
    public static let word = "Loading"
    @Environment(\.avLoadingDelay) private var delay
    @State private var waited = false

    public init() {}

    public var body: some View {
        Capsule()
            .fill(BoneColor())
            .frame(width: PageStateMetrics.boneTimeWidth, height: PageStateMetrics.boneHeight)
            .opacity(waited || delay <= 0 ? 1 : 0)
            .accessibilityElement()
            .accessibilityLabel(Self.word)
            .task {
                try? await Task.sleep(for: .seconds(max(delay, 0)))
                if !Task.isCancelled { waited = true }
            }
    }
}

/// The colour of a bar that stands for text while something loads: the colour of the line, so it
/// belongs to the card in both appearances and can still be seen when it breathes out.
struct BoneColor: ShapeStyle {
    func resolve(in environment: EnvironmentValues) -> Color { Color.av.separator }
}

// MARK: - Steps

/// Where one named step stands.
public enum ProgressStepState: String, Sendable, Equatable {
    case done, current, pending
}

/// Work whose steps are known: the named steps (finished ones with a check, the current one
/// strong, later ones with an empty circle), a thin progress bar and an optional sentence. The
/// steps stand under each other where a line has no room for them.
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
            ViewThatFits(in: .horizontal) {
                HStack(spacing: PageStateMetrics.stepSpacing) { stepViews }
                VStack(alignment: .leading, spacing: Tokens.Spacing.xs) { stepViews }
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

    private var stepViews: some View {
        ForEach(Array(steps.enumerated()), id: \.offset) { index, name in
            stepView(index: index, name: name)
        }
    }

    private func stepView(index: Int, name: String) -> some View {
        let state = Self.state(of: index, current: current, count: steps.count)
        return HStack(spacing: Tokens.Spacing.xs) {
            Group {
                switch state {
                case .done:
                    Image(systemName: Tokens.Icons.State.done.symbol)
                        .foregroundStyle(Color.av.stateRunning)
                case .current:
                    Image(systemName: Tokens.Icons.State.starting.symbol)
                        .foregroundStyle(Color.av.mark)
                case .pending:
                    Image(systemName: "circle")
                        .foregroundStyle(Color.av.textTertiary)
                }
            }
            .font(.system(size: PageStateMetrics.stepSymbolSize, weight: .semibold))
            .frame(width: PageStateMetrics.stepSymbolSize, height: PageStateMetrics.stepSymbolSize)
            .accessibilityHidden(true)
            Text(name)
                .avTextStyle(state == .current ? "bodyStrong" : "body")
                .foregroundStyle(
                    state == .pending ? Color.av.textSecondary : Color.av.textPrimary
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
                Capsule().fill(MeterTrack())
                Capsule()
                    .fill(Color.av.mark)
                    .frame(width: geometry.size.width * fraction)
            }
        }
        .frame(height: PageStateMetrics.barHeight)
        .animation(.av(Tokens.Motion.move, reduceMotion: reduceMotion), value: fraction)
        .accessibilityHidden(true)
    }
}

// MARK: - Result

/// The line that says what happened at the end of an action: a symbol in a state's colour and
/// the sentence. A failure can add what was not lost and a button.
public struct ResultLine: View {
    public enum Tone: String, Sendable, CaseIterable {
        case success, failure, neutral
    }

    let text: String
    let tone: Tone
    let kept: String?
    let actionTitle: String?
    let action: (() -> Void)?

    public init(
        text: String, tone: Tone, kept: String? = nil, actionTitle: String? = nil,
        action: (() -> Void)? = nil
    ) {
        self.text = text
        self.tone = tone
        self.kept = kept
        self.actionTitle = actionTitle
        self.action = action
    }

    nonisolated static func symbol(_ tone: Tone) -> String {
        switch tone {
        case .success: Tokens.Icons.State.done.symbol
        case .failure: Tokens.Icons.State.failed.symbol
        case .neutral: Tokens.Icons.State.info.symbol
        }
    }

    /// The colour token of the symbol. The sentence stays in the text colour, so it keeps
    /// 4.5 to 1 on any card.
    nonisolated static func colourToken(_ tone: Tone) -> String {
        switch tone {
        case .success: "stateRunning"
        case .failure: "stateFailed"
        case .neutral: "info"
        }
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.xs) {
                Image(systemName: Self.symbol(tone))
                    .foregroundStyle(Color.av.named(Self.colourToken(tone)))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                    Text(text)
                        .foregroundStyle(Color.av.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                    if let kept {
                        Text(kept)
                            .foregroundStyle(Color.av.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .avTextStyle("body")
            }
            .accessibilityElement(children: .combine)
            if let actionTitle, let action {
                Button(actionTitle, action: action).buttonStyle(.secondaryPill)
            }
        }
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
                symbol: "shippingbox", title: "No base image",
                message: "Build the base image once, then every run starts from it.",
                actionTitle: "Build the base image"
            ) {}
            .pageCard()
            ProblemStateView.nothingFound("checkout") {}.pageCard()
            LoadingStateView(sentence: "Reading the runs.", shape: .rows(3)).pageCard()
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
