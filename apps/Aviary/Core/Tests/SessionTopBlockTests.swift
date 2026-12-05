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
