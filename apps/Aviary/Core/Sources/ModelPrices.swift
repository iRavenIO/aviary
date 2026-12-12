import Foundation

/// The API list prices of Claude models, in US dollars per million tokens (owner's request,
/// 6 December 2026: the session panel shows what a run would cost at API prices).
/// Source: https://docs.claude.com/en/docs/about-claude/pricing, read on 6 December 2026.
/// Cache writes use the 5-minute price, the one Claude Code uses. A model not in the table has
/// no price; its calls are left out of the cost and the panel says so.
public enum ModelPrices {
    public struct Price: Sendable, Equatable {
        public let input: Double
        public let cacheWrite: Double
        public let cacheRead: Double
        public let output: Double
    }

    /// The day the table was read, shown with the cost.
    public static let readOn = "6 December 2026"

    static let table: [String: Price] = {
        var t: [String: Price] = [:]
        func set(_ ids: [String], _ i: Double, _ w: Double, _ r: Double, _ o: Double) {
            for id in ids { t[id] = Price(input: i, cacheWrite: w, cacheRead: r, output: o) }
        }
        set(["claude-fable-5-2", "claude-mythos-5-2"], 8, 10, 0.20, 40)
        set(["claude-fable-5-1", "claude-mythos-5-1"], 10, 12.5, 0.25, 50)
        set(["claude-fable-5", "claude-mythos-5"], 10, 12.5, 1, 50)
        set(["claude-opus-5-5"], 4, 5, 0.20, 20)
        set(
            [
                "claude-opus-5", "claude-opus-4-8", "claude-opus-4-7", "claude-opus-4-6",
                "claude-opus-4-5",
            ], 5, 6.25, 0.50, 25)
        set(["claude-opus-4-1", "claude-opus-4"], 15, 18.75, 1.50, 75)
        set(["claude-sonnet-5-5"], 2, 2.5, 0.10, 10)
        set(["claude-sonnet-5"], 2, 2.5, 0.20, 10)
        set(["claude-sonnet-4-6", "claude-sonnet-4-5", "claude-sonnet-4"], 3, 3.75, 0.30, 15)
        set(["claude-haiku-5-5"], 0.10, 0.125, 0.01, 0.50)
        set(["claude-haiku-4-5"], 1, 1.25, 0.10, 5)
        return t
    }()

    /// Claude Haiku 5.5 costs more for a prompt over 100,000 tokens.
    static let haikuLong = Price(input: 0.50, cacheWrite: 0.625, cacheRead: 0.05, output: 2.50)
    static let haikuLongFrom: Int64 = 100_000

    /// The table's key for a model id: lower case, without a date suffix ("-20261001") and
    /// without a context mark ("[1m]").
    static func key(_ model: String) -> String {
        var id = model.lowercased().trimmingCharacters(in: .whitespaces)
        if let bracket = id.firstIndex(of: "[") { id = String(id[..<bracket]) }
        if let dash = id.lastIndex(of: "-") {
            let tail = id[id.index(after: dash)...]
            if tail.count == 8, tail.allSatisfy(\.isNumber) { id = String(id[..<dash]) }
        }
        return id
    }

    /// Claude Code's short names, as the newest model of each family (its own aliases).
    static let aliases = [
        "fable": "claude-fable-5-2", "mythos": "claude-mythos-5-2", "opus": "claude-opus-5-5",
        "sonnet": "claude-sonnet-5-5", "haiku": "claude-haiku-5-5",
    ]

    /// The price of a model; nil when the table does not hold it.
    public static func price(model: String, promptTokens: Int64 = 0) -> Price? {
        let raw = key(model)
        let id = aliases[raw] ?? raw
        if id == "claude-haiku-5-5", promptTokens > haikuLongFrom { return haikuLong }
        return table[id]
    }

    /// The cost of one model call in dollars; nil when the model has no price.
    public static func cost(
        model: String?, input: Int64?, cacheRead: Int64?, cacheWrite: Int64?, output: Int64?
    ) -> Double? {
        let i = input ?? 0
        let r = cacheRead ?? 0
        let w = cacheWrite ?? 0
        let o = output ?? 0
        guard let model, let p = price(model: model, promptTokens: i + r + w) else { return nil }
        let sum =
            Double(i) * p.input + Double(r) * p.cacheRead + Double(w) * p.cacheWrite
            + Double(o) * p.output
        return sum / 1_000_000
    }
}
