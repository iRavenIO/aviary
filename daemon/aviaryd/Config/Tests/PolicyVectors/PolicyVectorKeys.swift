import AviaryKit
import Foundation

@testable import AviaryConfig

/// The key table for a program in another language, `keys.json`, and the same table in
/// `docs/policy-contract.md`. Both come from the schemas; no answer is written by hand here.
enum KeyVectors {
    /// Every key a policy may name (class `policy`) and every one it may not (`preference`), once.
    /// The run section of one agent is left out: a policy names `run.*`.
    static func keys() -> [ConfigKeyInfo] {
        var seen = Set<String>()
        return (ConfigKeyTable.keys(for: .global) + ConfigKeyTable.keys(for: .project))
            .filter { $0.policyClass != nil && !$0.path.hasPrefix("agents.*.run.") }
            .filter { seen.insert($0.path).inserted }.sorted { $0.path < $1.path }
    }

    static func order(_ order: ConfigKeyInfo.Order?) -> JSONValue {
        switch order {
        case .lower?: return .string("lower")
        case .higher?: return .string("higher")
        case .more?: return .string("more")
        case .fewer?: return .string("fewer")
        case .chains(let chains)?: return .array(chains.map { .array($0) })
        case ConfigKeyInfo.Order.none?, nil: return .string("none")
        }
    }

    static func json(_ key: ConfigKeyInfo) -> JSONValue {
        var out: [String: JSONValue] = [
            "key": .string(key.path), "class": .string(key.policyClass?.rawValue ?? ""),
            "levels": .string(key.levels.map(\.rawValue).joined()),
        ]
        guard key.policyClass == .policy else { return .object(out) }
        if let merge = key.merge { out["merge"] = .string(merge.rawValue) }
        if PolicyDocument.isNumberKey(key.path.split(separator: ".").map(String.init), info: key) {
            out["number"] = .bool(true)
        }
        out["applies"] = .string(key.applies?.rawValue ?? "")
        out["part"] = .string(key.part?.rawValue ?? "")
        out["order"] = order(key.order)
        out["order_why"] = .string(key.orderReason ?? "")
        return .object(out)
    }

    // MARK: The table of the contract

    static let begin =
        "<!-- Made by `make vectors-write` from the schemas. Do not edit by hand. -->"
    static let end = "<!-- End of the made table. -->"

    private static func text(_ order: ConfigKeyInfo.Order?) throws -> String {
        switch order {
        case .lower?: return "The lower"
        case .higher?: return "The higher"
        case .more?: return "More entries"
        case .fewer?: return "Fewer entries"
        case .chains(let chains)?:
            return try chains.map { chain in
                try chain.map { value in
                    if case .string(let word) = value { return "`\(word)`" }
                    return "`\(try CanonicalJSON.string(value))`"
                }.joined(separator: ", ")
            }.joined(separator: "; ")
        case ConfigKeyInfo.Order.none?, nil: return "No order"
        }
    }

    static func table() throws -> String {
        var lines = [
            "| Key | Applies | Part | Stricter first | Why |", "|---|---|---|---|---|",
        ]
        let places = ["mac": "Mac", "cluster": "Cluster", "both": "Both"]
        for key in keys() where key.policyClass == .policy {
            lines.append(
                "| `\(key.path)` | \(places[key.applies?.rawValue ?? ""] ?? "") | "
                    + "\(key.part?.rawValue ?? "") | \(try text(key.order)) | "
                    + "\(key.orderReason ?? "") |")
        }
        return lines.joined(separator: "\n")
    }

    /// The contract with the table as the schemas have it now.
    static func contract(_ text: String) throws -> String {
        guard let from = text.range(of: begin), let to = text.range(of: end),
            from.upperBound < to.lowerBound
        else { throw VectorJSON.BadCase(description: "the contract has no place for the table") }
        return text[..<from.upperBound] + "\n\n" + (try table()) + "\n\n" + text[to.lowerBound...]
    }

    // MARK: Places

    static func places() throws -> [PolicyVector] {
        func one(_ name: String, _ what: String, _ body: String, _ place: String, _ keys: String...)
            -> PolicyVector
        {
            PolicyVector(
                name, what,
                ["policy": .string(DocumentVectors.head + body), "place": .string(place)],
                answer: VectorJSON.strings(keys))
        }
        let mixed = """
            force:
              run: {profile: strict, keepRunning: false, ports: [], env: {TZ: UTC}}
              vm: {standbyIdleSeconds: 60}
              mcp: {servers: {jira: {way: "off"}}}
            defaults: {run: {restart: never}}
            allow: {features.browser: [false]}

            """
        return [
            one(
                "cluster-names-them",
                "Forced keys of a Mac on a cluster; preset and limited ones are not named", mixed,
                "cluster", "run.keepRunning", "run.ports", "vm.standbyIdleSeconds"),
            one("mac-names-none", "Every key of today has a meaning on a Mac", mixed, "mac"),
            one(
                "nothing-forced", "No key is forced", "allow: {features.browser: [false]}\n",
                "cluster"),
            one(
                "both-places", "Keys of both places are never named",
                "force: {run: {network: {mode: blocked}}, failClosed: true}\n", "cluster"),
        ]
    }

    static func place(_ input: [String: JSONValue]) throws -> JSONValue {
        guard let policy = try PolicyAnswers.policy(input),
            let place = PolicyPlace(rawValue: input["place"]?.text ?? "")
        else { throw VectorJSON.BadCase(description: "no policy or place") }
        return VectorJSON.strings(policy.forcedKeysWithoutMeaning(in: place))
    }
}
