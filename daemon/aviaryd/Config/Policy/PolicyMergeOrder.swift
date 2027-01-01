import AviaryKit
import Foundation

/// A value as far as two of them are compared: texts by canonical equivalence, numbers by value,
/// maps without the order of their members (see `docs/policy-contract.md`).
indirect enum PolicyValueIdentity: Hashable {
    case null
    case bool(Bool)
    case number(Double)
    case text(String)
    case list([PolicyValueIdentity])
    case map([String: PolicyValueIdentity])

    init(_ node: ConfigNode) {
        switch node.value {
        case .null: self = .null
        case .bool(let flag): self = .bool(flag)
        case .int(let number): self = .number(Double(number))
        case .float(let number): self = .number(number)
        case .string(let text): self = .text(text)
        case .sequence(let items): self = .list(items.map(PolicyValueIdentity.init))
        case .mapping(let entries):
            self = .map(
                Dictionary(
                    entries.map { ($0.key, PolicyValueIdentity($0.value)) },
                    uniquingKeysWith: { _, later in later }))
        }
    }

    init(_ value: JSONValue) {
        switch value {
        case .null: self = .null
        case .bool(let flag): self = .bool(flag)
        case .number(let number): self = .number(number)
        case .string(let text): self = .text(text)
        case .array(let items): self = .list(items.map(PolicyValueIdentity.init))
        case .object(let members): self = .map(members.mapValues(PolicyValueIdentity.init))
        }
    }
}

/// The stricter one of two written values of a key, by the order the key table has from the
/// schemas (see `docs/policy-contract.md`).
enum PolicyOrder {
    /// Nil when the table knows none. For two lists it may be a new list.
    static func stricter(_ a: ConfigNode, _ b: ConfigNode, _ order: ConfigKeyInfo.Order?)
        -> ConfigNode?
    {
        let x = PolicyValueIdentity(a)
        let y = PolicyValueIdentity(b)
        if x == y { return a }
        switch order {
        case .lower?, .higher?:
            guard let left = amount(a), let right = amount(b) else { return nil }
            return left == right || (left < right) == (order == .lower) ? a : b
        case .more?: return both(a, b, all: true)
        case .fewer?: return both(a, b, all: false)
        case .chains(let chains)?:
            for chain in chains {
                let steps = chain.map(PolicyValueIdentity.init)
                if let i = steps.firstIndex(of: x), let j = steps.firstIndex(of: y) {
                    return i <= j ? a : b
                }
            }
            return nil
        case ConfigKeyInfo.Order.none?, nil: return nil
        }
    }

    /// A step of a chain as a value; the steps are texts and flags.
    static func node(_ step: JSONValue, mark: SourceMark) -> ConfigNode? {
        switch step {
        case .string(let text): ConfigNode(.string(text), mark: mark)
        case .bool(let flag): ConfigNode(.bool(flag), mark: mark)
        default: nil
        }
    }

    /// A number itself, or the bytes of a size such as `8 GB`.
    static func amount(_ node: ConfigNode) -> Double? {
        if let number = node.double { return number }
        guard let text = node.string else { return nil }
        for (suffix, unit) in [("MB", Double(1 << 20)), ("GB", Double(1 << 30))]
        where text.hasSuffix(suffix) {
            var digits = String(text.dropLast(suffix.count))
            if digits.hasSuffix(" ") { digits.removeLast() }
            guard !digits.isEmpty, digits.allSatisfy({ "0123456789".contains($0) }),
                let number = Double(digits), (number * unit).isFinite
            else { return nil }
            return number * unit
        }
        return nil
    }

    /// All entries of two lists, or the common ones, each once, in the order of the first list
    /// and then of the second.
    static func both(_ a: ConfigNode, _ b: ConfigNode, all: Bool) -> ConfigNode? {
        guard let left = a.sequence, let right = b.sequence else { return nil }
        let inRight = Set(right.map(PolicyValueIdentity.init))
        var seen = Set<PolicyValueIdentity>()
        var out: [ConfigNode] = []
        for (entries, wanted) in [(left, all), (all ? right : [], true)] {
            for entry in entries {
                let identity = PolicyValueIdentity(entry)
                if !seen.contains(identity) && (wanted || inRight.contains(identity)) {
                    seen.insert(identity)
                    out.append(entry)
                }
            }
        }
        return ConfigNode(.sequence(out), mark: a.mark)
    }
}
