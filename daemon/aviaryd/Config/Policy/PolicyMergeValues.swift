import AviaryKit
import Foundation

/// The values of two or more documents, key by key (ADR 0014, rules 5 to 18).
struct PolicyMerger {
    /// The values of one key in a section of the layers.
    struct Claims {
        let keys: [String]
        let order: ConfigKeyInfo.Order?
        var by: [Int]
        /// The layers of `by` that write the key itself. The others give it with a profile.
        var named: [Int] = []
        var values: [ConfigNode]

        var path: String { KeyPath(keys.map { .key($0) }).description }
    }

    let layers: [PolicyMerge.Taken]
    let governs: [Bool]
    var conflicts: [PolicyMergeRefusal.Conflict] = []
    var warnings: [Diagnostic] = []
    /// The conflicts that closed a key in place of refusing.
    var closed: [PolicyMergeRefusal.Conflict] = []
    private let closesKeys: Bool
    private var forced: [[String]: Claims] = [:]

    init(layers: [PolicyMerge.Taken], closesKeys: Bool) {
        self.closesKeys = closesKeys
        self.layers = layers
        governs = layers.map(\.document.governsAgent)
    }

    private static let mark = SourceMark(file: PolicyMerge.file, line: 1, column: 1)

    private mutating func conflict(_ key: String, _ a: Int, _ b: Int, _ reason: String) {
        conflicts.append(
            .init(key: key, first: layers[a].name, second: layers[b].name, reason: reason))
    }

    // MARK: Collecting

    /// The names of a path, without its indices.
    private static func steps(_ path: KeyPath) -> [String] {
        path.components.compactMap { component in
            if case .key(let step) = component { return step }
            return nil
        }
    }

    /// The keys of class `policy` that a section names.
    private static func keys(of node: ConfigNode, at path: [String])
        -> [(keys: [String], value: ConfigNode)]
    {
        var found: [(keys: [String], value: ConfigNode)] = []
        for entry in node.entries ?? [] {
            let below = path + [entry.key]
            let info = PolicyDocument.keyInfo(for: below)
            if info?.policyClass == .policy {
                found.append((below, entry.value))
            } else if info?.policyClass == nil {
                found += keys(of: entry.value, at: below)
            }
        }
        return found
    }

    /// The keys that the layers set in a section. A profile stands there with the keys it sets
    /// too, but for the ones its document writes beside it (rule 10). Each variable of
    /// `run.env` is a key (rule 9).
    /// `brings` says whether the profile of a layer brings one of its keys.
    private func collect(
        _ section: (PolicyDocument) -> ConfigNode,
        brings: (Int, ConfigNode, [String], ConfigNode) -> Bool = { _, _, _, _ in true }
    ) -> [Claims] {
        var found: [Claims] = []
        var at: [[String]: Int] = [:]
        for (i, layer) in layers.enumerated() {
            func add(_ keys: [String], _ value: ConfigNode, _ table: [String], named: Bool) {
                if let index = at[keys] {
                    found[index].by.append(i)
                    found[index].values.append(value)
                } else {
                    at[keys] = found.count
                    found.append(
                        Claims(
                            keys: keys, order: PolicyDocument.keyInfo(for: table)?.order, by: [i],
                            values: [value]))
                }
                if named, let index = at[keys] { found[index].named.append(i) }
            }
            let settings = section(layer.document)
            for written in Self.keys(of: settings, at: []) {
                if written.keys == ["run", "env"] {
                    for variable in written.value.entries ?? [] {
                        let keys = written.keys + [variable.key]
                        add(keys, variable.value, written.keys, named: true)
                    }
                } else {
                    add(written.keys, written.value, written.keys, named: true)
                }
            }
            guard let written = settings.node(at: PrecedenceFold.profileKey),
                let name = written.string,
                let profile = SecurityProfile(rawValue: name)
            else { continue }
            for (key, value) in profile.expansion where settings.node(at: key) == nil {
                let keys = Self.steps(key)
                let node = ConfigNode(.string(value), mark: Self.mark)
                if brings(i, written, keys, node) { add(keys, node, keys, named: false) }
            }
        }
        return found
    }

