// A second, deliberately simple implementation of the precedence fold of spec 13.3, written from
// the specification text (13.3, 13.4, 7.3, 10.4) for the property test of CF-5. It shares no
// code with the fold under test: its own value type, its own key table, its own profile table.
// Readings where the specification does not decide are marked `Spec is silent:`; where the fold
// of task 14 already ruled on one, the model mirrors that ruling and says so.

/// A level of spec 13.3, in fold order.
enum RefLevel: Int, CaseIterable, Comparable, Sendable, CustomStringConvertible {
    case defaults, global, agent, project, projectAgent, run

    static func < (a: RefLevel, b: RefLevel) -> Bool { a.rawValue < b.rawValue }

    var description: String {
        switch self {
        case .defaults: return "defaults"
        case .global: return "global"
        case .agent: return "agent"
        case .project: return "project"
        case .projectAgent: return "projectAgent"
        case .run: return "run"
        }
    }

    /// The column of the 13.4 key table this level is checked against, `nil` for the defaults,
    /// which hold every key. 13.4: "P Project (including agents.<id>.run)".
    var column: RefColumn? {
        switch self {
        case .defaults: return nil
        case .global: return .g
        case .agent: return .a
        case .project, .projectAgent: return .p
        case .run: return .r
        }
    }
}

/// The level columns of the 13.4 key table.
enum RefColumn: Hashable { case g, a, p, r }

/// A value as the reference model sees it: no marks, maps unordered.
indirect enum RefValue: Hashable, Sendable, CustomStringConvertible {
    case null
    case bool(Bool)
    case int(Int)
    case string(String)
    case list([RefValue])
    case map([String: RefValue])

    var description: String {
        switch self {
        case .null: return "null"
        case .bool(let b): return "\(b)"
        case .int(let i): return "\(i)"
        case .string(let s): return "\"\(s)\""
        case .list(let l): return "[" + l.map(\.description).joined(separator: ", ") + "]"
        case .map(let m):
            return "{"
                + m.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)" }
                .joined(separator: ", ") + "}"
        }
    }

    /// The `id` of an allow rule.
    var ruleID: String? {
        if case .map(let m) = self, case .string(let id)? = m["id"] { return id }
        return nil
    }
}

/// How a `run` key folds across levels (13.3).
enum RefKeyClass: Hashable {
    /// `run.profile`: a scalar that also expands into the four dimensions at its level.
    case profile
    /// A scalar, or a list that is not a union list: a later level replaces it.
    case replaced
    /// One of 13.3's union lists: entries add across levels.
    case union
    /// `run.network.allow`: a union list where a rule with the same `id` at a later level
    /// replaces the earlier one.
    case allowRules
    /// A map: "Maps merge key by key".
    case map
}

/// One `run` key of the 13.4 table: its full path, how it folds, and which columns may set it.
struct RefKey: Hashable {
    var path: String
    var keyClass: RefKeyClass
    var columns: Set<RefColumn>

    /// True when `level` may write this key (a dash in the table means it may not).
    func allowed(at level: RefLevel) -> Bool {
        guard let column = level.column else { return true }
        return columns.contains(column)
    }
}

