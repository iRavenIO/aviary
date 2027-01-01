import AviaryKit
import Foundation

/// What a policy's `allow` lets a lower level choose for one key.
public struct PolicyAllowRule: Sendable, Equatable {
    /// The one inner form of the three ways a policy may write a rule.
    public enum Form: Sendable, Equatable {
        /// A set of scalar values.
        case values([ConfigNode])
        /// A range of numbers; either bound may be absent.
        case range(min: Double?, max: Double?)
        /// For a list of rule `ceiling`: the patterns every entry must match.
        case patterns([String])
    }

    /// The key as written, such as `run.profile`.
    public let key: String
    /// The key's steps; `*` stands for any key of a map.
    public let keys: [String]
    /// What a lower level may choose.
    public let form: Form
    /// Where the key is written in the policy file.
    public let mark: SourceMark
    /// The words of a rule the policy implies rather than writes; nil for a
    /// written rule.
    public let reason: String?

    /// A rule.
    public init(
        key: String, keys: [String], form: Form, mark: SourceMark, reason: String? = nil
    ) {
        self.key = key
        self.keys = keys
        self.form = form
        self.mark = mark
        self.reason = reason
    }

    /// True when the rule governs `path`: a path of keys only, step by step equal, `*` in the
    /// rule matching any key.
    public func applies(to path: KeyPath) -> Bool {
        guard path.components.count == keys.count else { return false }
        for (component, key) in zip(path.components, keys) {
            guard case .key(let step) = component else { return false }
            if key != "*" && key != step { return false }
        }
        return true
    }

    /// True when a lower level may set the key to `node` (a set or a range). A list or a
    /// mapping is never allowed under a set or a range, and nothing is under patterns.
    public func allows(_ node: ConfigNode) -> Bool {
        switch form {
        case .values(let values):
            if node.sequence != nil || node.entries != nil { return false }
            return values.contains { allowed in
                if allowed.isEqualIgnoringMarks(to: node) { return true }
                if let a = allowed.double, let b = node.double { return a == b }
                return false
            }
        case .range(let min, let max):
            guard let number = node.double, number.isFinite else { return false }
            if let min, number < min { return false }
            if let max, number > max { return false }
            return true
        case .patterns:
            return false
        }
    }

    /// True when a lower level may write `entry` in a ceiling list: its subject (the text of a
    /// string or a number, or the `host` of an allow rule) matches a pattern. An entry without
    /// a subject is refused.
    public func allowsEntry(_ entry: ConfigNode) -> Bool {
        guard case .patterns(let patterns) = form, let subject = Self.subject(of: entry) else {
            return false
        }
        return PolicyPatterns.matches(subject, anyOf: patterns, hosts: holdsHosts)
    }

    /// The text a ceiling pattern is matched against.
    static func subject(of entry: ConfigNode) -> String? {
        switch entry.value {
        case .string(let s): return s
        case .int(let i): return String(i)
        case .mapping: return entry["host"]?.string
        default: return nil
        }
    }

    /// The ceiling lists whose entries are DNS names (the `host` of an allow rule, a TLS
    /// passthrough host, an MCP server's hosts). Their patterns match without regard to case.
    static let hostLists: [[String]] = [
        ["run", "network", "allow"], ["run", "network", "tlsPassthrough"],
        ["mcp", "servers", "*", "hosts"],
    ]

    /// True when the rule's entries are DNS names.
    public var holdsHosts: Bool {
        Self.hostLists.contains { list in
            list.count == keys.count
                && zip(list, keys).allSatisfy { $0 == "*" || $1 == "*" || $0 == $1 }
        }
    }

    /// The first allowed value: the first of a set, or a range's lower bound, else its upper.
    public var firstAllowed: ConfigNode? {
        switch form {
        case .values(let values): return values.first
        case .range(let min, let max):
            guard let bound = min ?? max else { return nil }
            if let whole = Int(exactly: bound) { return ConfigNode(.int(whole), mark: mark) }
            return ConfigNode(.float(bound), mark: mark)
        case .patterns: return nil
        }
    }

