import SwiftUI

/// What one Timeline row shows. The text is plain: it may come from the guest, so it is never
/// read as markup or as a link (M5 plan ruling E11).
public struct TimelineRowContent: Identifiable, Equatable, Sendable {
    public let id: Int
    /// `HH:mm:ss`.
    public let time: String
    /// The word of the `TimelineType` that gives the badge its colours.
    public let badgeType: String
    /// The word on the badge.
    public let badgeWord: String
    public let summary: String
    public let isError: Bool
    public let isRunning: Bool
    public let trust: TrustGlyph
    /// A tool row sits under the answer that made the call.
    public let isIndented: Bool
    /// A note of the agent itself: the badge is drawn quietly.
    public let isQuiet: Bool
    /// "1.2 s" for a tool call that has ended.
    public let durationText: String?

    public init(
        id: Int, time: String, badgeType: String, badgeWord: String, summary: String,
        isError: Bool = false, isRunning: Bool = false, trust: TrustGlyph = .hostObserved,
        isIndented: Bool = false, isQuiet: Bool = false, durationText: String? = nil
    ) {
        self.durationText = durationText
        self.id = id
        self.time = time
        self.badgeType = badgeType
        self.badgeWord = badgeWord
        self.summary = summary
        self.isError = isError
        self.isRunning = isRunning
        self.trust = trust
        self.isIndented = isIndented
        self.isQuiet = isQuiet
    }
}

private struct StaticLayoutKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// True while a view is drawn into a picture (render tests): scroll views are replaced by
    /// plain stacks, because a scroll view draws nothing there.
    public var avStaticLayout: Bool {
        get { self[StaticLayoutKey.self] }
        set { self[StaticLayoutKey.self] = newValue }
    }
}

/// A scroll view that becomes a plain container when `avStaticLayout` is set.
public struct AvScroll<Content: View>: View {
    let axes: Axis.Set
    let showsIndicators: Bool
    let content: Content
    @Environment(\.avStaticLayout) private var staticLayout

    public init(
        _ axes: Axis.Set = .vertical, showsIndicators: Bool = true,
        @ViewBuilder content: () -> Content
    ) {
        self.axes = axes
        self.showsIndicators = showsIndicators
        self.content = content()
    }

    public var body: some View {
        if staticLayout {
            content
        } else {
            ScrollView(axes, showsIndicators: showsIndicators) { content }
        }
    }
}

/// One Timeline row (spec 5.5): 30 pt high, time in mono, the type badge, a one-line summary and
/// the trust glyph at the right edge. A click opens the row's window (ruling E28).
public struct TimelineRow: View {
    static let timeWidth = 64.0
    /// How far a tool row is moved in under its answer.
    static let indent = 20.0

    let content: TimelineRowContent
    let onOpen: () -> Void
    /// Selects the turn of the row on the lanes; also an accessibility action.
    let onSelectTurn: (() -> Void)?

    public init(
        content: TimelineRowContent, onOpen: @escaping () -> Void = {},
        onSelectTurn: (() -> Void)? = nil
    ) {
        self.content = content
        self.onOpen = onOpen
        self.onSelectTurn = onSelectTurn
    }

    private var type: TimelineType {
        Tokens.timelineType(word: content.badgeType) ?? Tokens.timelineTypes[0]
    }

    public var body: some View {
        Button(action: onOpen) { line }
            .buttonStyle(.plain)
            .accessibilityLabel(spoken)
            .accessibilityHint("Opens the details of this event")
            .accessibilityAddTraits(.isButton)
            .accessibilityActions {
                if let onSelectTurn { Button("Select this turn", action: onSelectTurn) }
            }
    }

    private var spoken: String {
        let trust = content.trust.spokenText.map { ". \($0)" } ?? ""
        return "\(content.time), \(content.badgeWord.lowercased()), \(content.summary)\(trust)"
    }

