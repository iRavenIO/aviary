import SwiftUI

/// The sizes and the state logic of the sidebar: rows of 32 pt
/// with a line icon, and the rail of icons the closed sidebar keeps. The chosen place is fully
/// round on `chosen`, its name in semibold and its icon in `mark`: the only orange there.
enum SidebarRowMetrics {
    static let height = Tokens.RowHeight.sidebarRow
    static let railWidth = Tokens.RowHeight.sidebarRail
    static let radius = Tokens.Radius.capsule
    /// The place of an icon, so the names start at one line whatever the icon's own width.
    static let iconPlace = Tokens.SymbolSize.place
    static let railIconPlace = 20.0
    /// The round place around an icon of the rail that takes the hover and the selection.
    static let railCell = 34.0
    static let spacing = Tokens.Spacing.s
    // The space between two rows, as in the picture of the design.
    static let rowGap = 2.0
    static let horizontalPadding = Tokens.Spacing.s
    // The count under an icon of the rail, inside the icon's own place.
    static let railBadgePadding = 5.0

    /// The fill under a row or an icon that is not chosen: `quietHover` under the pointer. The
    /// selection's fill is drawn apart, so it can slide between rows.
    static func hoverToken(selected: Bool, hovered: Bool) -> String? {
        hovered && !selected ? "quietHover" : nil
    }

    /// The count as the narrow rail shows it: "99+" past two figures.
    static func railCount(_ badge: Int) -> String { badge > 99 ? "99+" : "\(badge)" }

    /// What VoiceOver reads for a row or an icon: the page's name, and the count with its word
    /// when there is one ("Runs, 2 active").
    static func accessibilityLabel(title: String, badge: Int, badgeWord: String = "active")
        -> String
    {
        badge > 0 ? "\(title), \(badge) \(badgeWord)" : title
    }
}

/// The fill of the chosen row. Its matched geometry makes it slide between rows of one
/// namespace; the animation is set by the list, so Reduce Motion leaves it still.
private struct SidebarSelectionFill: View {
    let id: String
    let namespace: Namespace.ID

    var body: some View {
        RoundedRectangle(cornerRadius: SidebarRowMetrics.radius, style: .continuous)
            .fill(Color.av.chosen)
            .matchedGeometryEffect(id: id, in: namespace)
    }
}

/// The line icon of a place: all in one size and one weight.
private struct SidebarIcon: View {
    let symbol: String
    let selected: Bool
    let place: Double

    var body: some View {
        LineIcon(symbol)
            .foregroundStyle(selected ? Color.av.mark : Color.av.textTertiary)
            .frame(width: place, height: place)
            .accessibilityHidden(true)
    }
}

/// How a sidebar row or an icon of the rail answers: the selection, the pointer and the keyboard focus.
/// The list is one stop of the keyboard and says which row has it: a row that read the focus by
/// itself would show the ring of the whole list.
private struct SidebarButtonStyle: ButtonStyle {
    let selected: Bool
    let focused: Bool
    let selectionID: String
    let namespace: Namespace.ID

    func makeBody(configuration: Configuration) -> some View {
        Look(configuration: configuration, style: self)
    }

    private struct Look: View {
        let configuration: Configuration
        let style: SidebarButtonStyle
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @State private var hovered = false

        var body: some View {
            let shape = RoundedRectangle(
                cornerRadius: SidebarRowMetrics.radius, style: .continuous)
            let hover = SidebarRowMetrics.hoverToken(
                selected: style.selected, hovered: hovered || configuration.isPressed)
            configuration.label
                .background {
                    ZStack {
                        shape.fill(hover.map { Color.av.named($0) } ?? Color.clear)
                        if style.selected {
                            SidebarSelectionFill(
                                id: style.selectionID, namespace: style.namespace)
                        }
                    }
                }
                // A plain button takes clicks only where something is drawn.
                .contentShape(shape)
                .cardFocusRing(style.focused, radius: SidebarRowMetrics.radius)
                .onHover { hovered = $0 }
                .animation(.av(Tokens.Motion.hover, reduceMotion: reduceMotion), value: hovered)
                .focusEffectDisabled()
        }
    }
}

/// One row of the open sidebar: a line icon, the page's name and an optional count.
/// The list that holds the rows owns the namespace and animates the selection.
public struct SidebarRow: View {
    let title: String
    let symbol: String
    let selected: Bool
    let badge: Int
    let badgeWord: String
    let note: String?
    let focused: Bool
    let namespace: Namespace.ID
    let action: () -> Void

