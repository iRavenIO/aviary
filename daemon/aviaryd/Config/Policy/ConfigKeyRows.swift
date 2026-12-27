import AviaryKit
import Foundation

/// What a policy says about one key: forced, defaulted or limited by `allow`.
public struct PolicyKeyFacts: Sendable, Equatable {
    public let policyId: String
    public let policyVersion: Int?
    /// True when the policy forces the key (`force`, or a forced `run.profile` that expands to it).
    public let locked: Bool
    /// The set or range a lower level may choose, as limits; nil when `allow` names none.
    public let allowed: RunSettingLimits?
}

/// The rows of `configKeys` and the policy facts the run tab reads.
public enum ConfigKeyRows {
    /// The policy's facts about `keys`, or nil when it says nothing about the key.
    public static func facts(keys: [String], under policy: PolicyDocument?) -> PolicyKeyFacts? {
        guard let policy else { return nil }
        let path = KeyPath(keys.map { .key($0) })
        // A forced `add` or `ceiling` list keeps the lower levels' entries and adds the policy's
        // the person may still add to it, so the key is not locked.
        let locked =
            PolicyGate.forcedValue(at: path, policy) != nil && !PolicyGate.forcedListAdds(path)
        let rule = policy.allowRule(for: path)
        let limits = rule.flatMap(Self.limits(of:))
        let defaulted = policy.defaults.node(at: path) != nil
        let forced = locked || PolicyGate.forcedValue(at: path, policy) != nil
        guard forced || limits != nil || defaulted else { return nil }
        // A merged or closed policy has no version of its own: the documents that say something
        // about the key are named.
        var named = (policy.id, policy.isClosed ? nil : Int?.some(policy.version))
        if !policy.parts.isEmpty {
            let saying = policy.parts.filter { Self.facts(keys: keys, under: $0) != nil }
            let from = saying.isEmpty ? policy.parts : saying
            named =
                from.count == 1
                ? (from[0].id, from[0].version)
                : (from.map { "\($0.id) (version \($0.version))" }.joined(separator: ", "), nil)
        }
        return PolicyKeyFacts(
            policyId: named.0, policyVersion: named.1, locked: locked, allowed: limits)
    }

    /// The limits one `allow` rule gives. Patterns of a ceiling list are not limits of a
    /// scalar and give none.
    static func limits(of rule: PolicyAllowRule) -> RunSettingLimits? {
        switch rule.form {
        case .values(let values):
            return RunSettingLimits(choices: values.map(PolicyAllowRule.text))
        case .range(let min, let max):
            return RunSettingLimits(
                minimum: min.map { clamped($0.rounded(.up)) },
                maximum: max.map { clamped($0.rounded(.down)) })
        case .patterns: return nil
        }
    }

    /// A bound as an `Int`; a bound beyond `Int` or not a number is cut to the nearest `Int`.
    public static func clamped(_ bound: Double) -> Int {
        if bound.isNaN { return 0 }
        if bound >= Double(Int.max) { return Int.max }
        if bound <= Double(Int.min) { return Int.min }
        return Int(bound)
    }

    /// `base` narrowed by `allowed`: only the allowed words stay, and a range is the overlap.
    public static func narrow(_ base: RunSettingLimits?, by allowed: RunSettingLimits)
        -> RunSettingLimits
    {
        var result = base ?? RunSettingLimits()
        if let words = allowed.choices {
            result.choices = words
            result.unavailable = result.unavailable?.filter(words.contains)
            if result.unavailable?.isEmpty == true { result.unavailable = nil }
        }
        if let low = allowed.minimum { result.minimum = max(result.minimum ?? low, low) }
        if let high = allowed.maximum { result.maximum = min(result.maximum ?? high, high) }
        return result
    }