    private var line: some View {
        HStack(spacing: Tokens.Spacing.s) {
            Text(verbatim: content.time)
                .font(Font.av(Tokens.textStyle("mono")))
                .foregroundStyle(Color.av.textSecondary)
                .frame(width: Self.timeWidth, alignment: .leading)
            TypeBadge(type, word: content.badgeWord)
                .opacity(content.isQuiet ? 0.6 : 1)
                .padding(.leading, content.isIndented ? Self.indent : 0)
            Text(verbatim: content.summary)
                .font(Font.av(Tokens.textStyle("body")))
                .foregroundStyle(content.isError ? Color.av.errorWord : Color.av.textPrimary)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let duration = content.durationText {
                Text(verbatim: duration)
                    .font(Font.av(Tokens.textStyle("mono")))
                    .foregroundStyle(Color.av.textTertiary)
                    .accessibilityLabel("took \(duration)")
            }
            if content.isRunning {
                ProgressView().controlSize(.mini)
            }
            glyph
        }
        .frame(height: Tokens.RowHeight.timeline)
        .contentShape(Rectangle())
    }

    @ViewBuilder private var glyph: some View {
        if let symbol = content.trust.symbol {
            Image(systemName: symbol)
                .font(.system(size: ComponentMetrics.chipSymbolSize + 2))
                .foregroundStyle(
                    content.trust.hasExclamation ? Color.av.relaxed : Color.av.textTertiary
                )
                .help(content.trust.spokenText ?? "")
                .accessibilityHidden(true)
        } else {
            Color.clear.frame(width: ComponentMetrics.chipSymbolSize + 2)
        }
    }
}

/// The line "Turn N" where the turn of the steps changes.
public struct TurnDivider: View {
    let turn: Int

    public init(turn: Int) { self.turn = turn }

    public var body: some View {
        HStack(spacing: Tokens.Spacing.s) {
            Text(verbatim: "Turn \(turn)")
                .font(Font.av(Tokens.textStyle("caption")))
                .foregroundStyle(Color.av.textTertiary)
            Rectangle().fill(Color.av.separator).frame(height: 1)
        }
        .padding(.top, Tokens.Spacing.s)
        .frame(height: Tokens.RowHeight.timeline)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Turn \(turn)")
        .accessibilityAddTraits(.isHeader)
    }
}

// MARK: - Following the newest row

/// How far a scroll view is scrolled, in points.
public struct ScrollMetrics: Equatable, Sendable {
    public var offset: Double
    public var viewport: Double
    public var content: Double

    public init(offset: Double, viewport: Double, content: Double) {
        self.offset = offset
        self.viewport = viewport
        self.content = content
    }
}

/// The rule that decides whether a live list still follows its newest row (spec 5.5): it does
/// while the view is at the bottom, and it stops as soon as the person scrolls up. The list never
/// moves by itself when the person is not at the bottom.
public enum ScrollFollow {
    /// Spec is silent: how many points from the end still count as the bottom.
    public static let slack = 8.0

    public static func isAtBottom(_ m: ScrollMetrics) -> Bool {
        m.content <= m.viewport + slack || m.offset + m.viewport >= m.content - slack
    }

    /// Whether the list follows after `current`. New rows below a list that was at the bottom do
    /// not count as scrolling up.
    public static func follows(from previous: ScrollMetrics, to current: ScrollMetrics) -> Bool {
        if isAtBottom(current) { return true }
        return current.content > previous.content && isAtBottom(previous)
            && current.offset >= previous.offset
    }
}

/// A request to scroll a list to the row with this id. `serial` makes two requests for the same
/// row differ, so the second one scrolls again.
public struct ScrollRequest: Equatable, Sendable {
    public let id: String
    public let serial: Int

    public init(id: String, serial: Int) {
        self.id = id
        self.serial = serial
    }
}

/// A lazy list of rows that follows the newest row while it is scrolled to the bottom, and shows
/// the pill "N new events" when it is scrolled up.
public struct FollowingList<Content: View>: View {
    static var bottomId: String { "aviary.following.bottom" }

    let lastId: Int?
    let newCount: Int
    let noun: String
    let onFollowing: (Bool) -> Void
    let scrollRequest: ScrollRequest?
    /// Whether a new row scrolls the list to the end. It does not while a range is selected.
    let follows: Bool
    let content: Content
    @State private var following = true
    @Environment(\.avStaticLayout) private var staticLayout