    // MARK: One key

    /// The value that is as strict as every other one, and the layer it is of. Without one, two
    /// layers whose values have no order.
    private static func strictest(_ claims: Claims)
        -> (value: ConfigNode?, holder: Int, between: (Int, Int))
    {
        let first = claims.by[0]
        if claims.order == .more || claims.order == .fewer {
            var value = claims.values[0]
            for (i, other) in claims.values.enumerated().dropFirst() {
                guard let next = PolicyOrder.stricter(value, other, claims.order) else {
                    return (nil, first, (first, claims.by[i]))
                }
                value = next
            }
            return (value, first, (first, first))
        }
        var between: (Int, Int)?
        for (i, candidate) in claims.values.enumerated() {
            var wins = true
            for (j, other) in claims.values.enumerated() {
                let best = PolicyOrder.stricter(candidate, other, claims.order)
                if best == nil && between == nil { between = (claims.by[i], claims.by[j]) }
                wins = wins && best.map { PolicyValueIdentity($0) == .init(candidate) } == true
            }
            if wins { return (candidate, claims.by[i], between ?? (first, first)) }
        }
        return (nil, first, between ?? (first, first))
    }

    /// The limit of one key in a list of rules: the one written for exactly that path, else the
    /// first one whose `*` fits.
    private static func rule(_ keys: [String], in rules: [PolicyAllowRule]) -> PolicyAllowRule? {
        rules.first { $0.keys == keys }
            ?? rules.first { $0.keys.contains("*") && PolicyDocument.matching($0.keys, keys) }
    }

    /// The limit that a layer sets for the values of the others (rules 13 and 17).
    private func limit(of layer: Int, _ keys: [String]) -> PolicyAllowRule? {
        let document = layers[layer].document
        if governs[layer],
            let closed = document.channelRule(for: KeyPath(keys.map { .key($0) }))
        {
            return closed
        }
        var wanted = keys
        if keys.count == 3 && keys[0] == "run" && keys[1] == "env" { wanted.removeLast() }
        return Self.rule(wanted, in: document.allow)
    }

    /// The first layer whose limit the value breaks. The layers that set the key themselves are
    /// not asked.
    private func outside(_ claims: Claims, _ value: ConfigNode) -> (Int, PolicyAllowRule)? {
        for i in layers.indices where !claims.by.contains(i) {
            guard let rule = limit(of: i, claims.keys) else { continue }
            let broken: Bool
            if case .patterns = rule.form, let items = value.sequence {
                broken = !items.allSatisfy(rule.allowsEntry)
            } else {
                broken = !rule.allows(value)
            }
            if broken { return (i, rule) }
        }
        return nil
    }

    /// The first layer whose limit a preset breaks. A preset is no rule of its document, so the
    /// document's own limit holds for it as well, as the fold holds it for one document alone:
    /// a set or a range that is written there. The entries of a list are left to the fold.
    private func presetOutside(_ own: Int, _ keys: [String], _ value: ConfigNode)
        -> (Int, PolicyAllowRule)?
    {
        let one = Claims(keys: keys, order: nil, by: [own], values: [value])
        if let found = outside(one, value) { return found }
        guard let rule = Self.rule(keys, in: layers[own].document.allow) else { return nil }
        if case .patterns = rule.form { return nil }
        return rule.allows(value) ? nil : (own, rule)
    }

    /// The first layer whose own limit refuses a value that the layer gives only with a profile.
    private func outsideItsProfile(_ claims: Claims, _ value: ConfigNode)
        -> (Int, PolicyAllowRule)?
    {
        for i in claims.by where !claims.named.contains(i) {
            guard let rule = Self.rule(claims.keys, in: layers[i].document.allow) else { continue }
            if case .patterns = rule.form { continue }
            if !rule.allows(value) { return (i, rule) }
        }
        return nil
    }

