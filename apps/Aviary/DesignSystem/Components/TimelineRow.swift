import SwiftUI

/// What one Timeline row shows. The text is plain: it may come from the guest, so it is never
/// read as markup or as a link.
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

private struct WideListKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// True in a list that has room for the source of each row in words. The list measures its
    /// own width once, so no row measures anything.
    var avWideList: Bool {
        get { self[WideListKey.self] }
        set { self[WideListKey.self] = newValue }
    }
}

/// The columns of a Timeline row, the same for every row, so nothing is measured per row.
enum TimelineColumns {
    /// The icon of the source, and with it the words where the list is wide enough.
    static let sourceIcon = Tokens.Spacing.l
    static let source = 2 * Tokens.Spacing.xxxl + Tokens.Spacing.xl + Tokens.Spacing.xs
    /// The narrowest list that shows the source in words: under it the text of the row, which is
    /// what the person reads, would keep less than twice its badge.
    static let wideList = 560.0
}

/// How a row of the log answers the pointer and the keyboard: a quiet ground under the pointer
/// and the focus ring. The ring stands inside, because the rows touch each other.
struct LogRowButtonStyle: ButtonStyle {
    /// Drawn as under the pointer from the start: a picture has no pointer.
    var hovered = false
    var selected = false

    static let focusRingWidth = 2.0

    func makeBody(configuration: Configuration) -> some View {
        LogRowBody(configuration: configuration, drawnHovered: hovered, selected: selected)
    }
}

private struct LogRowBody: View {
    let configuration: ButtonStyleConfiguration
    let drawnHovered: Bool
    let selected: Bool
    @Environment(\.isFocused) private var focused
    @State private var hovered = false

    private var ground: Color {
        if selected || configuration.isPressed { return Color.av.chosen }
        return hovered || drawnHovered ? Color.av.rowHover : Color.clear
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Tokens.Radius.row, style: .continuous)
        configuration.label
            .background(ground)
            .clipShape(shape)
            .overlay {
                if focused {
                    shape.strokeBorder(
                        Color.av.focusRing, lineWidth: LogRowButtonStyle.focusRingWidth)
                }
            }
            .contentShape(Rectangle())
            .onHover { hovered = $0 }
            .focusEffectDisabled()
    }
}

extension View {
    /// The focus ring of a part of the log that is not a button: 2 pt wide, 2 pt away, for a part
    /// whose corners have `radius`.
    func logFocusRing(_ shown: Bool, radius: Double) -> some View {
        let width = LogRowButtonStyle.focusRingWidth
        return overlay {
            if shown {
                RoundedRectangle(cornerRadius: radius + 2 * width, style: .continuous)
                    .strokeBorder(Color.av.focusRing, lineWidth: width)
                    .padding(-2 * width)
                    .allowsHitTesting(false)
            }
        }
    }
}

/// The time rail at the left of the Timeline and the Network table: the time in
/// the code font, whose figures have one width, then a thin vertical line through the list with a
/// small mark per row. The time is left out when the row above shows the same second.
public struct TimeRail: View {
    /// The column of the time, wider than `HH:mm:ss` needs, so it is never cut.
    static let timeWidth = 72.0
    static let lineWidth = 16.0
    /// The width of the rail: the time, and the line with the same room at both sides.
    public static let width = timeWidth + lineWidth
    static let markSize = 5.0

    let time: String?

    /// - Parameter time: nil when the row above has the same second.
    public init(time: String?) { self.time = time }

    public var body: some View {
        HStack(spacing: 0) {
            Text(verbatim: time ?? "")
                .font(Font.av(Tokens.textStyle("mono")))
                .foregroundStyle(Color.av.textSecondary)
                .lineLimit(1)
                .fixedSize()
                .frame(maxWidth: .infinity, alignment: .leading)
            ZStack {
                Rectangle().fill(Color.av.separator).frame(width: 1)
                Circle()
                    .fill(Color.av.textTertiary)
                    .frame(width: Self.markSize, height: Self.markSize)
            }
            .frame(width: Self.lineWidth)
            .frame(maxHeight: .infinity)
            .accessibilityHidden(true)
        }
        .frame(width: Self.width)
    }

