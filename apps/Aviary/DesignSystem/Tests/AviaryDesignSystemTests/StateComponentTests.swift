import Testing

@testable import AviaryDesignSystem

/// The pure parts of the second half of the frame components (design refresh, rulings G9 and
/// G11): the effort bar's colour scale, the cost mark, the named steps, the switch and the
/// icon tile. The drawing itself is checked by eye in the previews.
@Suite struct StateComponentTests {
    private func token(_ name: String) -> ColorToken? {
        Tokens.allColors.first { $0.name == name }
    }

    // MARK: Effort bar

    @Test func effortColourScaleRunsFromGreenToRed() {
        #expect(EffortBar.colourIndex(step: 0, count: 5) == 0)
        #expect(EffortBar.colourIndex(step: 2, count: 5) == 2)
        #expect(EffortBar.colourIndex(step: 4, count: 5) == 4)
        for step in 0..<5 {
            #expect(EffortBar.colourIndex(step: step, count: 5) == step)
        }
        #expect(EffortBar.colourIndex(step: 0, count: 3) == 0)
        #expect(EffortBar.colourIndex(step: 1, count: 3) == 2)
        #expect(EffortBar.colourIndex(step: 2, count: 3) == 4)
        #expect(EffortBar.colourIndex(step: 0, count: 1) == 0)
        #expect(EffortBar.colourIndex(step: 0, count: 2) == 0)
        #expect(EffortBar.colourIndex(step: 1, count: 2) == 4)
        #expect(EffortBar.colourIndex(step: 8, count: 9) == 4)
        #expect(EffortBar.colourIndex(step: 4, count: 9) == 2)
    }

    @Test func effortColourScaleClamps() {
        #expect(EffortBar.colourIndex(step: -3, count: 5) == 0)
        #expect(EffortBar.colourIndex(step: 9, count: 5) == 4)
        #expect(EffortBar.colourIndex(step: 0, count: 0) == 0)
        #expect(EffortBar.colourIndex(step: 2, count: -4) == 0)
        for count in 1...12 {
            for step in -1...count {
                let index = EffortBar.colourIndex(step: step, count: count)
                #expect((0...4).contains(index))
            }
        }
    }

    @Test func effortLevelClampsAndFillsUpToTheLevel() {
        #expect(EffortBar.clampedLevel(-2, count: 5) == 0)
        #expect(EffortBar.clampedLevel(7, count: 5) == 4)
        #expect(EffortBar.clampedLevel(2, count: 5) == 2)
        #expect(EffortBar.isFilled(step: 2, level: 2, count: 5))
        #expect(!EffortBar.isFilled(step: 3, level: 2, count: 5))
        #expect(EffortBar.isFilled(step: 4, level: 99, count: 5))
        #expect(EffortBar.accessibilityValue(level: 2, count: 5) == "level 3 of 5")
        #expect(EffortBar.accessibilityValue(level: 40, count: 3) == "level 3 of 3")
        #expect(EffortBar.accessibilityValue(level: -1, count: 0) == "level 1 of 1")
        #expect(token(EffortBarMetrics.dimToken) != nil)
    }

    // MARK: Cost mark

    @Test func costMarkText() {
        #expect(ModelCostMark.text(factor: 1) == "1x")
        #expect(ModelCostMark.text(factor: 2) == "2x")
        #expect(ModelCostMark.text(factor: 10) == "10x")
        #expect(ModelCostMark.text(factor: 2.5) == "2.5x")
        #expect(ModelCostMark.text(factor: 2.96) == "3x")
        #expect(ModelCostMark.text(factor: 1.04) == "1x")
        #expect(ModelCostMark.text(factor: 0) == "1x")
        #expect(ModelCostMark.text(factor: 0.5) == "1x")
        #expect(ModelCostMark.text(factor: -3) == "1x")
        #expect(ModelCostMark.text(factor: .nan) == "1x")
        #expect(ModelCostMark.text(factor: .infinity) == "1x")
        #expect(ModelCostMark.text(factor: -.infinity) == "1x")
        #expect(ModelCostMark.text(factor: 1e300).hasSuffix("x"))
    }

    @Test func costMarkLevelBoundaries() {
        #expect(ModelCostMark.level(factor: 1) == 0)
        #expect(ModelCostMark.level(factor: 1.49) == 0)
        #expect(ModelCostMark.level(factor: 1.5) == 1)
        #expect(ModelCostMark.level(factor: 2.99) == 1)
        #expect(ModelCostMark.level(factor: 3) == 2)
        #expect(ModelCostMark.level(factor: 5.99) == 2)
        #expect(ModelCostMark.level(factor: 6) == 3)
        #expect(ModelCostMark.level(factor: 11.99) == 3)
        #expect(ModelCostMark.level(factor: 12) == 4)
        #expect(ModelCostMark.level(factor: 500) == 4)
        #expect(ModelCostMark.level(factor: 0) == 0)
        #expect(ModelCostMark.level(factor: -4) == 0)
        #expect(ModelCostMark.level(factor: .nan) == 0)
        #expect(ModelCostMark.level(factor: .infinity) == 0)
    }