    /// The profile that the merged presets leave in force: the one of the profile presets that
    /// holds, or else the one that stands in for them.
    private func standingProfile(_ merged: [PolicyAllowRule]) -> SecurityProfile? {
        let keys = ["run", "profile"]
        var left = Claims(
            keys: keys, order: PolicyDocument.keyInfo(for: keys)?.order, by: [], values: [])
        for (i, layer) in layers.enumerated() {
            guard let value = layer.document.defaults.node(at: PrecedenceFold.profileKey),
                presetOutside(i, keys, value) == nil
            else { continue }
            left.by.append(i)
            left.values.append(value)
        }
        let value =
            left.values.isEmpty
            ? Self.rule(keys, in: merged)?.firstAllowed
            : Self.strictest(left).value ?? left.values[0]
        return value?.string.flatMap(SecurityProfile.init(rawValue:))
    }

    // MARK: force

    /// The value that closes a key for everybody: no chain of the key begins with another one, and no
    /// limit refuses it (ADR 0020).
    private func closing(_ claims: Claims) -> ConfigNode? {
        guard closesKeys, case .chains(let chains)? = claims.order,
            let first = chains.first?.first, chains.allSatisfy({ $0.first == first }),
            let value = PolicyOrder.node(first, mark: Self.mark),
            outside(claims, value) == nil, outsideItsProfile(claims, value) == nil
        else { return nil }
        return value
    }

    mutating func force() -> ConfigNode {
        var top: [ConfigNode.Entry] = []
        for claims in collect(\.force) {
            func hold(_ value: ConfigNode, _ merger: inout PolicyMerger) {
                merger.forced[claims.keys] = claims
                Self.put(Self.marked(value), at: claims.keys[...], into: &top)
            }
            func disagree(_ a: Int, _ b: Int, _ reason: String, _ merger: inout PolicyMerger) {
                merger.conflict(claims.path, a, b, reason)
                if let value = merger.closing(claims), let found = merger.conflicts.popLast() {
                    merger.closed.append(found)
                    hold(value, &merger)
                }
            }
            let found = Self.strictest(claims)
            guard let value = found.value else {
                disagree(
                    found.between.0, found.between.1,
                    "both force the key, the values differ, and none of them is known to be "
                        + "stricter", &self)
                continue
            }
            if let (layer, rule) = outside(claims, value) {
                disagree(
                    found.holder, layer,
                    "one forces \(PolicyAllowRule.text(value)), which is outside the limit of "
                        + "the other; \(rule.summary)", &self)
                continue
            }
            if let (layer, rule) = outsideItsProfile(claims, value) {
                // No document names the value, so the fold gives the key the first allowed one.
                if let named = claims.named.first {
                    disagree(
                        named, layer,
                        "one forces \(PolicyAllowRule.text(value)), which is outside the limit "
                            + "of the other; \(rule.summary)", &self)
                }
                continue
            }
            hold(value, &self)
        }
        rulesTakenAway()
        let force = ConfigNode(.mapping(top), mark: Self.mark)
        for fault in PolicyMeaning.check(force, name: "force").faults {
            // Each document passed this alone, so it takes two to break it (rule 12).
            let path = Array(
                Self.steps((try? KeyPath(parsing: fault.keyPath)) ?? KeyPath()).dropFirst())
            let claims = forced[path]
            let by = claims.map(\.by) ?? []
            conflict(
                KeyPath(path.map { .key($0) }).description, by.count > 1 ? by[0] : 0,
                by.count > 1 ? by[1] : 1, "together: \(fault.problem)")
        }
        return force
    }

    /// The network rules that one document forces and another one takes away (rule 11).
    private mutating func rulesTakenAway() {
        let disable = KeyPath(keys: "run", "network", "disable")
        for (i, a) in layers.enumerated() {
            let off = Set((a.document.force.node(at: disable)?.sequence ?? []).compactMap(\.string))
            for (j, b) in layers.enumerated()
            where i != j && !off.isEmpty && b.document.force.node(at: disable) == nil {
                let rules = b.document.force.node(at: PolicyGate.networkAllowPath)?.sequence ?? []
                for id in rules.compactMap({ $0["id"]?.string }) where off.contains(id) {
                    conflict(
                        PolicyGate.networkAllowPath.description, j, i,
                        "one forces the rule \(id), and the other one takes it away")
                }
            }
        }
    }