    /// The rail without a mark, for a line between rows such as a turn divider.
    public static var line: some View {
        HStack(spacing: 0) {
            Spacer(minLength: 0)
            Rectangle().fill(Color.av.separator).frame(width: 1)
                .frame(width: lineWidth)
                .frame(maxHeight: .infinity)
        }
        .frame(width: width)
        .accessibilityHidden(true)
    }

    /// The ids of the rows whose time is the same second as the row just above them, in the
    /// order shown; their rail shows no time.
    public static func repeatedTimes(_ rows: [(id: Int, time: String)]) -> Set<Int> {
        var out: Set<Int> = []
        var previous: String?
        for row in rows {
            if row.time == previous { out.insert(row.id) }
            previous = row.time
        }
        return out
    }
}

/// Who a row comes from, as the row shows it: an icon, and a few words where there is room. The
/// full sentence is `TrustGlyph.spokenText`.
extension TrustGlyph {
    var rowSymbol: String { symbol ?? "desktopcomputer" }

    var rowWords: String {
        switch self {
        case .hostObserved: "Seen by the Mac"
        case .guestReported: "Seen in the VM"
        case .guestReportedWhileRoot: "Agent had root"
        case .agentReported: "Told by the agent"
        case .agentSentHostSeen: "Sent by the agent"
        }
    }

    var rowHelp: String { spokenText ?? "Seen by the Mac" }

}

extension TimelineRowContent {
    /// The text of an error is as plain as any other; the icon before it says the error. A badge
    /// that is an alarm already says it in a word.
    var showsErrorIcon: Bool {
        isError && Tokens.timelineType(word: badgeType)?.isAlarm != true
    }
}

/// One Timeline row: 30 pt high, the time rail, the type badge, a one-line summary,
/// the duration and the source at the right edge. The summary takes all the room up to 12 pt
/// before what stands right of it. The full summary shows on hover, and in the row's window, which a
/// click opens.
public struct TimelineRow: View {
    static let timeWidth = TimeRail.width
    /// How far the words of a tool row are moved in under its answer.
    static let indent = 20.0

    let content: TimelineRowContent
    /// False when the row above shows the same second.
    let showsTime: Bool
    let onOpen: () -> Void
    /// Selects the turn of the row on the lanes; also an accessibility action.
    let onSelectTurn: (() -> Void)?
    @Environment(\.avWideList) private var wide

    public init(
        content: TimelineRowContent, showsTime: Bool = true, onOpen: @escaping () -> Void = {},
        onSelectTurn: (() -> Void)? = nil
    ) {
        self.content = content
        self.showsTime = showsTime
        self.onOpen = onOpen
        self.onSelectTurn = onSelectTurn
    }

    private var type: TimelineType {
        Tokens.timelineType(word: content.badgeType) ?? Tokens.timelineTypes[0]
    }

    public var body: some View {
        Button(action: onOpen) { line }
            .buttonStyle(LogRowButtonStyle())
            .accessibilityLabel(Self.spoken(content))
            .accessibilityHint("Opens the details of this event")
            .accessibilityAddTraits(.isButton)
            .accessibilityActions {
                if let onSelectTurn { Button("Select this turn", action: onSelectTurn) }
            }
    }

    /// Everything the row shows, in the order it is read.
    nonisolated static func spoken(_ content: TimelineRowContent) -> String {
        var parts = [content.time, content.badgeWord.lowercased()]
        if content.showsErrorIcon { parts.append("error") }
        parts.append(content.summary)
        if content.isRunning {
            parts.append("running")
        } else if let duration = content.durationText {
            parts.append("took \(duration)")
        }
        let trust = content.trust.spokenText.map { ". \($0)" } ?? ""
        return parts.joined(separator: ", ") + trust
    }

