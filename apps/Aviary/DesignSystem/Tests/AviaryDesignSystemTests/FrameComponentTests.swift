import Testing

@testable import AviaryDesignSystem

/// The metrics and state logic of the refresh's frame components (design refresh plan,
/// sections 3.1 and 3.3, ruling G11). The drawing itself is checked in the render images.
@Suite struct FrameComponentTests {
    @Test func cardReadsTheRefreshRadiusAndEdge() {
        #expect(CardMetrics.radius == 16)
        #expect(CardMetrics.padding == Tokens.Spacing.l)
        #expect(CardMetrics.edgeWidth == 1)
        #expect(CardMetrics.noticeWidth > CardMetrics.edgeWidth)
    }

    @Test func pageTopUsesTheLargeTitleAndGlowsAtTheTopOnly() {
        #expect(PageTitleMetrics.titleStyle == "pageTitle")
        #expect(PageTitleMetrics.subtitleStyle == "pageSubtitle")
        #expect(Tokens.textStyle(PageTitleMetrics.titleStyle).size == 26)
        #expect(Tokens.Spacing.contentPadding == 24)
        // The glow fades out within the top of the page, not behind a whole table.
        #expect(PageLayout.glowRadius > 0)
        #expect(PageLayout.glowRadius <= Tokens.Window.minimumHeight / 2)
    }

    @Test func rowCardRadiusAndFill() {
        #expect(RowCardMetrics.radius == 10)
        #expect(RowCardMetrics.minHeight == Tokens.RowHeight.tableRow)
        #expect(RowCardMetrics.fillToken(selected: false, hovered: false, interactive: true) == nil)
        #expect(
            RowCardMetrics.fillToken(selected: false, hovered: true, interactive: true)
                == "rowHover")
        // A row that takes no click never lights up.
        #expect(RowCardMetrics.fillToken(selected: false, hovered: true, interactive: false) == nil)
        #expect(
            RowCardMetrics.fillToken(selected: true, hovered: true, interactive: true)
                == "selection")
        #expect(
            RowCardMetrics.fillToken(selected: true, hovered: false, interactive: false)
                == "selection")
    }

    @Test func pillButtonsAreCapsules() {
        #expect(PillButtonMetrics.radius == Tokens.Radius.capsule)
        #expect(PillButtonMetrics.textStyle(.chip) == "caption")
        for kind in PillButtonKind.allCases where kind != .chip {
            #expect(PillButtonMetrics.textStyle(kind) == "bodyStrong")
            #expect(
                PillButtonMetrics.horizontalPadding(kind)
                    > PillButtonMetrics.horizontalPadding(.chip))
        }
    }

    @Test func busyFormKeepsTheLabelForAccessibilityAndTakesNoClick() {
        for kind in PillButtonKind.allCases {
            let busy = PillButtonLook(kind: kind, busy: true)
            #expect(busy.labelInAccessibility)
            #expect(!busy.labelDrawn)
            #expect(busy.showsSpinner)
            #expect(!busy.takesClick)
            let idle = PillButtonLook(kind: kind)
            #expect(idle.labelDrawn)
            #expect(!idle.showsSpinner)
            #expect(idle.takesClick)
        }
    }

    @Test func disabledAndPressedForms() {
        let disabled = PillButtonLook(kind: .primary, enabled: false)
        #expect(!disabled.takesClick)
        #expect(disabled.opacity == PillButtonMetrics.disabledOpacity)
        #expect(PillButtonLook(kind: .primary).opacity == 1)
        #expect(PillButtonLook(kind: .secondary, pressed: true).scale < 1)
        // Reduce Motion: a press does not move the button.
        #expect(PillButtonLook(kind: .secondary, pressed: true, reduceMotion: true).scale == 1)
    }

    @Test func tabBarSelectionIndex() {
        let tabs = ["Timeline", "Files", "Network"].map {
            PillTab(id: $0, title: $0, symbol: "circle")
        }
        #expect(PillTabBarMetrics.selectedIndex(tabs, selection: "Timeline") == 0)
        #expect(PillTabBarMetrics.selectedIndex(tabs, selection: "Network") == 2)
        #expect(PillTabBarMetrics.selectedIndex(tabs, selection: "Logs") == nil)
        #expect(PillTabBarMetrics.radius == Tokens.Radius.capsule)
        #expect(PillTabBarMetrics.selectionDuration == Tokens.Motion.hover)
    }

    @Test func everyFieldHasABorderOrAFocusRing() {
        #expect(FieldMetrics.radius == Tokens.Radius.field)
        #expect(FieldMetrics.edgeToken(focused: false) == "fieldBorder")
        #expect(FieldMetrics.edgeToken(focused: true) == "focusRing")
        #expect(FieldMetrics.edgeWidth(focused: false) > 0)
        #expect(FieldMetrics.edgeWidth(focused: true) > FieldMetrics.edgeWidth(focused: false))
        let names = Set(Tokens.allColors.map(\.name))
        #expect(names.contains(FieldMetrics.borderToken))
        #expect(names.contains(FieldMetrics.focusToken))
        #expect(names.contains("rowHover"))
        #expect(names.contains("selection"))
    }
}
