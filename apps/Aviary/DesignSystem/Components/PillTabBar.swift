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

/// A bgCard capsule holding icon-and-label tabs; the selected tab is an accentSelected pill
/// (4.6).
public struct PillTabBar<ID: Hashable & Sendable>: View {
    let tabs: [PillTab<ID>]
    @Binding var selection: ID

    public init(tabs: [PillTab<ID>], selection: Binding<ID>) {
        self.tabs = tabs
        self._selection = selection
    }

    public var body: some View {
        HStack(spacing: Tokens.Spacing.xs) {
            ForEach(tabs) { tab in
                let selected = tab.id == selection
                Button {
                    selection = tab.id
                } label: {
                    HStack(spacing: Tokens.Spacing.xs) {
                        Image(systemName: tab.symbol)
                            .font(.system(size: ComponentMetrics.tabSymbolSize))
                        Text(tab.title).font(Font.av(Tokens.textStyle("body")))
                    }
                    .foregroundStyle(selected ? Color.av.textPrimary : Color.av.textSecondary)
                    .padding(.horizontal, Tokens.Spacing.m)
                    .padding(.vertical, Tokens.Spacing.xs + ComponentMetrics.tightPadding)
                    .background(
                        selected ? Color.av.accentSelected : Color.clear,
                        in: RoundedRectangle(cornerRadius: Tokens.Radius.tabPill)
                    )
                    // The whole pill takes the click. Without this a plain button takes it only
                    // on the drawn parts, so a click between the icon and the label, or in the
                    // padding of a tab that is not selected, did nothing.
                    .contentShape(RoundedRectangle(cornerRadius: Tokens.Radius.tabPill))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(tab.title)
                .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
            }
        }
        .padding(Tokens.Spacing.xs)
        .background(Color.av.bgCard, in: Capsule())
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