    private var line: some View {
        HStack(spacing: Tokens.Spacing.s) {
            TimeRail(time: showsTime ? content.time : nil)
            badge
            // The badges stand in one column; only the words of a step are moved in.
            if content.isIndented {
                Color.clear.frame(width: Self.indent - Tokens.Spacing.s, height: 1)
            }
            if content.showsErrorIcon {
                LineIcon(Tokens.Icons.State.failed.symbol)
                    .foregroundStyle(Color.av.errorWord)
            }
            Text(verbatim: content.summary)
                .font(Font.av(Tokens.textStyle("body")))
                .foregroundStyle(Color.av.textPrimary)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
                .help(content.summary)
            if let ending = content.isRunning ? "Running" : content.durationText {
                Text(verbatim: ending)
                    .font(Font.av(Tokens.textStyle("caption")).monospacedDigit())
                    .foregroundStyle(Color.av.textSecondary)
                    .lineLimit(1)
                    .fixedSize()
                    .padding(.leading, Tokens.Spacing.xs)
            }
            source.padding(.leading, Tokens.Spacing.xs)
        }
        .padding(.horizontal, Tokens.Spacing.s)
        .frame(height: Tokens.RowHeight.timeline)
    }

    /// The badge of the row's type. A note of the agent itself stands on the ground of `slate`, the
    /// quietest kind.
    private var badge: some View {
        TypeBadge(
            content.isQuiet ? Tokens.timelineType(word: "SYSTEM") ?? type : type,
            word: content.badgeWord)
    }

    private var source: some View {
        HStack(spacing: Tokens.Spacing.xs) {
            LineIcon(content.trust.rowSymbol)
                .foregroundStyle(Color.av.textTertiary)
                .frame(width: TimelineColumns.sourceIcon)
            if wide {
                Text(verbatim: content.trust.rowWords)
                    .font(Font.av(Tokens.textStyle("caption")))
                    .foregroundStyle(Color.av.textSecondary)
                    .lineLimit(1)
            }
        }
        .frame(
            width: wide ? TimelineColumns.source : TimelineColumns.sourceIcon, alignment: .leading
        )
        .help(content.trust.rowHelp)
    }
}

/// The line "Turn N" where the turn of the steps changes.
public struct TurnDivider: View {
    let turn: Int

    public init(turn: Int) { self.turn = turn }

