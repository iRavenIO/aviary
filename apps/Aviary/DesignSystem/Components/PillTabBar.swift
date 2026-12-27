import SwiftUI

/// One tab of a `PillTabBar`: an SF Symbol, a label and, where the tab holds things to count, how
/// many. A count of nil or 0 shows none.
public struct PillTab<ID: Hashable & Sendable>: Identifiable, Sendable {
    public let id: ID
    public let title: String
    public let symbol: String
    public let count: Int?

    public init(id: ID, title: String, symbol: String, count: Int? = nil) {
        self.id = id
        self.title = title
        self.symbol = symbol
        self.count = count
    }

    var countText: String? {
        guard let count, count > 0 else { return nil }
        return count.formatted()
    }

    /// The name for VoiceOver and under the pointer: "Changes, 2".
    var spokenTitle: String { countText.map { "\(title), \($0)" } ?? title }
}

/// The sizes a pill tab bar reads.
enum PillTabBarMetrics {
    static let radius = Tokens.Radius.tabPill
    static let trackPadding = Tokens.Spacing.xs
    static let tabSpacing = Tokens.Spacing.xs
    static let tabHorizontalPadding = Tokens.Spacing.m
    /// The pill as it is drawn. The click takes the height of the track, 36 pt.
    static let tabHeight = Tokens.Control.height - Tokens.Spacing.xs
    static let trackBorder = 1.0
    static let selectionDuration = Tokens.Motion.hover
    /// The first tabs of a page are the ones it is about. Their words come before a place for any
    /// later tab, except for the chosen one.
    static let mainTabs = 5

    /// The place of the selected tab, or nil when the selection names no tab.
    static func selectedIndex<ID: Hashable & Sendable>(_ tabs: [PillTab<ID>], selection: ID)
        -> Int?
    {
        tabs.firstIndex { $0.id == selection }
    }

    /// The forms of the bar, from the widest to the narrowest.
    static func forms(count: Int) -> [PillTabBarForm] {
        guard count > 0 else { return [PillTabBarForm(shown: 0, named: 0)] }
        let main = min(count, mainTabs)
        // Every tab with its word, then the same words without the icons, then the later ones as
        // icons, then in the menu.
        let words = [PillTabBarForm(shown: count, named: count, icons: false)]
        let all = stride(from: count, through: main, by: -1).map {
            PillTabBarForm(shown: count, named: $0)
        }
        let later = stride(from: count - 1, through: main, by: -1).map {
            PillTabBarForm(shown: $0, named: main)
        }
        let first = stride(from: main - 1, to: 0, by: -1).map {
            PillTabBarForm(shown: $0, named: $0)
        }
        return all.prefix(1) + words + all.dropFirst() + later + first + [
            PillTabBarForm(shown: 1, named: 0, chosenNamed: false)
        ]
    }

    /// Which tabs stand in the strip when it holds `shown`: the first ones, and always the
    /// selected one.
    static func places(shown: Int, count: Int, selected: Int?) -> [Int] {
        let first = Array(0..<min(shown, count))
        guard let selected, selected < count, !first.contains(selected), !first.isEmpty else {
            return first
        }
        return first.dropLast() + [selected]
    }
}

/// One form of the bar: how many tabs stand in the strip and how many of these show their word.
/// The chosen tab keeps its word longer than any other: only the very last form is without it.
struct PillTabBarForm: Hashable {
    let shown: Int
    let named: Int
    var chosenNamed = true
    /// False leaves out the icons, so more words fit.
    var icons = true
}

/// The tabs of a page on one track. The chosen tab stands on `chosen` in semibold, and that ground
/// slides to the tab that is chosen next.
///
/// The bar takes the widest form that fits: every tab with its word and icon; every tab with its
/// word; the first five and the chosen one with their words and the rest as icons; then a menu at
/// the end for the tabs that have no place. A later tab never takes the room of a word of the first
/// five. A tab without a word keeps its name under the pointer and for VoiceOver. The left and right arrow keys choose too. Do not put the bar in a view that
/// scrolls sideways: it would never have too little room.
public struct PillTabBar<ID: Hashable & Sendable>: View {
    let tabs: [PillTab<ID>]
    @Binding var selection: ID
    @Namespace private var pill
    @FocusState private var focus: ID?
    private var reading = ControlReading()

    public init(tabs: [PillTab<ID>], selection: Binding<ID>) {
        self.tabs = tabs
        self._selection = selection
    }

    private var selectedIndex: Int? {
        PillTabBarMetrics.selectedIndex(tabs, selection: selection)
    }

    public var body: some View {
        ViewThatFits(in: .horizontal) {
            ForEach(PillTabBarMetrics.forms(count: tabs.count), id: \.self) { strip($0) }
        }
        .onKeyPress(keys: SideBySideChoice.keys) { press in
            guard
                let next = SideBySideChoice.place(
                    after: press.key, from: selectedIndex, count: tabs.count)
            else { return .ignored }
            selection = tabs[next].id
            focus = tabs[next].id
            return .handled
        }
    }

