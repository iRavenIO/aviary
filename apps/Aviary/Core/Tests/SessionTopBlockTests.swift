import Testing

@testable import AviaryAppCore

/// The pure helpers of the session panel's top block (ruling G11 of the premium plan).
@Suite struct SessionTopBlockTests {
    @Test func costFactorIsThePriceAgainstTheCheapest() {
        let prices = ["small": 1.0, "middle": 3.0, "large": 15.0]
        #expect(SessionSettingsText.modelCostFactor(model: "small", prices: prices) == 1)
        #expect(SessionSettingsText.modelCostFactor(model: "middle", prices: prices) == 3)
        #expect(SessionSettingsText.modelCostFactor(model: "large", prices: prices) == 15)
    }

    @Test func noFactorWithoutAUsableTable() {
        #expect(SessionSettingsText.modelCostFactor(model: "a", prices: [:]) == nil)
        #expect(SessionSettingsText.modelCostFactor(model: nil, prices: ["a": 1]) == nil)
        #expect(SessionSettingsText.modelCostFactor(model: "b", prices: ["a": 1]) == nil)
        #expect(SessionSettingsText.modelCostFactor(model: "a", prices: ["a": 1, "b": 0]) == nil)
        #expect(SessionSettingsText.modelCostFactor(model: "a", prices: ["a": 2, "b": -1]) == nil)
        #expect(SessionSettingsText.modelCostFactor(model: "a", prices: ["a": 0]) == nil)
        #expect(
            SessionSettingsText.modelCostFactor(model: "a", prices: ["a": 1, "b": .infinity])
                == nil)
        #expect(
            SessionSettingsText.modelCostFactor(model: "a", prices: ["a": 1, "b": .nan]) == nil)
    }

    /// Owner's request, 6 December 2026: the panel names the model in full, never a letter;
    /// Auto is the word alone (its steps show the model); Default follows the model the run uses.
    @Test func theModelIsShownByItsName() {
        #expect(SessionSettingsText.modelShownName(setting: "claude-fable-5-2", running: nil)
            == "Fable 5.2")
        #expect(SessionSettingsText.modelShownName(setting: "fable", running: "Opus") == "Fable")
        #expect(SessionSettingsText.modelShownName(
            setting: SessionSettingsText.autoModelId, running: "Sonnet") == "Auto")
        #expect(SessionSettingsText.modelShownName(
            setting: SessionSettingsText.autoModelId, running: nil) == "Auto")
        #expect(SessionSettingsText.modelShownName(setting: nil, running: "Opus 5.5")
            == "Default · Opus 5.5")
        #expect(SessionSettingsText.modelShownName(setting: "", running: nil) == "Default")
    }

    /// Owner's request, 6 December 2026: models step by price, cheapest first; aliases price
    /// as their newest model; a model with no price is left off; always five steps, like the
    /// effort, the cheapest filling one and the costliest all five.
    @Test func theModelLadderFollowsThePrice() {
        let models = ["fable", "opus", "sonnet", "haiku", "claude-opus-5-5", "gpt-x"]
        let fable = SessionSettingsText.modelLadder(models: models, current: "fable")
        #expect(fable?.count == 5)
        #expect(fable?.level == 4)
        #expect(SessionSettingsText.modelLadder(models: models, current: "sonnet")?.level == 1)
        #expect(SessionSettingsText.modelLadder(models: models, current: "haiku")?.level == 0)
        #expect(
            SessionSettingsText.modelLadder(models: models, current: "claude-opus-5-5")?.level
                == 3)
        #expect(SessionSettingsText.modelLadder(models: models, current: "gpt-x")?.level == nil)
        #expect(SessionSettingsText.modelLadder(models: models, current: nil)?.level == nil)
        #expect(SessionSettingsText.modelLadder(models: ["sonnet", "gpt-x"], current: nil) == nil)
    }

    /// Owner's request, 6 December 2026: five sizes from 200K to 1M, like the effort; a saved
    /// number between steps fills the step under it.
    @Test func theContextSizeLadderStaysInItsRange() {
        let full = ContextSizeChoices.ladderSteps(range: 1_000...1_000_000, current: nil)
        #expect(full == [200_000, 400_000, 600_000, 800_000, 1_000_000])
        let steps = ContextSizeChoices.ladderSteps(range: 1_000...500_000, current: nil)
        #expect(steps == [200_000, 400_000])
        #expect(
            ContextSizeChoices.ladderSteps(range: 1_000...1_000_000, current: .tokens(300_000))
                == full)
        #expect(ContextSizeChoices.ladderStep(.tokens(400_000), steps: full).level == 1)
        #expect(ContextSizeChoices.ladderStep(.tokens(300_000), steps: full).level == 0)
        #expect(ContextSizeChoices.ladderStep(.tokens(300_000), steps: full).word == "300K")
        #expect(ContextSizeChoices.ladderLevel(100_000, steps: full) == 0)
        #expect(ContextSizeChoices.ladderLevel(1_000_000, steps: full) == 4)
        #expect(ContextSizeChoices.ladderStep(.aviaryDecides, steps: steps).word == "Auto")
        #expect(ContextSizeChoices.ladderStep(.agentDefault, steps: steps).level == nil)
        for choice in [ContextSizeChoice.agentDefault, .aviaryDecides, .tokens(200_000)] {
            #expect(
                ContextSizeChoices.choice(pickerId: ContextSizeChoices.pickerId(choice))
                    == choice)
        }
        #expect(ContextSizeChoices.choice(pickerId: "x") == nil)
    }

    @Test func effortIndexFollowsTheList() {
        let levels = ["low", "medium", "high", "xhigh", "max"]
        #expect(SessionSettingsText.effortIndex("low", levels: levels) == 0)
        #expect(SessionSettingsText.effortIndex("high", levels: levels) == 2)
        #expect(SessionSettingsText.effortIndex("max", levels: levels) == 4)
    }

    @Test func defaultAndUnknownEffortHaveNoIndex() {
        let levels = ["low", "medium", "high"]
        #expect(SessionSettingsText.effortIndex(nil, levels: levels) == nil)
        #expect(SessionSettingsText.effortIndex("", levels: levels) == nil)
        #expect(SessionSettingsText.effortIndex("ultra", levels: levels) == nil)
        #expect(SessionSettingsText.effortIndex("low", levels: []) == nil)
    }
}
