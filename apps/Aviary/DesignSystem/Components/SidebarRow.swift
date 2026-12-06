import SwiftUI

/// The sizes and the state logic of the refreshed sidebar (design refresh plan, section 3.2,
/// ruling G2 of the premium plan): rows of 32 pt with a coloured tile, and the rail of tiles
/// the closed sidebar keeps.
enum SidebarRowMetrics {
    static let height = Tokens.RowHeight.sidebarRow
    static let railWidth = Tokens.RowHeight.sidebarRail
    static let radius = Tokens.Radius.row
    static let tileSize = IconTile.Size.small
    static let railTileSize = IconTile.Size.small
    /// The square around a tile of the rail that takes the hover and the selection fill.
    static let railCell = 34.0
    static let spacing = Tokens.Spacing.s
    static let horizontalPadding = Tokens.Spacing.s
    // Spec is silent: the dot that says the rail's Runs tile has active runs.
    static let badgeDot = 8.0
    static let badgeDotEdge = 1.5

    /// The fill under a row or a tile: `selection` when chosen, `rowHover` under the pointer.
    /// The selection's fill is drawn apart, so it can slide between rows.
    static func hoverToken(selected: Bool, hovered: Bool) -> String? {
        hovered && !selected ? "rowHover" : nil
    }

    /// What VoiceOver reads for a row or a tile: the page's name, and the count when there is
    /// one ("Runs, 2 active").
    static func accessibilityLabel(title: String, badge: Int) -> String {
        badge > 0 ? "\(title), \(badge) active" : title
    }
}

/// The fill of the chosen row. Its matched geometry makes it slide between rows of one
/// namespace; the animation is set by the list, so Reduce Motion leaves it still.
private struct SidebarSelectionFill: View {
    let id: String
    let namespace: Namespace.ID

    var body: some View {
        RoundedRectangle(cornerRadius: SidebarRowMetrics.radius, style: .continuous)
            .fill(Color.av.selection)
            .matchedGeometryEffect(id: id, in: namespace)
    }
}

/// The hover and the selection fill behind a sidebar row or a rail tile.
private struct SidebarRowFill: ViewModifier {
    let selected: Bool
    let selectionID: String
    let namespace: Namespace.ID
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: SidebarRowMetrics.radius, style: .continuous)
        let hover = SidebarRowMetrics.hoverToken(selected: selected, hovered: hovered)
        content
            .background {
                ZStack {
                    shape.fill(hover.map { Color.av.named($0) } ?? Color.clear)
                    if selected {
                        SidebarSelectionFill(id: selectionID, namespace: namespace)
                    }
                }
            }
            // A plain button takes clicks only where something is drawn.
            .contentShape(shape)
            .onHover { hovered = $0 }
            .animation(.av(Tokens.Motion.hover, reduceMotion: reduceMotion), value: hovered)
    }
}

/// One row of the open sidebar: a small coloured tile, the page's name and an optional count.
/// The list that holds the rows owns the namespace and animates the selection.
public struct SidebarRow: View {
    let title: String
    let symbol: String
    let tint: CategoryTint
    let selected: Bool
    let badge: Int
    let namespace: Namespace.ID
    let action: () -> Void

    public init(
        title: String, symbol: String, tint: CategoryTint, selected: Bool, badge: Int = 0,
        namespace: Namespace.ID, action: @escaping () -> Void
    ) {
        self.title = title
        self.symbol = symbol
        self.tint = tint
        self.selected = selected
        self.badge = badge
        self.namespace = namespace
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            HStack(spacing: SidebarRowMetrics.spacing) {
                IconTile(symbol: symbol, tint: tint, size: SidebarRowMetrics.tileSize)
                Text(title)
                    .avTextStyle(selected ? "bodyStrong" : "body")
                    .foregroundStyle(selected ? Color.av.textPrimary : Color.av.textSecondary)
                    .lineLimit(1)
                    // A label is never cut (owner's review of 6 December 2026): the sidebar
                    // shows as the rail when the window has no room for it.
                    .fixedSize()
                Spacer(minLength: 0)
                if badge > 0 {
                    Text("\(badge)")
                        .avTextStyle("caption")
                        .foregroundStyle(Color.av.textSecondary)
                }
            }
            .padding(.horizontal, SidebarRowMetrics.horizontalPadding)
            .frame(height: SidebarRowMetrics.height)
            .frame(maxWidth: .infinity, alignment: .leading)
            .modifier(
                SidebarRowFill(
                    selected: selected, selectionID: "sidebar-selection", namespace: namespace))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(SidebarRowMetrics.accessibilityLabel(title: title, badge: badge))
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }
}

/// One tile of the closed sidebar's rail: the page's tile alone, its name as the tooltip and
/// the accessibility label, and a dot when the page has a count.
public struct SidebarRailTile: View {
    let title: String
    let symbol: String
    let tint: CategoryTint
    let selected: Bool
    let badge: Int
    let namespace: Namespace.ID
    let action: () -> Void

    public init(
        title: String, symbol: String, tint: CategoryTint, selected: Bool, badge: Int = 0,
        namespace: Namespace.ID, action: @escaping () -> Void
    ) {
        self.title = title
        self.symbol = symbol
        self.tint = tint
        self.selected = selected
        self.badge = badge
        self.namespace = namespace
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            IconTile(symbol: symbol, tint: tint, size: SidebarRowMetrics.railTileSize)
                .overlay(alignment: .topTrailing) {
                    if badge > 0 {
                        Circle()
                            .fill(Color.av.accent)
                            .overlay(
                                Circle().strokeBorder(
                                    Color.av.bgWindow, lineWidth: SidebarRowMetrics.badgeDotEdge)
                            )
                            .frame(
                                width: SidebarRowMetrics.badgeDot,
                                height: SidebarRowMetrics.badgeDot
                            )
                            .offset(
                                x: SidebarRowMetrics.badgeDot / 2,
                                y: -SidebarRowMetrics.badgeDot / 2)
                    }
                }
                .frame(width: SidebarRowMetrics.railCell, height: SidebarRowMetrics.railCell)
                .modifier(
                    SidebarRowFill(
                        selected: selected, selectionID: "sidebar-rail-selection",
                        namespace: namespace))
        }
        .buttonStyle(.plain)
        .help(title)
        .accessibilityLabel(SidebarRowMetrics.accessibilityLabel(title: title, badge: badge))
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }
}

/// The header of a group of the sidebar, small and in upper case.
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
                    title: "Dashboard", symbol: "square.grid.2x2", tint: .violet, selected: false,
                    namespace: namespace
                ) {}
                SidebarRow(
                    title: "Runs", symbol: "play.circle", tint: .teal, selected: true, badge: 2,
                    namespace: namespace
                ) {}
            }
            .frame(width: 220)
            VStack {
                SidebarRailTile(
                    title: "Runs", symbol: "play.circle", tint: .teal, selected: true, badge: 2,
                    namespace: rail
                ) {}
                SidebarRailTile(
                    title: "Images", symbol: "shippingbox", tint: .blue, selected: false,
                    namespace: rail
                ) {}
            }
            .frame(width: SidebarRowMetrics.railWidth)
        }
    }
}