    /// `badgeWord` says what the count counts, for VoiceOver: "active", "to review". `focused`
    /// draws the ring of the keyboard; the list that holds the rows has the focus. `note` is a
    /// short word at the end of the row, such as a time left.
    public init(
        title: String, symbol: String, selected: Bool, badge: Int = 0,
        badgeWord: String = "active", note: String? = nil, focused: Bool = false,
        namespace: Namespace.ID,
        action: @escaping () -> Void
    ) {
        self.title = title
        self.symbol = symbol
        self.selected = selected
        self.badge = badge
        self.badgeWord = badgeWord
        self.note = note
        self.focused = focused
        self.namespace = namespace
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            HStack(spacing: SidebarRowMetrics.spacing) {
                SidebarIcon(
                    symbol: symbol, selected: selected, place: SidebarRowMetrics.iconPlace)
                Text(title)
                    .avTextStyle(selected ? "bodyStrong" : "body")
                    .foregroundStyle(selected ? Color.av.textPrimary : Color.av.textSecondary)
                    .lineLimit(1)
                    // A label is never cut: the sidebar
                    // shows as the rail when the window has no room for it.
                    .fixedSize()
                Spacer(minLength: 0)
                if let end = note ?? (badge > 0 ? "\(badge)" : nil) {
                    Text(verbatim: end)
                        .avTextStyle("caption")
                        .monospacedDigit()
                        .foregroundStyle(Color.av.textSecondary)
                }
            }
            .padding(.leading, SidebarRowMetrics.horizontalPadding)
            .padding(.trailing, Tokens.Spacing.m)
            .frame(height: SidebarRowMetrics.height)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(
            SidebarButtonStyle(
                selected: selected, focused: focused, selectionID: "sidebar-selection",
                namespace: namespace)
        )
        .focusable(false)
        .padding(.vertical, SidebarRowMetrics.rowGap / 2)
        .accessibilityLabel(
            SidebarRowMetrics.accessibilityLabel(title: title, badge: badge, badgeWord: badgeWord)
        )
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }
}

/// One place of the closed sidebar's rail: its icon alone, its name as the tooltip and the
/// accessibility label, and its count under the icon, inside the same place.
public struct SidebarRailItem: View {
    let title: String
    let symbol: String
    let selected: Bool
    let badge: Int
    let badgeWord: String
    let focused: Bool
    let namespace: Namespace.ID
    let action: () -> Void

    public init(
        title: String, symbol: String, selected: Bool, badge: Int = 0,
        badgeWord: String = "active", focused: Bool = false, namespace: Namespace.ID,
        action: @escaping () -> Void
    ) {
        self.title = title
        self.symbol = symbol
        self.selected = selected
        self.badge = badge
        self.badgeWord = badgeWord
        self.focused = focused
        self.namespace = namespace
        self.action = action
    }

    public var body: some View {
        let label = SidebarRowMetrics.accessibilityLabel(
            title: title, badge: badge, badgeWord: badgeWord)
        Button(action: action) {
            VStack(spacing: 0) {
                SidebarIcon(
                    symbol: symbol, selected: selected, place: SidebarRowMetrics.railIconPlace)
                if badge > 0 { count }
            }
            .padding(.vertical, badge > 0 ? SidebarRowMetrics.railBadgePadding : 0)
            .frame(width: SidebarRowMetrics.railCell)
            .frame(minHeight: SidebarRowMetrics.railCell)
            // The place is never squeezed, or the icon would stand out of the selection.
            .fixedSize(horizontal: false, vertical: true)
        }
        .buttonStyle(
            SidebarButtonStyle(
                selected: selected, focused: focused, selectionID: "sidebar-rail-selection",
                namespace: namespace)
        )
        .focusable(false)
        .help(label)
        .accessibilityLabel(label)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }

    /// The count, quiet as beside a name.
    private var count: some View {
        Text(verbatim: SidebarRowMetrics.railCount(badge))
            .avTextStyle("caption")
            .monospacedDigit()
            .foregroundStyle(Color.av.textSecondary)
            .fixedSize()
            .accessibilityHidden(true)
    }
}

/// The name of a group of the sidebar, small.
public struct SidebarGroupHeader: View {
    let title: String

    public init(_ title: String) { self.title = title }

    public var body: some View {
        Text(title)
            .avTextStyle("section")
            .foregroundStyle(Color.av.textTertiary)
            .padding(.horizontal, SidebarRowMetrics.horizontalPadding)
            .padding(.top, Tokens.Spacing.m)
            .padding(.bottom, Tokens.Spacing.xs)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityAddTraits(.isHeader)
    }
}

#Preview("SidebarRow · Dark") {
    PreviewPanel(scheme: .dark) { SidebarRowGallery() }
}

#Preview("SidebarRow · Light") {
    PreviewPanel(scheme: .light) { SidebarRowGallery() }
}

private struct SidebarRowGallery: View {
    @Namespace private var namespace
    @Namespace private var rail

    var body: some View {
        HStack(alignment: .top) {
            VStack(spacing: 0) {
                SidebarGroupHeader("Work")
                SidebarRow(
                    title: "Dashboard", symbol: "square.grid.2x2", selected: false,
                    namespace: namespace
                ) {}
                SidebarRow(
                    title: "Runs", symbol: "play.circle", selected: true, badge: 2,
                    namespace: namespace
                ) {}
            }
            .frame(width: 220)
            VStack {
                SidebarRailItem(
                    title: "Runs", symbol: "play.circle", selected: true, badge: 2,
                    namespace: rail
                ) {}
                SidebarRailItem(
                    title: "Images", symbol: "shippingbox", selected: false, namespace: rail
                ) {}
            }
            .frame(width: SidebarRowMetrics.railWidth)
        }
        .padding(Tokens.Spacing.m)
        .background(Color.av.bgSidebar)
    }
}
