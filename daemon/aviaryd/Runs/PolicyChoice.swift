import AviaryConfig
import AviaryKit

/// The values the Mac puts in for a key that the configuration leaves without one. A key the
/// policy limits gets a value inside the limit, or the run is refused.
enum PolicyChoice {
    /// `own` when the policy allows it, else the first allowed word.
    static func word(_ policy: PolicyDocument?, _ path: KeyPath, own: String)
        throws(AviaryError) -> String
    {
        guard let policy, let rule = limit(policy, path) else { return own }
        if allows(rule, .string(own)) { return own }
        if case .values(let values) = rule.form, let first = values.lazy.compactMap(\.string).first
        {
            return first
        }
        throw refusal(policy, path, rule)
    }

    /// `own` when the policy allows it, else the other answer.
    static func flag(_ policy: PolicyDocument?, _ path: KeyPath, own: Bool)
        throws(AviaryError) -> Bool
    {
        guard let policy, let rule = limit(policy, path) else { return own }
        for value in [own, !own] where allows(rule, .bool(value)) { return value }
        throw refusal(policy, path, rule)
    }

    /// The largest allowed whole number, at least 1, that is not above `want`, else the
    /// smallest allowed one. A nil `want` is "no end": the largest allowed number then, or nil
    /// when the policy names none. Refuses only when no whole number is allowed.
    static func number(_ policy: PolicyDocument?, _ path: KeyPath, want: Int?)
        throws(AviaryError) -> Int?
    {
        guard let policy, let rule = limit(policy, path) else { return want }
        switch rule.form {
        case .range(let min, let max):
            let top = max.flatMap { Int(exactly: $0.rounded(.down)) }
            let bottom = Swift.max(min.flatMap { Int(exactly: $0.rounded(.up)) } ?? 1, 1)
            guard let value = [want, top].compactMap({ $0 }).min() else { return nil }
            if value >= bottom { return value }
            if bottom <= top ?? .max { return bottom }
        case .values(let values):
            let usable = values.compactMap(\.wholeNumber).filter { $0 >= 1 }
            let below = usable.filter { $0 <= want ?? .max }.max()
            if let value = below ?? usable.min() { return value }
        case .patterns:
            return want
        }
        throw refusal(policy, path, rule)
    }

    /// `own` bytes when the policy allows a size of that many, else the largest allowed size
    /// below it, else the smallest one. `bytes` reads a size; nil for one this Mac cannot use.
    static func size(
        _ policy: PolicyDocument?, _ path: KeyPath, own: UInt64, bytes: (String) -> UInt64?
    ) throws(AviaryError) -> UInt64 {
        guard let policy, let rule = limit(policy, path) else { return own }
        if case .values(let values) = rule.form {
            let usable = values.compactMap(\.string).compactMap(bytes)
            if let value = usable.filter({ $0 <= own }).max() ?? usable.min() { return value }
        }
        throw refusal(policy, path, rule)
    }

    /// The rule of a set or a range. A ceiling of a list limits no single value.
    private static func limit(_ policy: PolicyDocument, _ path: KeyPath) -> PolicyAllowRule? {
        guard let rule = policy.allowRule(for: path) else { return nil }
        if case .patterns = rule.form { return nil }
        return rule
    }

    private static func allows(_ rule: PolicyAllowRule, _ value: ConfigNode.Value) -> Bool {
        rule.allows(ConfigNode(value, mark: rule.mark))
    }

    private static func refusal(
        _ policy: PolicyDocument, _ path: KeyPath, _ rule: PolicyAllowRule
    ) -> AviaryError {
        AviaryError(
            .configInvalid,
            message: "\(policy.label) allows no value of \(path.description) that this Mac can "
                + "use (\(rule.summary)), so the run cannot start. Ask the policy's "
                + "administrator to change the limit.")
    }
}
