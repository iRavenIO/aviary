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
    /// The lines shown when the row is expanded.
    public let details: [KeyValueRow]

    public init(
        id: Int, time: String, badgeType: String, badgeWord: String, summary: String,
        isError: Bool = false, isRunning: Bool = false, trust: TrustGlyph = .hostObserved,
        details: [KeyValueRow] = []
    ) {
        self.id = id
        self.time = time
        self.badgeType = badgeType
        self.badgeWord = badgeWord
        self.summary = summary
        self.isError = isError
        self.isRunning = isRunning
        self.trust = trust
        self.details = details
    }

    /// The details as `key: value` lines, for the Copy button.
    public var detailsText: String {
        details.map { "\($0.key): \($0.value)" }.joined(separator: "\n")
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
/// the trust glyph at the right edge. A click expands the row in place and shows its fields in a
/// key and value table with Copy.
public struct TimelineRow: View {
    /// The tallest an expanded row grows before it scrolls (spec 5.5).
    public static let maxExpandedHeight = 400.0
    static let timeWidth = 64.0

    let content: TimelineRowContent
    let isExpanded: Bool
    let onToggle: () -> Void
    let onCopy: (String) -> Void

    public init(
        content: TimelineRowContent, isExpanded: Bool = false, onToggle: @escaping () -> Void = {},
        onCopy: @escaping (String) -> Void = { _ in }
    ) {
        self.content = content
        self.isExpanded = isExpanded
        self.onToggle = onToggle
        self.onCopy = onCopy
    }

    private var type: TimelineType {
        Tokens.timelineType(word: content.badgeType) ?? Tokens.timelineTypes[0]
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: onToggle) { line }
                .buttonStyle(.plain)
                .accessibilityLabel(spoken)
                .accessibilityHint(isExpanded ? "Collapses the row" : "Shows the fields")
                .accessibilityAddTraits(isExpanded ? [.isButton, .isSelected] : .isButton)
            if isExpanded { expanded }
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
            Text(verbatim: content.summary)
                .font(Font.av(Tokens.textStyle("body")))
                .foregroundStyle(content.isError ? Color.av.errorWord : Color.av.textPrimary)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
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

    private var expanded: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            AvScroll {
                KeyValueTable(rows: content.details)
            }
            .frame(maxHeight: Self.maxExpandedHeight)
            HStack {
                Button("Copy") { onCopy(content.detailsText) }
                    .controlSize(.small)
                    .accessibilityLabel("Copy the fields of this event")
                Spacer(minLength: 0)
            }
        }
        .padding(Tokens.Spacing.s)
        .background(Color.av.bgCard, in: RoundedRectangle(cornerRadius: Tokens.Radius.pill))
        .padding(.bottom, Tokens.Spacing.xs)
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

/// A lazy list of rows that follows the newest row while it is scrolled to the bottom, and shows
/// the pill "N new events" when it is scrolled up.
public struct FollowingList<Content: View>: View {
    static var bottomId: String { "aviary.following.bottom" }

    let lastId: Int?
    let newCount: Int
    let noun: String
    let onFollowing: (Bool) -> Void
    let content: Content
    @State private var following = true
    @Environment(\.avStaticLayout) private var staticLayout

    public init(
        lastId: Int?, newCount: Int, noun: String = "events",
        onFollowing: @escaping (Bool) -> Void, @ViewBuilder content: () -> Content
    ) {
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
                .onChange(of: lastId) {
                    if following { proxy.scrollTo(Self.bottomId, anchor: .bottom) }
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
    @State private var open = 2

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            TimelineRow(
                content: TimelineRowContent(
                    id: 1, time: "10:15:30", badgeType: "APPLY", badgeWord: BadgeWords.run,
                    summary: "Run started"))
            TimelineRow(
                content: TimelineRowContent(
                    id: 2, time: "10:15:31", badgeType: "NET", badgeWord: "NET",
                    summary: "GET registry.npmjs.org/express · 200 · 1.2 MB",
                    trust: .agentSentHostSeen,
                    details: [KeyValueRow(key: "host", value: "registry.npmjs.org")]),
                isExpanded: open == 2, onToggle: { open = open == 2 ? 0 : 2 })
            TimelineRow(
                content: TimelineRowContent(
                    id: 3, time: "10:15:32", badgeType: "BLOCKED", badgeWord: "BLOCKED",
                    summary: "CONNECT evil.test:443", isError: true))
        }
        .frame(maxWidth: 520)
    }
}