    /// The rule as an origin shows it.
    public var allowedValues: AllowedValues {
        switch form {
        case .values(let values): return .values(values.map(Self.text))
        case .range(let min, let max): return .range(min: min, max: max)
        case .patterns(let patterns): return .patterns(patterns)
        }
    }

    /// The rule in words, for a refusal.
    public var summary: String {
        if let reason { return reason }
        switch form {
        case .values(let values): return "allowed: " + values.map(Self.text).joined(separator: ", ")
        case .range(let min, let max):
            switch (min, max) {
            case (let lo?, let hi?): return "allowed: \(Self.number(lo)) to \(Self.number(hi))"
            case (let lo?, nil): return "allowed: at least \(Self.number(lo))"
            case (nil, let hi?): return "allowed: at most \(Self.number(hi))"
            case (nil, nil): return "allowed: any number"
            }
        case .patterns(let patterns):
            return "entries must match: " + patterns.joined(separator: ", ")
        }
    }

    static func text(_ node: ConfigNode) -> String {
        switch node.value {
        case .null: return "null"
        case .bool(let b): return b ? "true" : "false"
        case .int(let i): return String(i)
        case .float(let d): return number(d)
        case .string(let s): return s
        case .sequence: return "a list"
        case .mapping: return "a mapping"
        }
    }

    static func number(_ d: Double) -> String {
        if let whole = Int(exactly: d) { return String(whole) }
        return String(d)
    }
}

/// A policy document: a Policy file read into the form the fold uses, after the
/// meaning checks. The schema pass has already checked the file's shape.
public struct PolicyDocument: Sendable, Equatable {
    /// The policy's name, shown to the person.
    public let id: String
    /// Rises with each change.
    public let version: Int
    /// The file the policy was read from.
    public let file: String
    /// Values no level may change: a mapping shaped like the Global file.
    public let force: ConfigNode
    /// Values that replace the built-in defaults: a mapping shaped like the Global file.
    public let defaults: ConfigNode
    /// Per key, what a lower level may choose.
    public let allow: [PolicyAllowRule]
    /// True for the stand-in of a file that is not valid (`closed`): it allows nothing.
    public let isClosed: Bool
    /// Why the stand-in is closed, when it is not an invalid file (ADR 0015).
    var closedReason: String? = nil
    /// The documents a merged policy was made of; empty for one document.
    var parts: [PolicyDocument] = []
    /// The keys of a merged policy whose presets were all outside a limit. The fold gives each
    /// the first allowed value when no level gave it one.
    var leftOut: [[String]] = []

    /// A policy document.
    public init(
        id: String, version: Int, file: String, force: ConfigNode, defaults: ConfigNode,
        allow: [PolicyAllowRule], isClosed: Bool = false
    ) {
        self.isClosed = isClosed
        self.id = id
        self.version = version
        self.file = file
        self.force = force
        self.defaults = defaults
        self.allow = allow
    }

    /// The version of a policy merged of several: it has none of its own (ADR 0014).
    public static let mergedVersion = 0

    /// The policy as a refusal names it.
    public var label: String {
        if closedReason != nil { return "the policy, which cannot be applied" }
        if isClosed { return "the policy file \(file), which is not valid" }
        if version == Self.mergedVersion { return "the merged policy of \(id)" }
        return "the policy \(id) (version \(version))"
    }

    /// The rule that governs `path`: a rule written for exactly that path first, else the
    /// first rule whose `*` steps match it.
    public func allowRule(for path: KeyPath) -> PolicyAllowRule? {
        Self.rule(for: path, in: allow)
    }

    static func rule(for path: KeyPath, in rules: [PolicyAllowRule]) -> PolicyAllowRule? {
        let matching = rules.filter { $0.applies(to: path) }
        return matching.first { !$0.keys.contains("*") } ?? matching.first
    }

    static func matching(_ a: [String], _ b: [String]) -> Bool {
        a.count == b.count && zip(a, b).allSatisfy { $0 == "*" || $1 == "*" || $0 == $1 }
    }

    /// The outcome of reading a Policy file.
    public struct Parsed: Sendable, Equatable {
        /// The document, or `nil` when any check failed.
        public let document: PolicyDocument?
        /// The meaning checks that failed, each at the key's line.
        public let diagnostics: [Diagnostic]
        /// Values without effect. The policy is valid all the same.
        public let warnings: [Diagnostic]
    }

