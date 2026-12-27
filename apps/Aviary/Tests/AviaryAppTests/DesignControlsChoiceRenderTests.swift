import AviaryKit
import SwiftUI
import Testing

@testable import AviaryDesignSystem

/// The tabs and the filters at every width, light and dark, to `.build/render/`.
@MainActor @Suite struct DesignControlsChoiceRenderTests {
    static let tabs: [PillTab<String>] = [
        PillTab(id: "Terminal", title: "Terminal", symbol: "terminal"),
        PillTab(
            id: "Changes", title: "Changes", symbol: Tokens.Icons.Thing.changes.symbol, count: 2),
        PillTab(id: "Timeline", title: "Timeline", symbol: "clock"),
        PillTab(id: "Network", title: "Network", symbol: "network"),
        PillTab(id: "Browser", title: "Browser", symbol: Tokens.Icons.Thing.browser.symbol),
        PillTab(id: "Context", title: "Context", symbol: "gauge.with.dots.needle.50percent"),
        PillTab(id: "Memory", title: "Memory", symbol: "brain"),
        PillTab(id: "Containers", title: "Containers", symbol: "shippingbox"),
        PillTab(id: "Settings", title: "Settings", symbol: "slider.horizontal.3"),
    ]
    static let widths: [CGFloat] = [960, 800, 660, 520, 460, 330, 160, 100]

    static func longer(_ tabs: [PillTab<String>]) -> [PillTab<String>] {
        tabs.map {
            PillTab(
                id: $0.id, title: $0.title + String($0.title.prefix(($0.title.count + 1) / 2)),
                symbol: $0.symbol, count: $0.count)
        }
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func tabWidths(scheme: ColorScheme) throws {
        let view = VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
            ForEach(Self.widths, id: \.self) { width in
                PillTabBar(tabs: Self.tabs, selection: .constant("Changes"))
                    .frame(width: width, alignment: .leading)
                    .border(Color.av.separator)
            }
            PillTabBar(tabs: Self.tabs, selection: .constant("Settings"))
                .frame(width: 330, alignment: .leading)
            PillTabBar(tabs: Self.longer(Self.tabs), selection: .constant("Changes"))
                .frame(width: 960, alignment: .leading)
            HStack(spacing: Tokens.Spacing.l) {
                PillTabBar(tabs: Array(Self.tabs.prefix(2)), selection: .constant("Terminal"))
                    .environment(\.shownControlState, .init(hovered: true))
                PillTabBar(tabs: Array(Self.tabs.prefix(2)), selection: .constant("Terminal"))
                    .environment(\.shownControlState, .init(focused: true))
                PillTabBar(tabs: Array(Self.tabs.prefix(2)), selection: .constant("Terminal"))
                    .environment(\.shownControlState, .init(increasedContrast: true))
            }
        }
        .padding(Tokens.Spacing.xl)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color.av.bgWindow)
        try ShellRenderTests.render(
            view, name: "design-controls-tabs", scheme: scheme, width: 1010, height: 600)
    }

    /// No form of the bar is wider than the place it gets, whichever tab is chosen.
    @Test func theBarNeverLeavesItsPlace() throws {
        for tabs in [Self.tabs, Self.longer(Self.tabs)] {
            for width in stride(from: CGFloat(100), through: 1200, by: 50) {
                for selected in ["Terminal", "Settings"] {
                    let bar = PillTabBar(tabs: tabs, selection: .constant(selected))
                    let renderer = ImageRenderer(content: bar)
                    renderer.proposedSize = ProposedViewSize(width: width, height: nil)
                    let size = try #require(renderer.nsImage?.size)
                    #expect(size.width <= width, "\(selected) at \(width)")
                    #expect(size.height == 36)
                }
            }
        }
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func filters(scheme: ColorScheme) throws {
        let few = ["All", "Active", "Ended"].map { (id: $0, title: $0) }
        let many = [
            "All projects", "pet-shop", "notes-api", "checkout-service", "raven-website",
            "a-project-with-a-very-long-name-that-goes-on", "infra",
        ].map { (id: $0, title: $0) }
        let view = VStack(alignment: .leading, spacing: Tokens.Spacing.l) {
            FilterChips(options: few, selection: .constant("All"))
            FilterChips(options: many, selection: .constant("notes-api"))
            FilterChips(options: many, selection: .constant("infra")).frame(width: 240)
            FilterChips(options: few, selection: .constant("All"))
                .environment(\.shownControlState, .init(hovered: true))
            FilterChips(options: few, selection: .constant("All"))
                .environment(\.shownControlState, .init(focused: true))
            FilterChips(options: few, selection: .constant("All"))
                .environment(\.shownControlState, .init(increasedContrast: true))
        }
        .padding(Tokens.Spacing.xl)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color.av.bgWindow)
        try ShellRenderTests.render(
            view, name: "design-controls-filters", scheme: scheme, width: 560, height: 520)
    }
}