    @Test func costMarkAccessibilityLabel() {
        #expect(
            ModelCostMark.accessibilityLabel(factor: 1) == "Costs the same as the cheapest model")
        #expect(
            ModelCostMark.accessibilityLabel(factor: .nan)
                == "Costs the same as the cheapest model")
        #expect(
            ModelCostMark.accessibilityLabel(factor: 2.5) == "Costs 2.5 times the cheapest model")
        #expect(ModelCostMark.accessibilityLabel(factor: 10) == "Costs 10 times the cheapest model")
    }

    @Test func costMarkTextKeepsFourAndAHalfOnItsFill() {
        guard let card = token("bgCard"), let text = token("textPrimary") else {
            Issue.record("missing token")
            return
        }
        for level in 0...4 {
            let colour = Tokens.effortLevel(level)
            let opacity = ModelCostMarkMetrics.fillOpacity
            let dark = colour.darkColor.over(card.darkColor, opacity: opacity)
            let light = colour.lightColor.over(card.lightColor, opacity: opacity)
            #expect(HexColor.contrast(text.darkColor, dark) >= 4.5, "dark, level \(level)")
            #expect(HexColor.contrast(text.lightColor, light) >= 4.5, "light, level \(level)")
        }
    }

    // MARK: Named steps

    @Test func stepStates() {
        #expect(ProgressStepsView.state(of: 0, current: 1, count: 3) == .done)
        #expect(ProgressStepsView.state(of: 1, current: 1, count: 3) == .current)
        #expect(ProgressStepsView.state(of: 2, current: 1, count: 3) == .pending)
        #expect(ProgressStepsView.state(of: 0, current: 0, count: 3) == .current)
    }

    @Test func stepStatesClampTheCurrentStep() {
        // Past the end: every step is done.
        for step in 0..<3 {
            #expect(ProgressStepsView.state(of: step, current: 3, count: 3) == .done)
            #expect(ProgressStepsView.state(of: step, current: 99, count: 3) == .done)
        }
        // Below 0 counts as the first step.
        #expect(ProgressStepsView.state(of: 0, current: -5, count: 3) == .current)
        #expect(ProgressStepsView.state(of: 1, current: -5, count: 3) == .pending)
        #expect(ProgressStepsView.fraction(current: -1, count: 4) == 0)
        #expect(ProgressStepsView.fraction(current: 2, count: 4) == 0.5)
        #expect(ProgressStepsView.fraction(current: 9, count: 4) == 1)
        #expect(ProgressStepsView.fraction(current: 0, count: 0) == 0)
    }

    @Test func stepsAreReadAsText() {
        #expect(
            ProgressStepsView.accessibilityText(step: 1, name: "Unpack", count: 4, state: .current)
                == "Step 2 of 4, Unpack, in progress")
        #expect(
            ProgressStepsView.accessibilityText(step: 0, name: "Fetch", count: 4, state: .done)
                == "Step 1 of 4, Fetch, done")
    }

    @Test func resultLineColoursAreStatusTokens() {
        for tone in ResultLine.Tone.allCases {
            #expect(token(ResultLine.colourToken(tone)) != nil)
            #expect(!ResultLine.symbol(tone).isEmpty)
        }
        #expect(ResultLine.colourToken(.success) == "stateCompleted")
        #expect(ResultLine.colourToken(.failure) == "stateFailed")
    }

    // MARK: Switch and tile

    @Test func toggleMetricsAndLook() {
        #expect(ToggleMetrics.knobSize == ToggleMetrics.trackHeight - 2 * ToggleMetrics.knobInset)
        #expect(ToggleMetrics.knobTravel > 0)
        #expect(ToggleMetrics.duration == Tokens.Motion.hover)
        #expect(ToggleMetrics.focusRingWidth > ToggleMetrics.borderWidth)
        let on = ToggleLook(isOn: true)
        let off = ToggleLook(isOn: false)
        #expect(on.trackToken == "accent")
        #expect(token(off.trackToken) != nil)
        #expect(on.knobOffset == -off.knobOffset)
        #expect(on.knobOffset > 0)
        #expect(on.accessibilityValue == "On")
        #expect(off.accessibilityValue == "Off")
        #expect(on.opacity == 1)
        #expect(ToggleLook(isOn: true, enabled: false).opacity == 0.4)
        #expect(on.slideDuration == Tokens.Motion.hover)
        #expect(ToggleLook(isOn: true, reduceMotion: true).slideDuration == nil)
    }

    @Test func iconTileSizes() {
        #expect(IconTile.Size.small.side == 20)
        #expect(IconTile.Size.regular.side == 28)
        #expect(IconTile.Size.large.side == 44)
        for size in IconTile.Size.allCases {
            let side = size.side
            #expect(IconTileMetrics.cornerRadius(side: side) < side / 2)
            #expect(IconTileMetrics.symbolSize(side: side) == side / 2)
        }
        #expect(IconTileMetrics.edgeWidth(side: 20) < IconTileMetrics.edgeWidth(side: 44))
        #expect(IconTileMetrics.hasShadow(.large))
        #expect(!IconTileMetrics.hasShadow(.small))
    }

    @Test func noticeTextKeepsFourAndAHalfOnItsFill() {
        guard let card = token("bgCard") else {
            Issue.record("missing token")
            return
        }
        for toneName in ["relaxed", "degraded"] {
            guard let tone = token(toneName) else {
                Issue.record("missing \(toneName)")
                continue
            }
            let opacity = NoticeMetrics.fillOpacity
            let dark = tone.darkColor.over(card.darkColor, opacity: opacity)
            let light = tone.lightColor.over(card.lightColor, opacity: opacity)
            for textName in ["textPrimary", "textSecondary"] {
                guard let text = token(textName) else { continue }
                #expect(HexColor.contrast(text.darkColor, dark) >= 4.5, "dark \(textName)")
                #expect(HexColor.contrast(text.lightColor, light) >= 4.5, "light \(textName)")
            }
        }
        #expect(NoticeMetrics.radius == Tokens.Radius.row)
    }
}