    /// Reads a loaded Policy file.
    public static func parse(_ document: ConfigDocument) -> Parsed {
        parse(document.root, file: document.fileURL.path)
    }

    /// Reads the root of a Policy file written in `file`.
    public static func parse(_ root: ConfigNode, file: String) -> Parsed {
        var reader = Reader(file: file)
        let document = reader.read(root)
        return Parsed(
            document: reader.diagnostics.isEmpty ? document : nil,
            diagnostics: reader.diagnostics, warnings: reader.warnings)
    }

    // MARK: Key table

    /// Every key of the kinds that are levels, by its steps.
    private static let keyTable: [(keys: [String], info: ConfigKeyInfo)] =
        ConfigKind.allCases.filter { $0 != .policy }.flatMap { kind in
            ConfigKeyTable.keys(for: kind).map {
                (
                    $0.path.split(separator: ".", omittingEmptySubsequences: false).map(
                        String.init), $0
                )
            }
        }

    /// The key table's entry for `keys`, a `*` of the table matching any key. An entry with
    /// a policy class wins over one without.
    static func keyInfo(for keys: [String]) -> ConfigKeyInfo? {
        let found = keyTable.filter { entry in
            entry.keys.count == keys.count
                && zip(entry.keys, keys).allSatisfy { $0 == "*" || $0 == $1 }
        }.map(\.info)
        return found.first { $0.policyClass != nil } ?? found.first
    }

    /// The key table's entry for an effective path, or `nil` when it has an index step.
    static func keyInfo(for path: KeyPath) -> ConfigKeyInfo? {
        var keys: [String] = []
        for component in path.components {
            guard case .key(let key) = component else { return nil }
            keys.append(key)
        }
        return keyInfo(for: keys)
    }

    /// True when the key holds a number: its schema default is one, or the schema pass
    /// refuses a string there as not a number or not an integer.
    // Spec is silent on how to know a key's type here; the key table carries no type, so the
    // schema itself is asked, through the schema pass, in the Global, Project and Agent kinds.
    static func isNumberKey(_ keys: [String], info: ConfigKeyInfo?) -> Bool {
        if case .number? = info?.defaultValue { return true }
        let mark = SourceMark(file: "<policy-probe>", line: 1, column: 1)
        let steps = keys.map { $0 == "*" ? "probe" : $0 }
        var value = ConfigNode(.string("probe"), mark: mark)
        for key in steps.reversed() {
            value = ConfigNode(
                .mapping([ConfigNode.Entry(key: key, keyMark: mark, value: value)]), mark: mark)
        }
        let dotted = steps.joined(separator: ".")
        for kind in [ConfigKind.global, .project, .agent] {
            var entries = value.entries ?? []
            entries.insert(
                ConfigNode.Entry(
                    key: "kind", keyMark: mark,
                    value: ConfigNode(.string(kind.rawValue), mark: mark)),
                at: 0)
            entries.insert(
                ConfigNode.Entry(
                    key: "schema", keyMark: mark, value: ConfigNode(.int(1), mark: mark)),
                at: 0)
            let root = ConfigNode(.mapping(entries), mark: mark)
            let found = SchemaPass.check(root: root, expectedKind: kind).contains {
                $0.keyPath == dotted
                    && ($0.problem.contains("an integer") || $0.problem.contains("a number"))
            }
            if found { return true }
        }
        return false
    }
}

// MARK: - Reading and the meaning checks

private struct Reader {
    let file: String
    var diagnostics: [Diagnostic] = []
    var warnings: [Diagnostic] = []

    init(file: String) { self.file = file }

