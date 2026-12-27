import SwiftUI
import Testing

@testable import AviaryDesignSystem

/// The metrics and state logic of the frame components. The drawing itself is checked in the render images.
@Suite struct FrameComponentTests {
    @Test func cardReadsTheRadiusAndTheLine() {
        #expect(CardMetrics.radius == 16)
        #expect(CardMetrics.padding == Tokens.Spacing.l)
        #expect(CardMetrics.edgeWidth == 1)
        #expect(CardMetrics.noticeWidth > CardMetrics.edgeWidth)
    }

    @Test func pageTopUsesTheLargeTitle() {
        #expect(PageTitleMetrics.titleStyle == "pageTitle")
        #expect(PageTitleMetrics.subtitleStyle == "pageSubtitle")
        #expect(Tokens.textStyle(PageTitleMetrics.titleStyle).size == 27)
        #expect(Tokens.Spacing.contentPadding == 24)
        #expect(PageLayout.readableWidth == 560)
    }

    @Test func rowCardRadiusAndFill() {
        #expect(RowCardMetrics.radius == 10)
        #expect(RowCardMetrics.minHeight == 40)
        #expect(RowCardMetrics.fillToken(selected: false, hovered: false, interactive: true) == nil)
        #expect(
            RowCardMetrics.fillToken(selected: false, hovered: true, interactive: true)
                == "quietHover")
        // A row that takes no click never lights up.
        #expect(RowCardMetrics.fillToken(selected: false, hovered: true, interactive: false) == nil)
        #expect(
            RowCardMetrics.fillToken(selected: true, hovered: true, interactive: true)
                == "chosen")
        #expect(
            RowCardMetrics.fillToken(selected: true, hovered: false, interactive: false)
                == "chosen")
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
        // The main action that cannot be taken is a quiet plate, not a faded accent; the others fade.
        #expect(disabled.fill?.token == "quiet" && disabled.opacity == 1)
        #expect(disabled.textToken == "textTertiary" && disabled.lineToken == nil)
        let faded = PillButtonLook(kind: .secondary, enabled: false)
        #expect(faded.opacity == PillButtonMetrics.disabledOpacity)
        // A busy main action keeps the accent.
        let busy = PillButtonLook(kind: .primary, busy: true, enabled: false)
        #expect(busy.fill?.token == "accent")
        #expect(PillButtonLook(kind: .primary).opacity == 1)
        #expect(PillButtonLook(kind: .secondary, pressed: true).scale < 1)
        // Reduce Motion: a press does not move the button.
        #expect(PillButtonLook(kind: .secondary, pressed: true, reduceMotion: true).scale == 1)
        #expect(
            PillButtonLook(kind: .secondary, enabled: false, increasedContrast: true).opacity
                > faded.opacity)
        #expect(
            PillButtonLook(kind: .primary, enabled: false, increasedContrast: true).lineToken
                == "textSecondary")
    }

    @Test func buttonsAreThirtyTwoHighForTheClick() {
        for kind in PillButtonKind.allCases {
            #expect(
                PillButtonMetrics.height(kind) + 2 * PillButtonMetrics.clickOutset(kind) == 32)
        }
        #expect(PillButtonMetrics.height(.primary) == 32)
        #expect(ToggleMetrics.trackHeight + 2 * ToggleMetrics.clickOutset == 32)
        #expect(FieldMetrics.minHeight == 32)
    }

    /// Only the main action stands on the accent; what is chosen stands on `chosen`.
    @Test func onlyTheMainActionIsOnTheAccent() {
        for kind in PillButtonKind.allCases {
            for (hovered, pressed) in [(false, false), (true, false), (true, true)] {
                let plain = PillButtonLook(kind: kind, hovered: hovered, pressed: pressed)
                let chosen = PillButtonLook(
                    kind: kind, selected: true, hovered: hovered, pressed: pressed)
                let onAccent = plain.fill?.token.hasPrefix("accent") ?? false
                #expect(onAccent == (kind == .primary))
                #expect(plain.textToken.hasPrefix("accent") == false)
                if kind != .primary {
                    #expect(chosen.fill?.token == "chosen")
                    #expect(chosen.textToken == "textPrimary")
                }
            }
        }
        #expect(PillButtonLook(kind: .quiet).fill == nil)
        // A dangerous action has its colour in the word; a ring only for more contrast.
        #expect(PillButtonLook(kind: .destructive).textToken == "degraded")
        #expect(PillButtonLook(kind: .destructive).lineToken == nil)
        #expect(
            PillButtonLook(kind: .destructive, increasedContrast: true).lineToken == "degraded")
    }

    @Test func everyStateOfAButtonLooksDifferent() {
        for kind in PillButtonKind.allCases {
            let looks = [
                PillButtonLook(kind: kind), PillButtonLook(kind: kind, hovered: true),
                PillButtonLook(kind: kind, hovered: true, pressed: true),
            ].map { "\($0.fill?.token ?? "") \($0.fill?.opacity ?? 0) \($0.lineToken ?? "")" }
            #expect(Set(looks).count == 3, "\(kind)")
            // Increase Contrast gives every button a line.
            #expect(PillButtonLook(kind: kind, increasedContrast: true).lineToken != nil)
        }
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

    @Test func aTabSaysItsCountAndItsPlace() {
        let changes = PillTab(id: 1, title: "Changes", symbol: "plusminus", count: 2)
        #expect(changes.spokenTitle == "Changes, 2")
        #expect(PillTab(id: 1, title: "Changes", symbol: "x", count: 0).spokenTitle == "Changes")
        #expect(PillTab(id: 1, title: "Changes", symbol: "x").countText == nil)
        #expect(
            SideBySideChoice.spokenPlace(kind: "tab", index: 1, count: 9) == "tab, 2 of 9")
    }

    @Test func tabBarFormsKeepTheWordsOfTheFirstFive() {
        for count in 1...12 {
            let forms = PillTabBarMetrics.forms(count: count)
            #expect(forms.first == PillTabBarForm(shown: count, named: count))
            // A later tab has a place only while every one of the first five has its word.
            let main = min(count, PillTabBarMetrics.mainTabs)
            #expect(forms.allSatisfy { $0.shown <= main || $0.named >= main })
            // One of the first five without a word is in the menu, not an icon.
            #expect(forms.dropLast().allSatisfy { $0.shown > main || $0.named == $0.shown })
            #expect(forms.last?.shown == 1)
            // The chosen tab loses its word last of all.
            #expect(forms.dropLast().allSatisfy { $0.chosenNamed })
            #expect(forms.last?.chosenNamed == false)
            #expect(Set(forms).count == forms.count)
            for (wide, narrow) in zip(forms, forms.dropFirst()) {
                #expect(wide.shown >= narrow.shown && wide.named >= narrow.named)
            }
        }
        #expect(PillTabBarMetrics.forms(count: 0).count == 1)
        // The icons go before the first word does, and only while every tab has its word.
        let nine = PillTabBarMetrics.forms(count: 9)
        #expect(nine[1] == PillTabBarForm(shown: 9, named: 9, icons: false))
        #expect(nine.filter { !$0.icons }.count == 1)
    }

    @Test func theSelectedTabAlwaysHasAPlace() {
        #expect(PillTabBarMetrics.places(shown: 3, count: 9, selected: 1) == [0, 1, 2])
        #expect(PillTabBarMetrics.places(shown: 3, count: 9, selected: 7) == [0, 1, 7])
        #expect(PillTabBarMetrics.places(shown: 1, count: 9, selected: 7) == [7])
        #expect(PillTabBarMetrics.places(shown: 3, count: 9, selected: nil) == [0, 1, 2])
        #expect(PillTabBarMetrics.places(shown: 0, count: 0, selected: nil).isEmpty)
    }

    @Test func arrowKeysMoveTheChoice() {
        func place(_ key: KeyEquivalent, _ index: Int?) -> Int? {
            SideBySideChoice.place(after: key, from: index, count: 4)
        }
        #expect(place(.rightArrow, 1) == 2)
        #expect(place(.leftArrow, 1) == 0)
        #expect(place(.leftArrow, 0) == nil)
        #expect(place(.rightArrow, 3) == nil)
        #expect(place(.home, 3) == 0)
        #expect(place(.end, 0) == 3)
        #expect(place(.rightArrow, nil) == 0)
        #expect(place(.leftArrow, nil) == 0)
        #expect(place(.upArrow, 1) == nil)
        #expect(SideBySideChoice.place(after: .end, from: nil, count: 0) == nil)
    }

    @Test func everyFieldHasALineAndTheFocusIsARingOutside() {
        #expect(FieldMetrics.radius == Tokens.Radius.field)
        #expect(FieldLook().lineToken == "fieldBorder")
        #expect(FieldLook(wrong: true).lineToken == "degraded")
        #expect(FieldLook(wrong: true).lineWidth > FieldLook().lineWidth)
        #expect(FieldLook(enabled: false).fillToken != FieldLook().fillToken)
        #expect(FieldMetrics.borderWidth > 0)
        #expect(FocusRingMetrics.width == 2)
        #expect(FocusRingMetrics.gap == 2)
        let names = Set(Tokens.allColors.map(\.name))
        for enabled in [true, false] {
            for wrong in [true, false] {
                for contrast in [true, false] {
                    let look = FieldLook(
                        enabled: enabled, wrong: wrong, increasedContrast: contrast)
                    #expect(names.contains(look.lineToken))
                    #expect(names.contains(look.fillToken))
                    #expect(names.contains(look.textToken))
                }
            }
        }
        #expect(names.contains(FieldMetrics.focusToken))
        #expect(names.contains("rowHover"))
        #expect(names.contains("chosen"))
        #expect(FixedValueField.lineCount("a\n\nb") == 3)
        #expect(FixedValueField.lineCount("") == 1)
    }

    @Test func gridTakesAnyWidth() {
        #expect(AdaptiveGrid.columns(count: 6, width: .infinity, minWidth: 150, spacing: 12) == 6)
        #expect(AdaptiveGrid.columns(count: 6, width: 40, minWidth: 150, spacing: 12) == 1)
    }

    @Test func toastFloatsAsACard() {
        #expect(ToastMetrics.radius == 16)
        #expect(Tokens.Motion.open == 0.2)
    }
}
