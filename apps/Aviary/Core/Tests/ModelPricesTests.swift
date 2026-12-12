import Foundation
import Testing

@testable import AviaryAppCore

/// The API price table behind the session panel's cost (owner's request, 6 December 2026).
@Suite struct ModelPricesTests {
    @Test(arguments: [
        ("claude-opus-4-1-20250805", "claude-opus-4-1"),
        ("claude-opus-4-6[1m]", "claude-opus-4-6"),
        ("Claude-Sonnet-5-5", "claude-sonnet-5-5"),
        ("claude-haiku-4-5", "claude-haiku-4-5"),
    ])
    func keyStripsDateAndMark(id: String, key: String) {
        #expect(ModelPrices.key(id) == key)
    }

    @Test func costOfOneCall() throws {
        // Sonnet 5.5: 2 in, 0.10 cache read, 2.5 cache write, 10 out per million.
        let cost = try #require(
            ModelPrices.cost(
                model: "claude-sonnet-5-5", input: 1_000_000, cacheRead: 1_000_000,
                cacheWrite: 1_000_000, output: 1_000_000))
        #expect(abs(cost - 14.6) < 1e-9)
    }

    @Test func haikuLongPromptPriceStartsAbove100K() {
        #expect(ModelPrices.price(model: "claude-haiku-5-5", promptTokens: 100_000)?.input == 0.10)
        #expect(ModelPrices.price(model: "claude-haiku-5-5", promptTokens: 100_001)?.input == 0.50)
    }

    @Test func unknownModelHasNoCost() {
        #expect(
            ModelPrices.cost(model: "gpt-x", input: 10, cacheRead: 0, cacheWrite: 0, output: 1)
                == nil)
        #expect(
            ModelPrices.cost(model: nil, input: 10, cacheRead: 0, cacheWrite: 0, output: 1) == nil)
    }
}