    mutating func read(_ root: ConfigNode) -> PolicyDocument? {
        guard root.entries != nil else {
            fail(root.mark, "", "a policy must be a mapping")
            return nil
        }
        let id = root["id"]?.string
        if id == nil { fail(root["id"]?.mark ?? root.mark, "id", "the policy has no id") }
        let version = root["version"]?.wholeNumber
        if version == nil || (version ?? 0) < 1 {
            fail(
                root["version"]?.mark ?? root.mark, "version",
                "the policy's version must be a whole number of at least 1")
        }
        let empty = ConfigNode(.mapping([]), mark: root.mark)
        let force = section(root, "force") ?? empty
        let defaults = section(root, "defaults") ?? empty
        let forced = keys(of: force, section: "force")
        let defaulted = keys(of: defaults, section: "defaults")
        let allow = allowRules(root, forced: forced.map(\.keys), preset: defaulted.map(\.keys))
        checkDefaults(defaulted, against: allow)
        for (name, node) in [("force", force), ("defaults", defaults)] {
            let found = PolicyMeaning.check(node, name: name)
            diagnostics += found.faults
            warnings += found.warnings
        }
        guard let id, let version, version >= 1 else { return nil }
        return PolicyDocument(
            id: id, version: version, file: file, force: force, defaults: defaults, allow: allow)
    }

    private mutating func section(_ root: ConfigNode, _ name: String) -> ConfigNode? {
        guard let node = root[name] else { return nil }
        guard node.entries != nil else {
            fail(node.mark, name, "\(name) must be a mapping")
            return nil
        }
        return node
    }

    /// The keys a `force` or `defaults` section sets, each a key of class `policy`.
    private mutating func keys(of node: ConfigNode, section: String) -> [(
        keys: [String], entry: ConfigNode.Entry
    )] {
        var out: [(keys: [String], entry: ConfigNode.Entry)] = []
        walk(node, keys: [], section: section, into: &out)
        return out
    }

    private mutating func walk(
        _ node: ConfigNode, keys: [String], section: String,
        into out: inout [(keys: [String], entry: ConfigNode.Entry)]
    ) {
        for entry in node.entries ?? [] {
            let path = keys + [entry.key]
            let info = PolicyDocument.keyInfo(for: path)
            let dotted = path.joined(separator: ".")
            if Self.isAgentRunPath(path) {
                failAgentRun(entry.keyMark, "\(section).\(dotted)")
                continue
            }
            switch info?.policyClass {
            case .policy:
                out.append((path, entry))
            case .preference:
                fail(
                    entry.keyMark, "\(section).\(dotted)",
                    "is the person's own setting, so a policy may not set it",
                    hint: "remove the key from the policy")
            case nil:
                if let children = entry.value.entries, !children.isEmpty {
                    walk(entry.value, keys: path, section: section, into: &out)
                } else {
                    fail(
                        entry.keyMark, "\(section).\(dotted)",
                        "is not a key a policy may set",
                        hint: "a policy names only keys of class policy")
                }
            }
        }
    }

    /// The rules of `allow`, each with its meaning checks.
    private mutating func allowRules(
        _ root: ConfigNode, forced: [[String]], preset: [[String]]
    ) -> [PolicyAllowRule] {
        guard let allow = section(root, "allow") else { return [] }
        var rules: [PolicyAllowRule] = []
        for entry in allow.entries ?? [] {
            let label = "allow.\(entry.key)"
            let keys = entry.key.split(separator: ".", omittingEmptySubsequences: false)
                .map(String.init)
            if keys.contains(where: \.isEmpty) {
                fail(entry.keyMark, label, "is not a key path")
                continue
            }
            if Self.isAgentRunPath(keys) {
                failAgentRun(entry.keyMark, label)
                continue
            }
            let info = PolicyDocument.keyInfo(for: keys)
            switch info?.policyClass {
            case .policy:
                break
            case .preference:
                fail(
                    entry.keyMark, label,
                    "is the person's own setting, so a policy may not name it",
                    hint: "remove the key from the policy")
                continue
            case nil:
                fail(
                    entry.keyMark, label, "is not a key a policy may name",
                    hint: "a policy names only keys of class policy")
                continue
            }
            if forced.contains(where: { Self.overlap($0, keys) }) {
                fail(
                    entry.keyMark, label, "is both forced and allowed",
                    hint: "a key may appear in force or in allow, not in both")
                continue
            }
            if let form = form(of: entry, label: label, keys: keys, info: info) {
                let rule = PolicyAllowRule(
                    key: entry.key, keys: keys, form: form, mark: entry.keyMark)
                if checkValues(form, of: entry, label: label, keys: keys),
                    !preset.contains(where: { Self.overlap($0, keys) })
                {
                    warnings += Self.loosening(rule, label: label, order: info?.order, file: file)
                }
                rules.append(rule)
            }
        }
        return rules
    }