/// The keys of spec 13.4, copied from the table row by row, and the sections of 13.2 and 13.4
/// that only one kind may hold.
enum RefKeyTable {
    static let run: [RefKey] = [
        RefKey(path: "run.profile", keyClass: .profile, columns: [.g, .a, .p, .r]),
        RefKey(path: "run.filesystem.mode", keyClass: .replaced, columns: [.g, .a, .p, .r]),
        RefKey(path: "run.filesystem.direct.snapshot", keyClass: .replaced, columns: [.g, .p]),
        RefKey(path: "run.filesystem.vmLocal", keyClass: .replaced, columns: [.g, .p]),
        RefKey(path: "run.guest.user", keyClass: .replaced, columns: [.g, .a, .p, .r]),
        RefKey(path: "run.network.mode", keyClass: .replaced, columns: [.g, .a, .p, .r]),
        RefKey(path: "run.network.allow", keyClass: .allowRules, columns: [.g, .a, .p, .r]),
        // 13.3 lists six union lists and not this one; 13.4 marks it "Union". The fold of task
        // 14 ruled it a union list ("Spec is silent:" in Fold.swift); the model agrees, since a
        // list of ids to drop that one level could shorten would let it undo another's drop.
        RefKey(path: "run.network.disable", keyClass: .union, columns: [.a, .p]),
        RefKey(path: "run.network.deny", keyClass: .union, columns: [.g, .a, .p, .r]),
        // Amendment C43 (M5 wave 13, ruling M7) adds level R to the bypass list.
        RefKey(
            path: "run.network.tlsPassthrough", keyClass: .union, columns: [.g, .a, .p, .r]),
        RefKey(path: "run.network.allowPrivate", keyClass: .union, columns: [.p]),
        // Amendment C42 (M5 wave 13, rulings M3 and M4): not in 13.4.
        RefKey(
            path: "run.network.blockAddresses", keyClass: .union, columns: [.g, .a, .p, .r]),
        RefKey(
            path: "run.network.blockCountries", keyClass: .replaced, columns: [.g, .a, .p, .r]),
        RefKey(path: "run.network.quic", keyClass: .replaced, columns: [.g, .a, .p, .r]),
        RefKey(path: "run.network.recordBodies", keyClass: .replaced, columns: [.g, .p]),
        RefKey(path: "run.network.registry.cooldownDays", keyClass: .replaced, columns: [.g, .p]),
        RefKey(
            path: "run.network.registry.installScripts", keyClass: .replaced, columns: [.g, .p]),
        // Amendment C41 (M5 wave 13, ruling M1): not in 13.4.
        RefKey(path: "run.ports", keyClass: .replaced, columns: [.p, .r]),
        RefKey(path: "run.changes.apply", keyClass: .replaced, columns: [.g, .a, .p, .r]),
        RefKey(path: "run.changes.review", keyClass: .replaced, columns: [.g, .p]),
        RefKey(path: "run.changes.openReviewWindow", keyClass: .replaced, columns: [.g, .p]),
        RefKey(path: "run.changes.protected", keyClass: .union, columns: [.g, .p]),
        RefKey(path: "run.changes.protectedDefaults", keyClass: .replaced, columns: [.g]),
        RefKey(path: "run.changes.limits", keyClass: .map, columns: [.g, .p]),
        RefKey(path: "run.vm.profile", keyClass: .replaced, columns: [.g, .a, .p, .r]),
        RefKey(path: "run.vm.cpus", keyClass: .replaced, columns: [.g, .a, .p, .r]),
        RefKey(path: "run.vm.memory", keyClass: .replaced, columns: [.g, .a, .p, .r]),
        RefKey(path: "run.env", keyClass: .map, columns: [.a, .p, .r]),
        RefKey(path: "run.agent.args", keyClass: .replaced, columns: [.a, .p, .r]),
        RefKey(path: "run.agent.skipPermissions", keyClass: .replaced, columns: [.a, .p]),
        RefKey(path: "run.agent.importSettings", keyClass: .replaced, columns: [.a, .p]),
        RefKey(path: "run.security.exclude", keyClass: .union, columns: [.g, .p]),
        // Amendment C45 (context plan, stage 1): not in 13.4. The highest level wins.
        RefKey(path: "run.context.size", keyClass: .replaced, columns: [.g, .p, .r]),
        RefKey(path: "run.context.warnAt", keyClass: .replaced, columns: [.g, .p]),
        RefKey(path: "run.context.actAt", keyClass: .replaced, columns: [.g, .p]),
        RefKey(path: "run.context.atAct", keyClass: .replaced, columns: [.g, .p, .r]),
        RefKey(path: "run.image.version", keyClass: .replaced, columns: [.r]),
    ]

    static let byPath: [String: RefKey] = Dictionary(
        uniqueKeysWithValues: run.map { ($0.path, $0) })

    /// 13.2 and 13.4: the sections only a Global file holds.
    static let globalOnlySections: Set<String> = [
        "app", "images", "vm", "security", "storage", "agents", "integrations", "advanced",
    ]

    /// Whether `level` may write the leaf at `path` (dotted, full).
    static func allowed(_ path: String, at level: RefLevel) -> Bool {
        guard level != .defaults else { return true }
        let root = path.split(separator: ".").first.map(String.init) ?? path
        if globalOnlySections.contains(root) { return level == .global }
        // 13.4: "Keys under image may be set only in a Project or BaseImage file."
        if root == "image" { return level == .project }
        var probe = path
        while true {
            if let key = byPath[probe] { return key.allowed(at: level) }
            guard let dot = probe.lastIndex(of: ".") else { return false }
            probe = String(probe[..<dot])
        }
    }

    /// The fold class of the full dotted `path`, `.map` for an unlisted parent, `.replaced`
    /// for an unlisted leaf outside `run`.
    static func keyClass(_ path: String, isMapping: Bool) -> RefKeyClass {
        if let key = byPath[path] { return key.keyClass }
        return isMapping ? .map : .replaced
    }
}

