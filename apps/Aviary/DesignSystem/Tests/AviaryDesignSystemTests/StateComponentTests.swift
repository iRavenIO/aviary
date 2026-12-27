import Testing

@testable import AviaryDesignSystem

/// The pure parts of the second half of the frame components (design refresh): the effort bar, the cost mark, the named steps, the switch and the notice. The drawing itself is checked by eye in the previews.
@Suite struct StateComponentTests {
    private func token(_ name: String) -> ColorToken? {
        Tokens.allColors.first { $0.name == name }
    }

    // MARK: Effort bar

    /// The steps have one colour: the level is read from how many are filled.
    @Test func effortStepsHaveOneColour() {
        #expect(EffortBarMetrics.fillToken == "data1")
        for count in 1...12 {
            for level in 0..<count {
                let filled = (0..<count).filter {
                    EffortBar.isFilled(step: $0, level: level, count: count)
                }
                #expect(filled == Array(0...level))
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
        // Green for what went well: Completed is grey in the iRaven design.
        #expect(ResultLine.colourToken(.success) == "stateRunning")
        #expect(ResultLine.colourToken(.failure) == "stateFailed")
    }

    // MARK: Switch and notice

    @Test func toggleMetricsAndLook() {
        #expect(ToggleMetrics.knobSize == ToggleMetrics.trackHeight - 2 * ToggleMetrics.knobInset)
        #expect(ToggleMetrics.knobTravel > 0)
        #expect(ToggleMetrics.duration == Tokens.Motion.hover)
        #expect(ToggleMetrics.focusRingWidth > ToggleMetrics.borderWidth)
        let on = ToggleLook(isOn: true)
        let off = ToggleLook(isOn: false)
        #expect(on.trackToken == "mark")
        #expect(off.trackToken == "field")
        #expect(off.lineToken == "fieldBorder")
        #expect(off.knobToken == "fieldBorder")
        #expect(on.lineToken == nil)
        #expect(on.knobOffset == -off.knobOffset)
        #expect(on.knobOffset > 0)
        #expect(on.accessibilityValue == "On")
        #expect(off.accessibilityValue == "Off")
        #expect(on.opacity == 1)
        #expect(ToggleLook(isOn: true, enabled: false).opacity == 0.4)
        #expect(on.slideDuration == Tokens.Motion.hover)
        #expect(ToggleLook(isOn: true, reduceMotion: true).slideDuration == nil)
    }

    /// A notice is a card like any other; its words are checked on a card in `ContrastTests`.
    @Test func aNoticeIsACard() {
        #expect(NoticeMetrics.radius == Tokens.Radius.card)
        #expect(NoticeMetrics.symbolSize == Tokens.SymbolSize.place)
    }
}