    /// The values of a limit against what the key takes. One the key does not take can never be
    /// chosen, and the bound a refused key falls back to may be no value of the key. Neither is a
    /// fault, also when no value of the limit fits: the limit still refuses every
    /// other value, and runs that do not use the key start. True when the key takes all of them.
    private mutating func checkValues(
        _ form: PolicyAllowRule.Form, of entry: ConfigNode.Entry, label: String, keys: [String]
    ) -> Bool {
        var asked: [ConfigNode] = []
        switch form {
        case .values(let values): asked = values
        case .range: asked = [entry.value["min"] ?? entry.value["max"]].compactMap { $0 }
        case .patterns: return true
        }
        let found = asked.compactMap { value in
            PolicyMeaning.problem(value, for: keys).map { reason in
                Diagnostic(
                    filePath: file, line: value.mark.line, column: value.mark.column,
                    keyPath: label,
                    problem: "\(PolicyAllowRule.text(value)) is not a value of this key: "
                        + reason.problem,
                    hint: reason.hint, severity: .warning)
            }
        }
        warnings += found
        guard case .values = form, found.isEmpty, !keys.contains("*"), let first = asked.first
        else { return found.isEmpty }
        // Every value fits the key, and a run of this version can start with none of them.
        let refused = asked.compactMap { PolicyMeaning.refusal(of: $0, for: keys) }
        if refused.count == asked.count, let why = refused.first {
            warnings.append(
                Diagnostic(
                    filePath: file, line: first.mark.line, column: first.mark.column,
                    keyPath: label,
                    problem: "no run can start with a value of this limit: "
                        + why.problem, hint: why.hint, severity: .warning))
        }
        return true
    }

    /// A warning when a value that is stricter than the whole limit, or than a part of it, gives way
    /// to a looser one: the built-in value, or the first allowed one when the built-in value is
    /// outside. The caller has looked that no preset stands in.
    private static func loosening(
        _ rule: PolicyAllowRule, label: String, order: ConfigKeyInfo.Order?, file: String
    ) -> [Diagnostic] {
        func number(_ value: Double) -> ConfigNode { ConfigNode(.float(value), mark: rule.mark) }
        var instead: ConfigNode
        var inside: [ConfigNode]
        var end = ""
        var hint = "set the value that shall stand in under defaults"
        switch rule.form {
        case .values(let values):
            guard let first = values.first else { return [] }
            (instead, inside) = (first, values)
        case .range(let min, let max):
            guard let first = min ?? max else { return [] }
            (instead, end) = (number(first), min == nil ? ", its max" : ", its min")
            inside = [order == .higher ? max : min].compactMap { $0.map(number) }
        case .patterns: return []
        }
        if let builtIn = builtIn.node(at: KeyPath(rule.keys.map { .key($0) })), rule.allows(builtIn)
        {
            (instead, end) = (builtIn, ", the built-in value")
        } else if case .values = rule.form {
            hint += ", or write the strictest value first"
        }
        func tighter(_ value: ConfigNode) -> Bool {
            PolicyValueIdentity(value) != PolicyValueIdentity(instead)
                && PolicyOrder.stricter(value, instead, order).map(PolicyValueIdentity.init)
                    == PolicyValueIdentity(value)
        }
        var outside = order == .lower || order == .higher
        if case .chains(let chains)? = order {
            outside = chains.joined().contains { step in
                guard let value = PolicyOrder.node(step, mark: rule.mark) else { return false }
                return !rule.allows(value) && tighter(value)
            }
        }
        guard outside, inside.contains(where: tighter) else { return [] }
        return [
            Diagnostic(
                filePath: file, line: rule.mark.line, column: rule.mark.column, keyPath: label,
                problem: "a stricter value outside this limit gives way to "
                    + "\(PolicyAllowRule.text(instead))\(end), which is looser",
                hint: hint, severity: .warning)
        ]
    }

    /// The size of the machine is not read here, so any amount of memory gives the same answer.
    private static let builtIn = V1Defaults.tree(physicalMemory: 16 << 30)