    private static func put(
        _ value: ConfigNode, at keys: ArraySlice<String>, into entries: inout [ConfigNode.Entry]
    ) {
        guard let key = keys.first else { return }
        let index = entries.firstIndex { $0.key == key }
        var node = value
        if keys.count > 1 {
            var below = index.flatMap { entries[$0].value.entries } ?? []
            put(value, at: keys.dropFirst(), into: &below)
            node = ConfigNode(.mapping(below), mark: mark)
        }
        let entry = ConfigNode.Entry(key: key, keyMark: mark, value: node)
        if let index { entries[index] = entry } else { entries.append(entry) }
    }

    /// The value with the marks of the merged policy, so that a finding in it is the policy's.
    private static func marked(_ node: ConfigNode) -> ConfigNode {
        switch node.value {
        case .sequence(let items):
            return ConfigNode(.sequence(items.map(marked)), mark: mark)
        case .mapping(let entries):
            return ConfigNode(
                .mapping(
                    entries.map {
                        ConfigNode.Entry(key: $0.key, keyMark: mark, value: marked($0.value))
                    }), mark: mark)
        default:
            return ConfigNode(node.value, mark: mark)
        }
    }

    // MARK: allow

    /// Each key that a document names gets what all documents allow for it (rules 13 to 15).
    mutating func limits() -> [PolicyAllowRule] {
        var wanted = layers.flatMap { $0.document.allow.map(\.keys) }
        // A document that decides how the agent runs closes the arguments without a word.
        if governs.contains(true) { wanted.append(["run", "agent", "args"]) }
        var seen = Set<[String]>()
        var out: [PolicyAllowRule] = []
        for keys in wanted where seen.insert(keys).inserted {
            var have: (form: PolicyAllowRule.Form, reason: String?, holder: Int)?
            var apart = false
            for i in layers.indices {
                guard let next = limit(of: i, keys) else { continue }
                guard let held = have else {
                    have = (next.form, next.reason, i)
                    continue
                }
                guard
                    let both = Self.common(keys, (held.form, held.reason), (next.form, next.reason))
                else {
                    conflict(
                        "allow[\"\(keys.joined(separator: "."))\"]", held.holder, i,
                        "the two limits have nothing in common")
                    apart = true
                    break
                }
                have = (both.form, both.reason, held.holder)
            }
            if let have, !apart {
                out.append(
                    PolicyAllowRule(
                        key: keys.joined(separator: "."), keys: keys, form: have.form,
                        mark: Self.mark, reason: have.reason))
            }
        }
        return out
    }

    private typealias Bound = (form: PolicyAllowRule.Form, reason: String?)

    /// The limit that allows what both allow; nil when they share nothing. An empty list of
    /// patterns already closes the key, and that is no conflict.
    private static func common(_ keys: [String], _ a: Bound, _ b: Bound) -> Bound? {
        switch (a.form, b.form) {
        case (.patterns(let left), .patterns(let right)):
            if left.isEmpty || right.isEmpty { return (.patterns([]), a.reason ?? b.reason) }
            // Two patterns are one inside the other, or they share no text.
            let hosts = PolicyAllowRule(
                key: "", keys: keys, form: a.form, mark: mark
            ).holdsHosts
            func form(_ text: String) -> String { hosts ? text.lowercased() : text }
            var seen = Set<String>()
            var out: [String] = []
            for (from, other) in [(left, right), (right, left)] {
                for pattern in from
                where !seen.contains(form(pattern))
                    && covers(other.map(form), form(pattern))
                {
                    seen.insert(form(pattern))
                    out.append(pattern)
                }
            }
            return out.isEmpty ? nil : (.patterns(out), nil)
        case (.patterns, _), (_, .patterns):
            return nil
        case (.range(let leastA, let mostA), .range(let leastB, let mostB)):
            let least = [leastA, leastB].compactMap { $0 }.max()
            let most = [mostA, mostB].compactMap { $0 }.min()
            if let least, let most, least > most { return nil }
            return (.range(min: least, max: most), nil)
        case (.values(let values), .range):
            return narrowed(values, by: b)
        case (.range, .values(let values)):
            return narrowed(values, by: a)
        case (.values(let left), .values(let right)):
            var values = inside(left, b)
            if values.isEmpty { return nil }
            // The first value stands in for a refused one, so of the two first ones the stricter
            // one leads.
            if let other = inside(right, a).first,
                let first = PolicyOrder.stricter(
                    values[0], other, PolicyDocument.keyInfo(for: keys)?.order),
                let index = values.firstIndex(where: {
                    PolicyValueIdentity($0) == PolicyValueIdentity(first)
                })
            {
                values.insert(values.remove(at: index), at: 0)
            }
            return (.values(values), nil)
        }
    }

