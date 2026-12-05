import Testing

@testable import AviaryDesignSystem

/// The sizes and the state logic of the refreshed sidebar (design refresh plan, section 3.2,
/// ruling G2). The drawing itself is checked in the render images of the app.
@Suite struct SidebarRowTests {
    @Test func rowsAndRailReadTheRefreshSizes() {
        #expect(SidebarRowMetrics.height == 32)
        #expect(SidebarRowMetrics.railWidth == 48)
        #expect(SidebarRowMetrics.tileSize.side == 20)
        // A rail tile and its fill fit inside the rail with room on both sides.
        #expect(SidebarRowMetrics.railCell >= SidebarRowMetrics.railTileSize.side)
        #expect(SidebarRowMetrics.railCell < SidebarRowMetrics.railWidth)
    }

    @Test func hoverLightsOnlyARowThatIsNotChosen() {
        #expect(SidebarRowMetrics.hoverToken(selected: false, hovered: false) == nil)
        #expect(SidebarRowMetrics.hoverToken(selected: false, hovered: true) == "rowHover")
        // The chosen row has the selection's fill, drawn apart so it can slide.
        #expect(SidebarRowMetrics.hoverToken(selected: true, hovered: true) == nil)
    }

    @Test func accessibilityLabelNamesThePageAndItsCount() {
        #expect(SidebarRowMetrics.accessibilityLabel(title: "Runs", badge: 2) == "Runs, 2 active")
        #expect(SidebarRowMetrics.accessibilityLabel(title: "Runs", badge: 0) == "Runs")
        #expect(SidebarRowMetrics.accessibilityLabel(title: "Images", badge: 0) == "Images")
    }
}
