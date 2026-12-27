import Testing

@testable import AviaryDesignSystem

/// The sizes and the state logic of the sidebar. The drawing itself is checked in the render images of the app.
@Suite struct SidebarRowTests {
    @Test func rowsAndRailReadTheSizes() {
        #expect(SidebarRowMetrics.height == 32)
        #expect(SidebarRowMetrics.railWidth == 72)
        #expect(Tokens.SymbolSize.place == 16)
        #expect(SidebarRowMetrics.iconPlace == 16)
        // An icon and its fill fit inside the rail with room on both sides.
        #expect(SidebarRowMetrics.railCell >= SidebarRowMetrics.railIconPlace)
        #expect(SidebarRowMetrics.railCell < SidebarRowMetrics.railWidth)
    }

    @Test func hoverLightsOnlyARowThatIsNotChosen() {
        #expect(SidebarRowMetrics.hoverToken(selected: false, hovered: false) == nil)
        #expect(SidebarRowMetrics.hoverToken(selected: false, hovered: true) == "quietHover")
        // The chosen row has the selection's fill, drawn apart so it can slide.
        #expect(SidebarRowMetrics.hoverToken(selected: true, hovered: true) == nil)
    }

    @Test func accessibilityLabelNamesThePageAndItsCount() {
        #expect(SidebarRowMetrics.accessibilityLabel(title: "Runs", badge: 2) == "Runs, 2 active")
        #expect(SidebarRowMetrics.accessibilityLabel(title: "Runs", badge: 0) == "Runs")
        #expect(SidebarRowMetrics.accessibilityLabel(title: "Images", badge: 0) == "Images")
        #expect(
            SidebarRowMetrics.accessibilityLabel(title: "Review", badge: 3, badgeWord: "to review")
                == "Review, 3 to review")
    }

    @Test func theRailShowsAtMostTwoFiguresOfACount() {
        #expect(SidebarRowMetrics.railCount(1) == "1")
        #expect(SidebarRowMetrics.railCount(99) == "99")
        #expect(SidebarRowMetrics.railCount(100) == "99+")
    }
}