    private static func inside(_ values: [ConfigNode], _ bound: Bound) -> [ConfigNode] {
        let rule = PolicyAllowRule(key: "", keys: [], form: bound.form, mark: mark)
        return values.filter(rule.allows)
    }

    private static func narrowed(_ values: [ConfigNode], by bound: Bound) -> Bound? {
        let left = inside(values, bound)
        return left.isEmpty ? nil : (.values(left), nil)
    }

    /// True when the patterns match everything that `pattern` matches.
    static func covers(_ patterns: [String], _ pattern: String) -> Bool {
        if patterns.contains("*") || patterns.contains(pattern) { return true }
        if pattern.hasPrefix("*.") {
            return PolicyPatterns.matches(
                String(pattern.dropFirst(2)), anyOf: patterns.filter { $0.hasPrefix("*.") })
        }
        if pattern.isEmpty || pattern == "*" { return false }
        return PolicyPatterns.matches(pattern, anyOf: patterns)
    }

    // MARK: defaults

    /// A preset is no rule, so a conflict takes it out and is told (rule 18).
    mutating func presets(_ merged: [PolicyAllowRule]) -> (ConfigNode, leftOut: [[String]]) {
        var leftOut: [[String]] = []
        var top: [ConfigNode.Entry] = []
        var standing: [[String]: ConfigNode] = [:]
        for (key, value) in standingProfile(merged)?.expansion ?? [] {
            standing[Self.steps(key)] = ConfigNode(.string(value), mark: Self.mark)
        }
        // A profile that is outside a limit is left out. It still brings the keys that are not
        // looser than those of the standing profile and inside every limit.
        let brings = { (i: Int, profile: ConfigNode, keys: [String], value: ConfigNode) in
            if presetOutside(i, ["run", "profile"], profile) == nil { return true }
            if presetOutside(i, keys, value) != nil { return false }
            guard let have = standing[keys] else { return true }
            let best = PolicyOrder.stricter(value, have, PolicyDocument.keyInfo(for: keys)?.order)
            return best.map { PolicyValueIdentity($0) == .init(value) } == true
        }
        for claims in collect(\.defaults, brings: brings) {
            var left = claims
            left.by = []
            left.values = []
            for (i, value) in zip(claims.by, claims.values) {
                if let (layer, rule) = presetOutside(i, claims.keys, value) {
                    warn(
                        claims,
                        "the preset \(PolicyAllowRule.text(value)) of \(layers[i].name.text) is "
                            + "left out: it is outside the limit of \(layers[layer].name.text); "
                            + rule.summary)
                    continue
                }
                left.by.append(i)
                left.values.append(value)
            }
            if left.by.isEmpty {
                leftOut.append(claims.keys)
                continue
            }
            var value = Self.strictest(left).value
            if value == nil {
                value = left.values[0]
                warn(
                    claims,
                    "the presets differ and none is known to be stricter; the one of "
                        + "\(layers[left.by[0]].name.text) holds")
            }
            if let value { Self.put(Self.marked(value), at: claims.keys[...], into: &top) }
        }
        return (ConfigNode(.mapping(top), mark: Self.mark), leftOut)
    }

    private mutating func warn(_ claims: Claims, _ problem: String) {
        warnings.append(
            Diagnostic(
                filePath: PolicyMerge.file, line: 1, column: 1,
                keyPath: "defaults." + claims.path, problem: problem, hint: nil, severity: .warning)
        )
    }
}