    public init(
        lastId: Int?, newCount: Int, noun: String = "events",
        scrollRequest: ScrollRequest? = nil, follows: Bool = true,
        onFollowing: @escaping (Bool) -> Void, @ViewBuilder content: () -> Content
    ) {
        self.scrollRequest = scrollRequest
        self.follows = follows
        self.lastId = lastId
        self.newCount = newCount
        self.noun = noun
        self.onFollowing = onFollowing
        self.content = content()
    }

    public var body: some View {
        if staticLayout {
            VStack(alignment: .leading, spacing: 0) { content }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } else {
            live
        }
    }

    private var live: some View {
        ScrollViewReader { proxy in
            ZStack(alignment: .bottom) {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        content
                        Color.clear.frame(height: 1).id(Self.bottomId)
                    }
                }
                .onScrollGeometryChange(
                    for: ScrollMetrics.self,
                    of: {
                        ScrollMetrics(
                            offset: $0.contentOffset.y, viewport: $0.containerSize.height,
                            content: $0.contentSize.height)
                    },
                    action: { old, new in
                        let next = ScrollFollow.follows(from: old, to: new)
                        if next && new.content > old.content && !ScrollFollow.isAtBottom(new) {
                            proxy.scrollTo(Self.bottomId, anchor: .bottom)
                        }
                        if next != following {
                            following = next
                            onFollowing(next)
                        }
                    }
                )
                .onChange(of: scrollRequest) {
                    if let id = scrollRequest?.id { proxy.scrollTo(id, anchor: .center) }
                }
                .onChange(of: lastId) {
                    if following && follows { proxy.scrollTo(Self.bottomId, anchor: .bottom) }
                }
                if !following && newCount > 0 {
                    Button {
                        following = true
                        onFollowing(true)
                        proxy.scrollTo(Self.bottomId, anchor: .bottom)
                    } label: {
                        Label(
                            FollowingList.pillText(newCount, noun: noun), systemImage: "arrow.down"
                        )
                        .font(Font.av(Tokens.textStyle("caption")))
                        .foregroundStyle(Color.av.textPrimary)
                        .padding(.horizontal, Tokens.Spacing.m)
                        .padding(.vertical, Tokens.Spacing.xs + 2)
                        .background(Color.av.accent, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .padding(.bottom, Tokens.Spacing.s)
                    .accessibilityLabel(FollowingList.pillText(newCount, noun: noun))
                    .accessibilityHint("Scrolls to the newest row")
                }
            }
        }
    }

    /// "1 new event", "12 new events".
    public static func pillText(_ count: Int, noun: String = "events") -> String {
        let singular = noun.hasSuffix("s") ? String(noun.dropLast()) : noun
        return "\(count) new \(count == 1 ? singular : noun)"
    }
}

#Preview("TimelineRow · Dark") {
    PreviewPanel(scheme: .dark) { TimelineRowGallery() }
}

#Preview("TimelineRow · Light") {
    PreviewPanel(scheme: .light) { TimelineRowGallery() }
}

private struct TimelineRowGallery: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            TimelineRow(
                content: TimelineRowContent(
                    id: 1, time: "10:15:30", badgeType: "APPLY", badgeWord: BadgeWords.run,
                    summary: "Run started"))
            TurnDivider(turn: 1)
            TimelineRow(
                content: TimelineRowContent(
                    id: 2, time: "10:15:31", badgeType: "USER", badgeWord: "USER",
                    summary: "Fix the failing test"))
            TimelineRow(
                content: TimelineRowContent(
                    id: 3, time: "10:15:32", badgeType: "TOOL", badgeWord: "TOOL",
                    summary: "Bash {\"command\":\"swift test\"}", isRunning: true,
                    isIndented: true))
            TimelineRow(
                content: TimelineRowContent(
                    id: 4, time: "10:15:33", badgeType: "BLOCKED", badgeWord: "BLOCKED",
                    summary: "CONNECT evil.test:443", isError: true))
        }
        .frame(maxWidth: 520)
    }
}