    public var body: some View {
        HStack(spacing: Tokens.Spacing.s) {
            // As far in as the rows of both lists, so the rail runs on.
            TimeRail.line.padding(.leading, Tokens.Spacing.s)
            HStack(spacing: Tokens.Spacing.s) {
                Text(verbatim: "Turn \(turn)")
                    .font(Font.av(Tokens.textStyle("section")))
                    .foregroundStyle(Color.av.textSecondary)
                    .fixedSize()
                Rectangle().fill(Color.av.separator).frame(height: 1)
            }
            .padding(.top, Tokens.Spacing.s)
        }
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

/// The rule that decides whether a live list still follows its newest row: it does
/// while the view is at the bottom, and it stops as soon as the person scrolls up. The list never
/// moves by itself when the person is not at the bottom.
public enum ScrollFollow {
    /// How many points from the end still count as the bottom.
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

    // Newest first: the Timeline and the Network table follow at the top.

    public static func isAtTop(_ m: ScrollMetrics) -> Bool {
        m.content <= m.viewport + slack || m.offset <= slack
    }

    /// Whether a list that follows at the top still follows after `current`. Rows inserted
    /// above a list that was at the top can move the offset down by at most what the content
    /// grew (the list keeps its reading place); that is not the person scrolling down.
    public static func followsAtTop(from previous: ScrollMetrics, to current: ScrollMetrics)
        -> Bool
    {
        if isAtTop(current) { return true }
        let grew = current.content - previous.content
        return grew > 0 && isAtTop(previous) && current.offset - previous.offset <= grew + slack
    }

    /// Whether the list must scroll back to the top after `current`: it follows, a new row
    /// may move it, and it is no longer at the top.
    public static func returnsToTop(
        from previous: ScrollMetrics, to current: ScrollMetrics, follows: Bool
    ) -> Bool {
        follows && followsAtTop(from: previous, to: current) && !isAtTop(current)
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

/// A lazy list of rows, newest first, that follows the newest row while it is
/// scrolled to the top, and shows the pill "N new events" with an upward arrow when it is
/// scrolled down. Rows that arrive while the person reads further down leave the reading place
/// where it is: the list keeps the row at its top edge in place (`scrollPosition(id:)`).
public struct FollowingList<Content: View>: View {
    static var topId: String { "aviary.following.top" }

    let newestId: Int?
    let newCount: Int
    let noun: String
    let onFollowing: (Bool) -> Void
    let scrollRequest: ScrollRequest?
    /// Whether a new row scrolls the list to the top. It does not while a range is selected.
    let follows: Bool
    let content: Content
    @State private var following = true
    /// The row at the top edge, kept in place when rows are inserted above it.
    @State private var anchor: AnyHashable?
    @State private var wide = false
    @Environment(\.avStaticLayout) private var staticLayout

    public init(
        newestId: Int?, newCount: Int, noun: String = "events",
        scrollRequest: ScrollRequest? = nil, follows: Bool = true,
        onFollowing: @escaping (Bool) -> Void, @ViewBuilder content: () -> Content
    ) {
        self.scrollRequest = scrollRequest
        self.follows = follows
        self.newestId = newestId
        self.newCount = newCount
        self.noun = noun
        self.onFollowing = onFollowing
        self.content = content()
    }

    public var body: some View {
        if staticLayout {
            // A picture is drawn in one pass, so the width is read in place.
            GeometryReader { proxy in
                VStack(alignment: .leading, spacing: 0) { content }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .environment(\.avWideList, proxy.size.width >= TimelineColumns.wideList)
            }
        } else {
            live
                .environment(\.avWideList, wide)
                .onGeometryChange(
                    for: Bool.self, of: { $0.size.width >= TimelineColumns.wideList },
                    action: { wide = $0 })
        }
    }

    private var live: some View {
        ScrollViewReader { proxy in
            ZStack(alignment: .top) {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        Color.clear.frame(height: 1).id(Self.topId)
                        content
                    }
                    .scrollTargetLayout()
                }
                .defaultScrollAnchor(.top)
                .scrollPosition(id: $anchor, anchor: .top)
                .onScrollGeometryChange(
                    for: ScrollMetrics.self,
                    of: {
                        ScrollMetrics(
                            offset: $0.contentOffset.y, viewport: $0.containerSize.height,
                            content: $0.contentSize.height)
                    },
                    action: { old, new in
                        if ScrollFollow.returnsToTop(from: old, to: new, follows: follows) {
                            proxy.scrollTo(Self.topId, anchor: .top)
                        }
                        let next =
                            follows
                            ? ScrollFollow.followsAtTop(from: old, to: new)
                            : ScrollFollow.isAtTop(new)
                        if next != following {
                            following = next
                            onFollowing(next)
                        }
                    }
                )
                .onAppear { proxy.scrollTo(Self.topId, anchor: .top) }
                .onChange(of: scrollRequest) {
                    if let id = scrollRequest?.id { proxy.scrollTo(id, anchor: .center) }
                }
                .onChange(of: newestId) {
                    if following && follows { proxy.scrollTo(Self.topId, anchor: .top) }
                }
                if !following && newCount > 0 {
                    Button {
                        following = true
                        onFollowing(true)
                        proxy.scrollTo(Self.topId, anchor: .top)
                    } label: {
                        Label(
                            FollowingList.pillText(newCount, noun: noun), systemImage: "arrow.up"
                        )
                    }
                    .buttonStyle(.primaryPill)
                    .padding(.top, Tokens.Spacing.s)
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
                    summary: "Bash: swift test", isRunning: true,
                    isIndented: true))
            TimelineRow(
                content: TimelineRowContent(
                    id: 4, time: "10:15:33", badgeType: "BLOCKED", badgeWord: "BLOCKED",
                    summary: "CONNECT evil.test:443", isError: true))
        }
        .frame(maxWidth: 520)
    }
}

/// The line at the end of a list paged by turn, while older turns are left.
public struct OlderTurnLine: View {
    public init() {}

    public var body: some View {
        HStack(spacing: Tokens.Spacing.s) {
            ProgressView().controlSize(.small)
            Text("Loading the turn before…")
                .font(Font.av(Tokens.textStyle("caption")))
                .foregroundStyle(Color.av.textSecondary)
        }
        .frame(maxWidth: .infinity, alignment: .center)
        .padding(.vertical, Tokens.Spacing.s)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Loading the turn before")
    }
}