/// The profile table of spec 7.3: what each profile sets for the four dimensions.
enum RefProfiles {
    /// The values each profile writes, by full key path.
    ///
    /// 7.3 gives change handling as "not applicable" for `direct` and `full-access`. The model
    /// reads that as "the profile does not set run.changes.apply", so an inherited value stays
    /// and is marked not applicable: CF-7 has exactly that case, "Inherited run.changes.apply:
    /// automatic with a Project direct".
    static func expansion(_ profile: String) -> [(String, RefValue)] {
        switch profile {
        case "strict":
            return [
                ("run.filesystem.mode", .string("isolated")),
                ("run.network.mode", .string("allowlist")),
                ("run.guest.user", .string("agent")), ("run.changes.apply", .string("manual")),
            ]
        case "open-network":
            return [
                ("run.filesystem.mode", .string("isolated")), ("run.network.mode", .string("open")),
                ("run.guest.user", .string("agent")), ("run.changes.apply", .string("manual")),
            ]
        case "direct":
            return [
                ("run.filesystem.mode", .string("direct")), ("run.network.mode", .string("open")),
                ("run.guest.user", .string("agent")),
            ]
        case "full-access":
            return [
                ("run.filesystem.mode", .string("direct")), ("run.network.mode", .string("open")),
                ("run.guest.user", .string("root")),
            ]
        default:
            return []
        }
    }
}

/// One level as the model takes it: the whole tree the level contributes, `{run: {...}, ...}`.
struct RefLevelInput {
    var level: RefLevel
    var tree: [String: RefValue]
}

/// One value a key held before it was replaced.
struct RefPrior: Equatable, CustomStringConvertible {
    var level: RefLevel
    var value: RefValue
    /// True when the value came from expanding the level's profile.
    var fromProfile: Bool

    var description: String { "\(value)@\(level)\(fromProfile ? "(profile)" : "")" }
}

/// The effective value of one leaf: a scalar, a replaced list or one union-list element.
struct RefLeaf: Equatable, CustomStringConvertible {
    var value: RefValue
    var level: RefLevel
    var fromProfile: Bool
    /// The values it replaced, oldest first.
    var overridden: [RefPrior]

    var description: String {
        "\(value)@\(level)\(fromProfile ? "(profile)" : "")"
            + (overridden.isEmpty ? "" : " over \(overridden)")
    }
}

/// A union list in the effective configuration.
struct RefUnion: Equatable, CustomStringConvertible {
    /// The latest level that wrote the list.
    var level: RefLevel
    /// The entries, in the order they were added.
    var elements: [RefLeaf]

    var description: String { "\(elements.map(\.description))@\(level)" }
}

/// What the model produces.
struct RefResult: Equatable {
    /// Scalars and replaced lists, by full dotted path.
    var leaves: [String: RefLeaf] = [:]
    /// Union lists, by full dotted path, after `run.network.disable` was applied.
    var unions: [String: RefUnion] = [:]
    /// Mappings that ended up with no entries.
    var emptyMaps: Set<String> = []
    /// The ids of the allow rules that `run.network.disable` dropped.
    var droppedRuleIDs: [String] = []
    /// The not-applicable reason of each key that has one, by full dotted path.
    var notApplicable: [String: String] = [:]
}

/// The reference fold.
enum ReferenceFold {
    /// Folds `levels` (any order: they are sorted into 13.3's fixed order). `agentOwnRuleIDs`
    /// are the agent definition's own allow rules, which `run.network.disable` can never drop
    /// (13.4, 10.4). `builtInExcludes` are the patterns of `run.security.exclude` that nothing
    /// can remove (13.3), added at the defaults level.
    static func fold(
        _ levels: [RefLevelInput], agentOwnRuleIDs: Set<String>, builtInExcludes: [String]
    ) -> RefResult {
        var state = RefResult()
        var seeded = false
        for input in levels.sorted(by: { $0.level < $1.level }) {
            if input.level > .defaults && !seeded {
                seedExcludes(&state, builtInExcludes)
                seeded = true
            }
            apply(input, to: &state)
            if input.level == .defaults {
                seedExcludes(&state, builtInExcludes)
                seeded = true
            }
        }
        if !seeded { seedExcludes(&state, builtInExcludes) }

        // 13.3: run.network.disable lists allow-rule ids to drop; 13.4: never the agent
        // definition's own rules. Spec is silent on a rule of a disabled id that a later level
        // adds again; the fold of task 14 applies the disable list once, at the end, so it is
        // dropped too, and the model mirrors that.
        let disabled = Set(
            (state.unions["run.network.disable"]?.elements ?? []).compactMap {
                if case .string(let s) = $0.value { return s } else { return nil }
            })
        if var allow = state.unions["run.network.allow"] {
            var kept: [RefLeaf] = []
            for rule in allow.elements {
                if let id = rule.value.ruleID, disabled.contains(id), !agentOwnRuleIDs.contains(id)
                {
                    state.droppedRuleIDs.append(id)
                } else {
                    kept.append(rule)
                }
            }
            allow.elements = kept
            state.unions["run.network.allow"] = allow
        }

        // 13.3: a key with no effect under another key's effective value is kept and marked.
        // 13.3 names run.changes.apply under direct; 13.4 notes run.network.quic as "open mode
        // only". Spec is silent on the reason text for the last; the model mirrors the fold's
        // "allowlist mode". run.network.tlsPassthrough applies in both modes since amendment C43.
        if state.leaves["run.filesystem.mode"]?.value == .string("direct"),
            state.leaves["run.changes.apply"] != nil
        {
            state.notApplicable["run.changes.apply"] = "not applicable: direct writes"
        }
        if state.leaves["run.network.mode"]?.value == .string("allowlist") {
            if state.leaves["run.network.quic"] != nil {
                state.notApplicable["run.network.quic"] = "not applicable: allowlist mode"
            }
        }
        return state
    }