    private func strip(_ form: PillTabBarForm) -> some View {
        let places = PillTabBarMetrics.places(
            shown: form.shown, count: tabs.count, selected: selectedIndex)
        let rest = tabs.indices.filter { !places.contains($0) }
        return HStack(spacing: PillTabBarMetrics.tabSpacing) {
            ForEach(places, id: \.self) { index in
                let tab = tabs[index]
                let selected = index == selectedIndex
                PillTabItem(
                    tab: tab, selected: selected,
                    showsIcon: form.icons,
                    showsTitle: index < form.named || (selected && form.chosenNamed),
                    spokenPlace: SideBySideChoice.spokenPlace(
                        kind: "tab", index: index, count: tabs.count),
                    namespace: pill
                ) {
                    selection = tab.id
                }
                .focused($focus, equals: tab.id)
            }
            if !rest.isEmpty { moreMenu(rest) }
        }
        .fixedSize(horizontal: true, vertical: false)
        .padding(.horizontal, PillTabBarMetrics.trackPadding)
        // The line stands behind the tabs, so it does not cut the focus ring.
        .background {
            Capsule().fill(Color.av.field)
                .overlay(
                    Capsule().strokeBorder(
                        Color.av.named(reading.lineToken), lineWidth: PillTabBarMetrics.trackBorder)
                )
        }
        .animation(
            .av(PillTabBarMetrics.selectionDuration, reduceMotion: reading.reduceMotion),
            value: selection
        )
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isTabBar)
    }

    private func moreMenu(_ rest: [Int]) -> some View {
        Menu {
            ForEach(rest, id: \.self) { index in
                Button {
                    selection = tabs[index].id
                } label: {
                    Label(tabs[index].spokenTitle, systemImage: tabs[index].symbol)
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: ComponentMetrics.tabSymbolSize, weight: .semibold))
                .foregroundStyle(Color.av.textSecondary)
                .padding(.horizontal, PillTabBarMetrics.tabHorizontalPadding)
                .frame(minHeight: PillTabBarMetrics.tabHeight)
                .padding(.vertical, PillTabBarMetrics.trackPadding)
                .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("More tabs")
        .accessibilityLabel("More tabs")
    }
}

private struct PillTabItem<ID: Hashable & Sendable>: View {
    let tab: PillTab<ID>
    let selected: Bool
    let showsIcon: Bool
    let showsTitle: Bool
    let spokenPlace: String
    let namespace: Namespace.ID
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: Tokens.Spacing.xs + ComponentMetrics.tightPadding) {
                if showsIcon {
                    Image(systemName: tab.symbol)
                        .font(.system(size: ComponentMetrics.tabSymbolSize, weight: .medium))
                }
                if showsTitle || tab.countText != nil {
                    Text(verbatim: words)
                        .avTextStyle("body")
                        .fontWeight(selected ? .semibold : .medium)
                        .monospacedDigit()
                        .lineLimit(1)
                }
            }
        }
        .buttonStyle(PillTabStyle(selected: selected, namespace: namespace))
        .help(tab.spokenTitle)
        .accessibilityLabel(tab.spokenTitle)
        .accessibilityRemoveTraits(.isButton)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityValue(spokenPlace)
    }

    /// "Changes (2)" with room for the word, "2" beside the icon without it.
    private var words: String {
        guard showsTitle else { return tab.countText ?? "" }
        return tab.countText.map { "\(tab.title) (\($0))" } ?? tab.title
    }
}

private struct PillTabStyle: ButtonStyle {
    let selected: Bool
    let namespace: Namespace.ID

    func makeBody(configuration: Configuration) -> some View {
        PillTabBody(configuration: configuration, selected: selected, namespace: namespace)
    }
}

private struct PillTabBody: View {
    let configuration: ButtonStyleConfiguration
    let selected: Bool
    let namespace: Namespace.ID
    private var reading = ControlReading()

    init(configuration: ButtonStyleConfiguration, selected: Bool, namespace: Namespace.ID) {
        self.configuration = configuration
        self.selected = selected
        self.namespace = namespace
    }

    var body: some View {
        let lit = reading.hovered || reading.pressed(configuration.isPressed)
        let quietText = lit || reading.increasedContrast ? "textPrimary" : "textSecondary"
        configuration.label
            .foregroundStyle(Color.av.named(selected ? "textPrimary" : quietText))
            .padding(.horizontal, PillTabBarMetrics.tabHorizontalPadding)
            .frame(minHeight: PillTabBarMetrics.tabHeight)
            .background {
                if selected {
                    Capsule().fill(Color.av.chosen)
                        .overlay {
                            if lit || reading.increasedContrast {
                                Capsule().strokeBorder(
                                    Color.av.fieldBorder, lineWidth: PillTabBarMetrics.trackBorder)
                            }
                        }
                        .matchedGeometryEffect(id: "selection", in: namespace)
                } else if lit {
                    Capsule().fill(Color.av.quietHover)
                }
            }
            .controlFocusRing(Capsule(), shown: reading.focused, inside: true)
            // The whole height of the track takes the click, also between the icon and the word.
            .padding(.vertical, PillTabBarMetrics.trackPadding)
            .contentShape(Rectangle())
            .opacity(reading.enabled ? 1 : PillButtonMetrics.disabledOpacity)
            .onHover { reading.setPointer(inside: $0) }
            .animation(reading.animation, value: lit)
            .focusEffectDisabled()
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
            tabs: [Tokens.Icons.Thing.terminal, .changes, .timeline, .network, .browser].map {
                PillTab(
                    id: $0.rawValue.capitalized, title: $0.rawValue.capitalized,
                    symbol: $0.symbol, count: $0 == .changes ? 2 : nil)
            },
            selection: $selection)
    }
}
