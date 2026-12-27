import Foundation
import Testing

@testable import AviaryAppCore

/// The models and names of the definitions, against the numbers the app
/// held in its code before.
struct ModelCatalogTests {
    typealias Row = (String, Double, Double, Double, Double)

    static let today: [Row] = [
        ("claude-fable-5-2", 8, 10, 0.20, 40), ("claude-mythos-5-2", 8, 10, 0.20, 40),
        ("claude-fable-5-1", 10, 12.5, 0.25, 50), ("claude-mythos-5-1", 10, 12.5, 0.25, 50),
        ("claude-fable-5", 10, 12.5, 1, 50), ("claude-mythos-5", 10, 12.5, 1, 50),
        ("claude-opus-5-5", 4, 5, 0.20, 20), ("claude-opus-5", 5, 6.25, 0.50, 25),
        ("claude-opus-4-8", 5, 6.25, 0.50, 25), ("claude-opus-4-7", 5, 6.25, 0.50, 25),
        ("claude-opus-4-6", 5, 6.25, 0.50, 25), ("claude-opus-4-5", 5, 6.25, 0.50, 25),
        ("claude-opus-4-1", 15, 18.75, 1.50, 75), ("claude-opus-4", 15, 18.75, 1.50, 75),
        ("claude-sonnet-5-5", 2, 2.5, 0.10, 10), ("claude-sonnet-5", 2, 2.5, 0.20, 10),
        ("claude-sonnet-4-6", 3, 3.75, 0.30, 15), ("claude-sonnet-4-5", 3, 3.75, 0.30, 15),
        ("claude-sonnet-4", 3, 3.75, 0.30, 15), ("claude-haiku-5-5", 0.10, 0.125, 0.01, 0.50),
        ("claude-haiku-4-5", 1, 1.25, 0.10, 5),
    ]

    @Test func theDefinitionsGiveTodaysPrices() {
        #expect(ModelCatalog.shared.entries.count == Self.today.count)
        for (id, input, write, read, output) in Self.today {
            #expect(
                ModelPrices.price(model: id)
                    == ModelCatalog.Price(
                        input: input, cacheWrite: write, cacheRead: read, output: output), "\(id)")
        }
        #expect(ModelPrices.price(model: "claude-haiku-5-5", promptTokens: 100_001)?.output == 2.50)
        for (alias, id) in [
            ("fable", "claude-fable-5-2"), ("mythos", "claude-mythos-5-2"),
            ("opus", "claude-opus-5-5"), ("sonnet", "claude-sonnet-5-5"),
            ("haiku", "claude-haiku-5-5"),
        ] {
            #expect(ModelPrices.price(model: alias) == ModelPrices.price(model: id), "\(alias)")
        }
        #expect(ModelPrices.readOn == "6 December 2026")
    }

    @Test func theNamesComeFromTheDefinitions() {
        #expect(SessionSettingsText.agentName(id: "claude-code") == "Claude Code")
        #expect(SessionSettingsText.agentName(id: "codex") == "Codex")
        #expect(SessionSettingsText.agentName(id: "nobody") == nil)
    }

    @Test func anUnknownModelHasNoPrice() {
        #expect(ModelPrices.price(model: "gpt-x") == nil)
        #expect(ModelPrices.price(model: "claude-opus-9") == nil)
        #expect(ModelName.short("gpt-x") == "gpt-x")
        #expect(
            ModelCatalog.load(folder: URL(fileURLWithPath: "/nonexistent-agents")).entries.isEmpty)
    }
}