    private static func seedExcludes(_ state: inout RefResult, _ patterns: [String]) {
        var list = state.unions["run.security.exclude"] ?? RefUnion(level: .defaults, elements: [])
        for p in patterns where !list.elements.contains(where: { $0.value == .string(p) }) {
            list.elements.append(
                RefLeaf(value: .string(p), level: .defaults, fromProfile: false, overridden: []))
        }
        state.unions["run.security.exclude"] = list
        state.emptyMaps.remove("run.security")
        state.emptyMaps.remove("run")
    }

    private static func apply(_ input: RefLevelInput, to state: inout RefResult) {
        // 13.3: the profile expands first at its level; explicit keys at the same level then
        // override it.
        if case .map(let run)? = input.tree["run"], case .string(let profile)? = run["profile"] {
            for (path, value) in RefProfiles.expansion(profile) {
                setLeaf(&state, path, value, input.level, fromProfile: true)
            }
        }
        for (key, value) in input.tree {
            write(&state, key, value, input.level)
        }
    }

    private static func write(
        _ state: inout RefResult, _ path: String, _ value: RefValue, _ level: RefLevel
    ) {
        // The fold leaves out what a level may not set (13.4); validation refuses it first.
        var isMapping = false
        if case .map = value { isMapping = true }
        if !isMapping && !RefKeyTable.allowed(path, at: level) { return }
        switch RefKeyTable.keyClass(path, isMapping: isMapping) {
        case .map:
            guard case .map(let entries) = value else { return }
            markParents(&state, path)
            if entries.isEmpty {
                if !hasChildren(state, path) { state.emptyMaps.insert(path) }
                return
            }
            for (key, child) in entries { write(&state, path + "." + key, child, level) }
        case .profile, .replaced:
            setLeaf(&state, path, value, level, fromProfile: false)
        case .union, .allowRules:
            guard case .list(let items) = value else { return }
            markParents(&state, path)
            var list = state.unions[path] ?? RefUnion(level: level, elements: [])
            list.level = level
            for item in items {
                let leaf = RefLeaf(value: item, level: level, fromProfile: false, overridden: [])
                if path == "run.network.allow", let id = item.ruleID,
                    let i = list.elements.firstIndex(where: { $0.value.ruleID == id })
                {
                    // 13.3: a same-id rule at a later level replaces the earlier one, even when
                    // it is equal to it; so the origin moves to the later level. The "equal
                    // element adds nothing" reading below is only for the other union lists.
                    let old = list.elements[i]
                    var replaced = leaf
                    replaced.overridden =
                        old.overridden + [
                            RefPrior(level: old.level, value: old.value, fromProfile: false)
                        ]
                    list.elements[i] = replaced
                } else if !list.elements.contains(where: { $0.value == item }) {
                    list.elements.append(leaf)
                }
            }
            state.unions[path] = list
        }
    }

    private static func setLeaf(
        _ state: inout RefResult, _ path: String, _ value: RefValue, _ level: RefLevel,
        fromProfile: Bool
    ) {
        markParents(&state, path)
        if let prior = state.leaves[path] {
            state.leaves[path] = RefLeaf(
                value: value, level: level, fromProfile: fromProfile,
                overridden: prior.overridden + [
                    RefPrior(level: prior.level, value: prior.value, fromProfile: prior.fromProfile)
                ])
        } else {
            state.leaves[path] = RefLeaf(
                value: value, level: level, fromProfile: fromProfile, overridden: [])
        }
    }

    /// A path below a mapping makes that mapping non-empty.
    private static func markParents(_ state: inout RefResult, _ path: String) {
        var probe = path
        while let dot = probe.lastIndex(of: ".") {
            probe = String(probe[..<dot])
            state.emptyMaps.remove(probe)
        }
    }

    private static func hasChildren(_ state: RefResult, _ path: String) -> Bool {
        let prefix = path + "."
        return state.leaves.keys.contains { $0.hasPrefix(prefix) }
            || state.unions.keys.contains { $0.hasPrefix(prefix) }
            || state.emptyMaps.contains { $0.hasPrefix(prefix) }
    }
}