    /// True for `agents.<id>.run` and the keys below it. The fold sees an agent's run section
    /// as `run.*` (level 5), so a policy key there would never apply; only `agents.*.enabled`
    /// stays.
    static func isAgentRunPath(_ keys: [String]) -> Bool {
        keys.count >= 3 && keys[0] == "agents" && keys[2] == "run"
    }

    private mutating func failAgentRun(_ mark: SourceMark, _ label: String) {
        fail(
            mark, label, "is an agent's run section, which a policy may not set",
            hint: "use the same key under run.*; it applies to every agent")
    }

    /// The lists of rule `replace` whose entries an `allow` bounds by patterns, as for a
    /// ceiling list.
    /// `run.agent.args` is one too: its patterns name the arguments a lower level
    /// may still pass while the policy governs the agent.
    static let patternListKeys: Set<[String]> = [
        ["access", "kinds"], ["access", "answers"], ["run", "agent", "args"],
    ]

    /// True when two key paths can name the same key, `*` matching any key on either side.
    static func overlap(_ a: [String], _ b: [String]) -> Bool {
        PolicyDocument.matching(a, b)
    }

    private mutating func form(
        of entry: ConfigNode.Entry, label: String, keys: [String], info: ConfigKeyInfo?
    ) -> PolicyAllowRule.Form? {
        let value = entry.value
        // `access.kinds` and `access.answers` are lists of rule
        // `replace`, and an `allow` still bounds their entries.
        let isCeiling = info?.merge == .ceiling || Self.patternListKeys.contains(keys)
        if let items = value.sequence {
            if isCeiling { return patterns(items, at: entry.keyMark, label: label) }
            if info?.merge != nil {
                fail(
                    entry.keyMark, label,
                    "takes no set of values: it is a list of rule \(info?.merge?.rawValue ?? "")",
                    hint: "allow applies to a scalar key or to a ceiling list")
                return nil
            }
            guard !items.isEmpty,
                items.allSatisfy({ $0.sequence == nil && $0.entries == nil && !$0.isNull })
            else {
                fail(
                    entry.keyMark, label, "a set of values must list at least one plain value")
                return nil
            }
            return .values(items)
        }
        if let members = value.entries {
            let names = Set(members.map(\.key))
            if !names.isEmpty, names.isSubset(of: ["min", "max"]) {
                guard info?.merge == nil, PolicyDocument.isNumberKey(keys, info: info) else {
                    fail(
                        entry.keyMark, label, "takes no range: it is not a number",
                        hint: "write a list of allowed values instead")
                    return nil
                }
                let min = value["min"]
                let max = value["max"]
                if let min, min.double == nil {
                    fail(min.mark, label + ".min", "must be a number")
                    return nil
                }
                if let max, max.double == nil {
                    fail(max.mark, label + ".max", "must be a number")
                    return nil
                }
                if let lo = min?.double, let hi = max?.double, lo > hi {
                    fail(entry.keyMark, label, "the range's min is above its max")
                    return nil
                }
                return .range(min: min?.double, max: max?.double)
            }
            if members.count == 1, let member = members.first,
                ["hosts", "paths", "names"].contains(member.key)
            {
                guard isCeiling else {
                    fail(
                        entry.keyMark, label, "takes no patterns: it is not a ceiling list",
                        hint: "patterns apply to a list of rule ceiling")
                    return nil
                }
                guard let items = member.value.sequence else {
                    fail(member.value.mark, label, "the patterns must be a list")
                    return nil
                }
                return patterns(items, at: entry.keyMark, label: label)
            }
        }
        fail(
            entry.keyMark, label, "is not a form of allow",
            hint: "write a list of values, a range with min and max, or for a ceiling list its "
                + "patterns")
        return nil
    }

    private mutating func patterns(_ items: [ConfigNode], at mark: SourceMark, label: String)
        -> PolicyAllowRule.Form?
    {
        let strings = items.compactMap { $0.string }
        guard strings.count == items.count, strings.allSatisfy({ !$0.isEmpty }) else {
            fail(mark, label, "every pattern must be a non-empty string")
            return nil
        }
        return .patterns(strings)
    }