    /// Every key of class policy or preference of the Global and Project kinds, with the value
    /// a run would get from the built-in defaults, the policy and Global (no project, no run).
    /// It is the run's own fold (`PrecedenceFold.fold`), so the two cannot drift. A key with a
    /// `*` step stands once, with its pattern path.
    public static func make(snapshot: ConfigSnapshot, resolver: RunConfigResolver)
        -> ConfigKeysReply
    {
        let policy = snapshot.policyInForce
        let folded = PrecedenceFold.fold(
            resolver.levels(global: snapshot.global, project: nil, runOverrides: nil),
            policy: policy)
        var seen = Set<String>()
        var rows: [ConfigKeyRow] = []
        let table = ConfigKeyTable.keys(for: .global) + ConfigKeyTable.keys(for: .project)
        for info in table where info.policyClass != nil {
            guard !info.path.hasPrefix(Self.perAgentRunPrefix) else { continue }
            guard seen.insert(info.path).inserted else { continue }
            let keys = info.path.split(separator: ".").map(String.init)
            let path = KeyPath(keys.map { .key($0) })
            var shown: (value: String?, values: [String]?) = (nil, nil)
            var source = ConfigKeySource.default
            var keyFacts = Self.facts(keys: keys, under: policy)
            if keys.contains("*") {
                // A `*` step stands for every entry: show what the policy forces for the
                // entries it names, as one value when they agree.
                let forced = Self.forcedEntries(keys: keys, policy: policy)
                if let first = forced.first {
                    let texts = forced.map { text(of: $0.node) }
                    if texts.allSatisfy({ $0.value == texts[0].value }) { shown = texts[0] }
                    source = .policy
                    keyFacts =
                        forced.compactMap { Self.facts(keys: $0.keys, under: policy) }
                        .first { $0.locked } ?? Self.facts(keys: first.keys, under: policy)
                }
            } else if let node = folded.value(at: path), !node.isNull {
                shown = text(of: node)
                source = Self.source(of: folded.origins[path]?.level)
            } else if let fallback = info.defaultValue {
                shown = text(of: fallback)
            }
            // ADR 0015: the administrator's file closes the server's two keys.
            if keys.first == "server", keys.count == 2 {
                let text = keys[1] == "address" ? snapshot.server.address : snapshot.server.clientId
                if snapshot.server.source == .managed {
                    rows.append(
                        ConfigKeyRow(
                            path: info.path, title: info.title ?? info.path,
                            group: info.group ?? RunSettingGroupName.advanced.rawValue,
                            help: info.help ?? "", value: text, source: .policy, locked: true,
                            policyId: "managed.yaml"))
                    continue
                }
                if shown.value == nil { shown = (text, nil) }
            }
            rows.append(
                ConfigKeyRow(
                    path: info.path, title: info.title ?? info.path,
                    group: info.group ?? RunSettingGroupName.advanced.rawValue,
                    help: info.help ?? "", value: shown.value, values: shown.values,
                    source: source, locked: keyFacts?.locked ?? false, policyId: keyFacts?.policyId,
                    policyVersion: keyFacts?.policyVersion, limits: keyFacts?.allowed))
        }
        return ConfigKeysReply(rows: rows)
    }

    /// A policy sets run keys under `run` only, so these rows are not listed.
    static let perAgentRunPrefix = "agents.*.run."

    /// The concrete keys the policy forces that match a path with `*` steps, and their values.
    static func forcedEntries(keys: [String], policy: PolicyDocument?) -> [(
        keys: [String], node: ConfigNode
    )] {
        guard let policy else { return [] }
        var found: [(keys: [String], node: ConfigNode)] = []
        func walk(_ node: ConfigNode, _ index: Int, _ prefix: [String]) {
            if index == keys.count {
                if !node.isNull { found.append((prefix, node)) }
                return
            }
            if keys[index] == "*" {
                for entry in node.entries ?? [] {
                    walk(entry.value, index + 1, prefix + [entry.key])
                }
            } else if let entry = node.entry(keys[index]) {
                walk(entry.value, index + 1, prefix + [keys[index]])
            }
        }
        walk(policy.force, 0, [])
        return found
    }

    /// The value of each key in the built-in level alone (the schema's `default` may differ
    /// from it), as the listing prints it: a list as `[a, b]`.
    public static func builtInDefaults(resolver: RunConfigResolver) -> [String: String] {
        let folded = PrecedenceFold.fold(
            resolver.levels(global: nil, project: nil, runOverrides: nil), policy: nil)
        var out: [String: String] = [:]
        for info in ConfigKeyTable.keys(for: .global) + ConfigKeyTable.keys(for: .project) {
            let keys = info.path.split(separator: ".").map(String.init)
            guard !keys.contains("*"),
                let node = folded.value(at: KeyPath(keys.map { .key($0) })), !node.isNull
            else { continue }
            let shown = text(of: node)
            if let items = shown.values {
                out[info.path] = "[" + items.joined(separator: ", ") + "]"
            } else if let word = shown.value {
                out[info.path] = word
            }
        }
        return out
    }

    static func source(of level: ConfigLevel?) -> ConfigKeySource {
        switch level {
        case .policyDefault?: return .policyDefault
        case .global?: return .global
        case .policy?: return .policy
        case .project?, .projectAgent?: return .project
        default: return .default
        }
    }

    static func text(of node: ConfigNode) -> (value: String?, values: [String]?) {
        if let items = node.sequence {
            let shown = items.map(PolicyAllowRule.text)
            return (shown.joined(separator: ", "), shown)
        }
        if node.entries != nil { return (nil, nil) }
        return (PolicyAllowRule.text(node), nil)
    }

    static func text(of value: JSONValue) -> (value: String?, values: [String]?) {
        switch value {
        case .null, .object: return (nil, nil)
        case .bool(let flag): return (flag ? "true" : "false", nil)
        case .number(let number): return (PolicyAllowRule.number(number), nil)
        case .string(let word): return (word, nil)
        case .array(let items):
            let shown = items.compactMap { text(of: $0).value }
            return (shown.joined(separator: ", "), shown)
        }
    }
}
