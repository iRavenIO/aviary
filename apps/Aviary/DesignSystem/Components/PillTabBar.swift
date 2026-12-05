import SwiftUI

/// One tab of a `PillTabBar`: an SF Symbol and a label.
public struct PillTab<ID: Hashable & Sendable>: Identifiable, Sendable {
    public let id: ID
    public let title: String
    public let symbol: String

    public init(id: ID, title: String, symbol: String) {
        self.id = id
        self.title = title
        self.symbol = symbol
    }
}

/// The sizes a pill tab bar reads (design refresh plan, section 3.1).
enum PillTabBarMetrics {
    static let radius = Tokens.Radius.tabPill
    static let trackPadding = Tokens.Spacing.xs
    static let tabSpacing = Tokens.Spacing.xs
    static let tabHorizontalPadding = Tokens.Spacing.m
    static let tabVerticalPadding = Tokens.Spacing.xs + ComponentMetrics.tightPadding
    static let trackBorder = 1.0
    static let selectionDuration = Tokens.Motion.hover

    /// The place of the selected tab, or nil when the selection names no tab.
    static func selectedIndex<ID: Hashable & Sendable>(_ tabs: [PillTab<ID>], selection: ID)
        -> Int?
    {
        tabs.firstIndex { $0.id == selection }
    }
}

/// A capsule track holding icon-and-label tabs (4.6); the selected tab is an accentSelected
/// pill that slides to the chosen tab (design refresh plan, section 3.1), and stands still
/// with Reduce Motion.
public struct PillTabBar<ID: Hashable & Sendable>: View {
    let tabs: [PillTab<ID>]
    @Binding var selection: ID
    @Namespace private var pill
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(tabs: [PillTab<ID>], selection: Binding<ID>) {
        self.tabs = tabs
        self._selection = selection
    }

    public var body: some View {
        HStack(spacing: PillTabBarMetrics.tabSpacing) {
            ForEach(tabs) { tab in
                PillTabItem(
                    tab: tab, selected: tab.id == selection, namespace: pill
                ) {
                    selection = tab.id
                }
            }
        }
        .padding(PillTabBarMetrics.trackPadding)
        .background(Color.av.bgCard, in: Capsule())
        .overlay(
            Capsule().strokeBorder(Color.av.separator, lineWidth: PillTabBarMetrics.trackBorder)
        )
        .animation(
            .av(PillTabBarMetrics.selectionDuration, reduceMotion: reduceMotion), value: selection)
    }
}

private struct PillTabItem<ID: Hashable & Sendable>: View {
    let tab: PillTab<ID>
    let selected: Bool
    let namespace: Namespace.ID
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: PillTabBarMetrics.radius, style: .continuous)
        Button(action: action) {
            HStack(spacing: Tokens.Spacing.xs) {
                Image(systemName: tab.symbol)
                    .font(.system(size: ComponentMetrics.tabSymbolSize))
                Text(tab.title).font(Font.av(Tokens.textStyle("body")))
            }
            .foregroundStyle(selected ? Color.av.textPrimary : Color.av.textSecondary)
            .padding(.horizontal, PillTabBarMetrics.tabHorizontalPadding)
            .padding(.vertical, PillTabBarMetrics.tabVerticalPadding)
            .background {
                if selected {
                    shape.fill(Color.av.accentSelected)
                        .matchedGeometryEffect(id: "selection", in: namespace)
                } else if hovered {
                    shape.fill(Color.av.rowHover)
                }
            }
            // The whole pill takes the click. Without this a plain button takes it only
            // on the drawn parts, so a click between the icon and the label, or in the
            // padding of a tab that is not selected, did nothing.
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .animation(.av(Tokens.Motion.hover, reduceMotion: reduceMotion), value: hovered)
        .accessibilityLabel(tab.title)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }
}

#Preview("PillTabBar · Dark") {
    PreviewPanel(scheme: .dark) { PillTabBarGallery() }
}

#Preview("PillTabBar · Light") {
    PreviewPanel(scheme: .light) { PillTabBarGallery() }
}

private struct PillTabBarGallery: View {
    @State private var selection = "Timeline"

    var body: some View {
        PillTabBar(
            tabs: Tokens.Icons.runTabs.map {
                PillTab(id: $0.item, title: $0.item, symbol: $0.symbol)
            },
            selection: $selection)
    }
}