    /// A `defaults` value must be allowed.
    private mutating func checkDefaults(
        _ defaulted: [(keys: [String], entry: ConfigNode.Entry)], against rules: [PolicyAllowRule]
    ) {
        for (keys, entry) in defaulted {
            let path = KeyPath(keys.map { .key($0) })
            guard let rule = PolicyDocument.rule(for: path, in: rules) else { continue }
            let label = "defaults." + keys.joined(separator: ".")
            if case .patterns = rule.form {
                for item in entry.value.sequence ?? [entry.value] where !rule.allowsEntry(item) {
                    fail(
                        item.mark, label, "the default is not allowed (\(rule.summary))",
                        hint: "a defaults value must be allowed")
                }
            } else if !rule.allows(entry.value) {
                fail(
                    entry.value.mark, label, "the default is not allowed (\(rule.summary))",
                    hint: "a defaults value must be allowed")
            }
        }
    }

    private mutating func fail(
        _ mark: SourceMark, _ keyPath: String, _ problem: String, hint: String? = nil
    ) {
        diagnostics.append(
            Diagnostic(
                filePath: file, line: mark.line, column: mark.column, keyPath: keyPath,
                problem: problem, hint: hint))
    }
}

// MARK: - Models and effort levels a run offers

extension PolicyDocument {
    public static let modelPath = KeyPath(keys: "run", "agent", "model")
    public static let effortPath = KeyPath(keys: "run", "agent", "effort")
    public static let signInPath = KeyPath(keys: "run", "agent", "signIn")

    /// The sign-in way ids a run may use, narrowed by `allow` on `run.agent.signIn`. With no rule (or no policy) the list is `ways` as it is.
    /// The values `allow` at `path` lists, as written; nil with no rule, no policy or a rule that
    /// is not a list of values (the app narrows its own lists by this).
    public static func allowedList(at path: KeyPath, under policy: PolicyDocument?) -> [String]? {
        if policy?.isClosed == true { return [] }
        guard let rule = policy?.allowRule(for: path), case .values(let values) = rule.form else {
            return nil
        }
        return values.compactMap(\.string)
    }

    public static func offeredWays(_ ways: [String], under policy: PolicyDocument?) -> [String] {
        narrow(ways, at: signInPath, under: policy)
    }

    /// The values of `offered` the policy's `allow` at `path` lets a run choose, in order. With
    /// no rule at `path` (or no policy) the list is `offered` as it is.
    public static func narrow(
        _ offered: [String], at path: KeyPath, under policy: PolicyDocument?
    ) -> [String] {
        if policy?.isClosed == true { return [] }
        guard let rule = policy?.allowRule(for: path) else { return offered }
        return offered.filter { rule.allows(ConfigNode(.string($0), mark: PolicyGate.requestMark)) }
    }

    /// The models an agent offers, narrowed by `allow` on `run.agent.model`.
    public static func offeredModels(_ models: [String], under policy: PolicyDocument?)
        -> [String]
    { narrow(models, at: modelPath, under: policy) }

    /// The effort levels an agent offers, narrowed by `allow` on `run.agent.effort`.
    public static func offeredEfforts(_ levels: [String], under policy: PolicyDocument?)
        -> [String]
    { narrow(levels, at: effortPath, under: policy) }

    /// Warnings for a model or effort the policy allows and no agent definition offers. The
    /// policy stays valid. `models` and `levels` are the union over the shipped
    /// definitions.
    public func offerWarnings(models: [String], levels: [String]) -> [Diagnostic] {
        var found: [Diagnostic] = []
        for (path, offered, label) in [
            (Self.modelPath, models, "model"), (Self.effortPath, levels, "effort level"),
        ] {
            guard let rule = allowRule(for: path), case .values(let values) = rule.form else {
                continue
            }
            for value in values {
                guard let text = value.string, !offered.contains(text) else { continue }
                found.append(
                    Diagnostic(
                        filePath: file, line: value.mark.line, column: value.mark.column,
                        keyPath: "allow.\(rule.key)",
                        problem: "no agent offers the \(label) \(text)",
                        hint: "the policy is valid; no agent offers the value yet",
                        severity: .warning))
            }
        }
        return found
    }
}
