import Foundation

/// The API list prices of Claude models, in US dollars per million tokens (the session panel shows what a run would cost at API prices).
/// Source: https://docs.claude.com/en/docs/about-claude/pricing.
/// Cache writes use the 5-minute price, the one Claude Code uses. A model not in the table has
/// no price; its calls are left out of the cost and the panel says so.
public enum ModelPrices {
    public typealias Price = ModelCatalog.Price

    public static let readOn = ModelCatalog.shared.pricesReadOn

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

    /// The price of `model` by the definitions, or nil for a model none of them lists.
    public static func price(model: String, promptTokens: Int64 = 0) -> Price? {
        let catalog = ModelCatalog.shared
        let raw = key(model)
        guard let entry = catalog.entries[catalog.aliases[raw] ?? raw] else { return nil }
        if let from = entry.longFrom, let long = entry.long, promptTokens > from { return long }
        return entry.price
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
