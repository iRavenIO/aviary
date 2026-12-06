import AviaryKit

/// The configuration one level contributes to the fold: a mapping shaped like the effective
/// tree, such as `{run: {network: {mode: open}}}`.
public struct LevelInput: Sendable, Equatable {
    /// The level.
    public let level: ConfigLevel
    /// The level's keys, with the marks of the file they were read from.
    public let tree: ConfigNode

    /// A level and its keys.
    public init(level: ConfigLevel, tree: ConfigNode) {
        self.level = level
        self.tree = tree
    }

    /// The levels a configuration file feeds (spec 13.3), with the identity keys of the file
    /// (`schema`, `kind`, `id`, `project`, `definition`, `baseImage`) left out:
    /// - a Global file is level 2, every section but `schema` and `kind`;
    /// - an Agent file is level 3, its `run`;
    /// - a Project file is level 4, its `run`, `auto` (amendment C45), `mcp` (amendment C71)
    ///   and `image`, and, when `agentID` is given and the file has `agents.<agentID>.run`,
    ///   level 5 with that section as its `run`;
    /// - a BaseImage file feeds no level.
    public static func levels(fromDocument document: ConfigNode, kind: ConfigKind, agentID: String?)
        -> [LevelInput]
    {
        let entries = document.entries ?? []
        func picking(_ keys: Set<String>) -> ConfigNode {
            ConfigNode(.mapping(entries.filter { keys.contains($0.key) }), mark: document.mark)
        }
        switch kind {
        case .global:
            let kept = entries.filter { $0.key != "schema" && $0.key != "kind" }
            return [
                LevelInput(level: .global, tree: ConfigNode(.mapping(kept), mark: document.mark))
            ]
        case .agent:
            return [LevelInput(level: .agent, tree: picking(["run"]))]
        case .project:
            var out = [LevelInput(level: .project, tree: picking(["run", "auto", "mcp", "image"]))]
            if let agentID,
                let agentEntry = document["agents"]?.entry(agentID),
                let runEntry = agentEntry.value.entry("run")
            {
                let tree = ConfigNode(.mapping([runEntry]), mark: agentEntry.value.mark)
                out.append(LevelInput(level: .projectAgent, tree: tree))
            }
            return out
        case .baseImage:
            return []
        }
    }
}

/// A value the fold left out, with why. Validation (spec 13.7) refuses all of these before a
/// fold; the fold still never lets one through, so it cannot widen what a level may set.
public struct RefusedValue: Sendable, Equatable {
    /// The level that wrote it.
    public let level: ConfigLevel
    /// Its key path.
    public let path: KeyPath
    /// Where it is written.
    public let mark: SourceMark
    /// Why it was left out.
    public let reason: String
    /// The fix, as the hint line of spec 13.7.
    public let hint: String

    /// A refused value. Without a `hint`, the hint of the general case: the key is in a file
    /// that may not set it.
    public init(
        level: ConfigLevel, path: KeyPath, mark: SourceMark, reason: String,
        hint: String? = nil
    ) {
        self.level = level
        self.path = path
        self.mark = mark
        self.reason = reason
        self.hint = hint ?? Self.notAtThisLevelHint
    }

    /// The hint of a key a level may not set.
    public static let notAtThisLevelHint =
        "remove the key from this file, or set it in a file whose level may set it (spec 13.4)"
    /// The hint of a value whose type differs from the same key's value at another level.
    public static let typeHint =
        "give the key the same type it has in the other configuration files, or remove it"
}

/// An allow rule removed by `run.network.disable` (spec 13.3).
public struct DroppedAllowRule: Sendable, Equatable {
    /// The rule id.
    public let id: String
    /// The rule as it stood when it was dropped.
    public let rule: ConfigNode
    /// Where the rule was written.
    public let origin: ValueOrigin
    /// Where the disable entry that dropped it was written.
    public let disabledBy: ValueOrigin

    /// A dropped rule.
    public init(id: String, rule: ConfigNode, origin: ValueOrigin, disabledBy: ValueOrigin) {
        self.id = id
        self.rule = rule
        self.origin = origin
        self.disabledBy = disabledBy
    }
}

/// A `run.network.disable` entry that names one of the agent definition's own rules, which
/// stay in scope for the agent's runs (spec 10.4, 12.1, 13.4).
public struct IgnoredDisable: Sendable, Equatable {
    /// The rule id.
    public let id: String
    /// Where the disable entry was written.
    public let origin: ValueOrigin

    /// An ignored disable entry.
    public init(id: String, origin: ValueOrigin) {
        self.id = id
        self.origin = origin
    }
}

/// What the fold produces: the effective tree and the origin of every key.
public struct FoldResult: Sendable, Equatable {
    /// The effective configuration. Every value keeps the marks of the file it came from.
    public let tree: ConfigNode
    /// The origin record of every key (see `EffectiveOrigins` for which paths have one).
    public let origins: EffectiveOrigins
    /// Allow rules dropped by `run.network.disable`, in the order of the allow list.
    public let droppedAllowRules: [DroppedAllowRule]
    /// Disable entries that named an agent definition's own rule and were not applied.
    public let ignoredDisables: [IgnoredDisable]
    /// Values left out, in fold order.
    public let refused: [RefusedValue]

    /// A fold result.
    public init(
        tree: ConfigNode, origins: EffectiveOrigins, droppedAllowRules: [DroppedAllowRule],
        ignoredDisables: [IgnoredDisable], refused: [RefusedValue]
    ) {
        self.tree = tree
        self.origins = origins
        self.droppedAllowRules = droppedAllowRules
        self.ignoredDisables = ignoredDisables
        self.refused = refused
    }

    /// The effective value at `path`, or `nil`.
    public func value(at path: KeyPath) -> ConfigNode? { tree.node(at: path) }
}

/// The precedence fold of spec 13.3: ordered levels to one effective configuration, with an
/// origin for every key. A pure function: the same inputs always give the same result.
///
/// Rules, in the words of spec 13.3:
/// - Levels fold in the fixed order of `ConfigLevel`, later winning.
/// - `run.profile` expands first into the four dimension keys (spec 7.3) at the level where it
///   is written; explicit keys at the same level then override them. A later level's profile
///   replaces all four dimensions; a later level's single key replaces only that key.
/// - Maps merge key by key; scalars replace; a list that is not a union list replaces.
/// - Union lists add across levels. An allow rule with the same `id` at a later level replaces
///   the earlier one. `run.network.disable` lists allow-rule ids to drop, except the agent
///   definition's own rules. Nothing removes a deny entry or a built-in exclude pattern.
/// - A key with no effect under another key's effective value is kept and marked not
///   applicable, with the reason (`NotApplicableRules`).
///
/// Which level may set which key comes from the generated key table (`ConfigKeyTable`, spec
/// 13.4). A value a level may not set is left out and listed in `FoldResult.refused`.
public enum PrecedenceFold {
    /// `run.network.allow`.
    public static let allowKey = KeyPath(keys: "run", "network", "allow")
    /// `run.network.disable`.
    public static let disableKey = KeyPath(keys: "run", "network", "disable")
    /// `run.network.deny`.
    public static let denyKey = KeyPath(keys: "run", "network", "deny")
    /// `run.security.exclude`.
    public static let excludeKey = KeyPath(keys: "run", "security", "exclude")
    /// `run.profile`.
    public static let profileKey = KeyPath(keys: "run", "profile")

    /// The lists that add across levels instead of replacing. The six of spec 13.3, and
    /// `run.network.disable`, which spec 13.4 also marks "Union".
    // Spec is silent: 13.3 does not list run.network.disable among the union lists, while
    // 13.4 marks it "Union"; it is folded as a union list of ids, so a disable at the Agent
    // level and one at the Project level both apply.
    public static let unionLists: [KeyPath] = [
        allowKey,
        denyKey,
        KeyPath(keys: "run", "network", "tlsPassthrough"),
        KeyPath(keys: "run", "network", "allowPrivate"),
        // Amendment C42 (ruling M3 of M5 wave 13). run.network.blockCountries and run.ports
        // are not here: the highest level that sets them wins.
        KeyPath(keys: "run", "network", "blockAddresses"),
        KeyPath(keys: "run", "changes", "protected"),
        excludeKey,
        disableKey,
    ]

    /// The patterns of spec 9.11 that every effective `run.security.exclude` holds.
    public static let builtInExcludePatterns: [String] = BuiltInLists.excludes.map(\.pattern)

    /// The mark of the built-in exclude patterns: the file `<built-in>`, line 0, column 0.
    // Spec is silent on a mark for the built-in excludes; they are not keys of the defaults
    // tree, so line 0 says "no line" in the <built-in> file.
    public static let builtInExcludeMark = SourceMark(
        file: BuiltInDefaults.file, line: 0, column: 0)

    /// Folds `levels` into one effective configuration.
    ///
    /// - Parameters:
    ///   - levels: the inputs, in any order; they are folded in level order. Two inputs of the
    ///     same level fold in the order given.
    ///   - agentRuleIDs: the ids of the agent definition's own rules, which
    ///     `run.network.disable` cannot drop.
    ///   - builtInExcludes: the unremovable exclude patterns, added to `run.security.exclude`
    ///     at the defaults level, after the defaults input's own entries.
    public static func fold(
        _ levels: [LevelInput], agentRuleIDs: Set<String> = [],
        builtInExcludes: [String] = builtInExcludePatterns
    ) -> FoldResult {
        let ordered = levels.enumerated().sorted {
            ($0.element.level, $0.offset) < ($1.element.level, $1.offset)
        }.map(\.element)
        let rootMark = ordered.first?.tree.mark ?? builtInExcludeMark
        var folder = Folder(
            root: MapSlot(
                origin: ValueOrigin(level: .default, mark: rootMark, keyMark: nil), entries: []))
        var seeded = false
        for input in ordered {
            if !seeded && input.level > .default {
                folder.seedExcludes(builtInExcludes)
                seeded = true
            }
            folder.apply(input)
        }
        if !seeded { folder.seedExcludes(builtInExcludes) }
        let (dropped, ignored) = folder.applyDisable(agentRuleIDs: agentRuleIDs)
        let tree = folder.root.node(keyMark: nil)
        var records: [(KeyPath, KeyOrigin)] = []
        folder.root.collect(path: KeyPath(), tree: tree, into: &records)
        return FoldResult(
            tree: tree, origins: EffectiveOrigins(records), droppedAllowRules: dropped,
            ignoredDisables: ignored, refused: folder.refused)
    }

    /// True when `level` may set `path` by the key table of spec 13.4. The built-in defaults
    /// may set every key. A path inside a list counts as the list's key; a path below a key
    /// the table does not list counts as the nearest listed key above it that names levels.
    public static func maySet(_ path: KeyPath, at level: ConfigLevel) -> Bool {
        guard let column = level.keyTableLevel else { return true }
        var keys: [String] = []
        for component in path.components {
            guard case .key(let key) = component else { break }
            keys.append(key)
        }
        // Level 5 is `agents.<id>.run` of a Project file (spec 13.3), so it holds run keys only.
        if level == .projectAgent, keys.first != "run" { return false }
        return KeyTrie.table.levels(for: keys[...])?.contains(column) ?? false
    }

    /// True when `path` names a section of the key table (spec 13.4) that `level` can hold: an
    /// empty mapping there sets no key, so the fold accepts it at any such level.
    public static func isSection(_ path: KeyPath, at level: ConfigLevel) -> Bool {
        var keys: [String] = []
        for component in path.components {
            guard case .key(let key) = component else { return false }
            keys.append(key)
        }
        if level == .projectAgent, keys.first != "run" { return false }
        return KeyTrie.table.hasNode(keys[...])
    }
}

// MARK: - Key table lookup

/// The key table of every kind as a tree of key steps, `*` matching any key.
private struct KeyTrie: Sendable {
    var levels: Set<ConfigKeyInfo.Level> = []
    var children: [String: KeyTrie] = [:]

    static let table: KeyTrie = {
        var root = KeyTrie()
        for kind in ConfigKind.allCases {
            for info in ConfigKeyTable.keys(for: kind) {
                let steps = info.path.split(separator: ".").map(String.init)
                root.insert(steps[...], levels: Set(info.levels))
            }
        }
        return root
    }()

    mutating func insert(_ steps: ArraySlice<String>, levels: Set<ConfigKeyInfo.Level>) {
        guard let first = steps.first else {
            self.levels.formUnion(levels)
            return
        }
        children[first, default: KeyTrie()].insert(steps.dropFirst(), levels: levels)
    }

    /// True when `keys` lead to an entry of the table, `*` matching any key.
    func hasNode(_ keys: ArraySlice<String>) -> Bool {
        guard let key = keys.first else { return true }
        let candidates = [children[key], key == "*" ? nil : children["*"]].compactMap { $0 }
        return candidates.contains { $0.hasNode(keys.dropFirst()) }
    }

    /// The levels of the deepest entry along `keys` that names any.
    func levels(for keys: ArraySlice<String>) -> Set<ConfigKeyInfo.Level>? {
        deepest(keys).map(\.levels)
    }

    private func deepest(_ keys: ArraySlice<String>) -> (
        depth: Int, levels: Set<ConfigKeyInfo.Level>
    )? {
        var best: (depth: Int, levels: Set<ConfigKeyInfo.Level>)? =
            levels.isEmpty ? nil : (0, levels)
        guard let key = keys.first else { return best }
        let candidates = [children[key], key == "*" ? nil : children["*"]].compactMap { $0 }
        for child in candidates {
            guard let found = child.deepest(keys.dropFirst()) else { continue }
            let depth = found.depth + 1
            if let current = best, current.depth == depth {
                best = (depth, current.levels.union(found.levels))
            } else if best == nil || depth > (best?.depth ?? 0) {
                best = (depth, found.levels)
            }
        }
        return best
    }
}

// MARK: - Fold state

/// A value of the effective tree while it is folded.
private indirect enum Slot {
    case map(MapSlot)
    case leaf(LeafSlot)
    case union(UnionSlot)
}

/// A mapping entry of the effective tree. `keyMark` is the key mark of the level whose value
/// is in effect (for a mapping, the level that created it).
private struct SlotEntry {
    var key: String
    var keyMark: SourceMark
    var slot: Slot
}

private struct MapSlot {
    var origin: ValueOrigin
    var entries: [SlotEntry]

    func index(of key: String) -> Int? { entries.firstIndex { $0.key == key } }

    func node(keyMark: SourceMark?) -> ConfigNode {
        let out = entries.map { entry -> ConfigNode.Entry in
            let value: ConfigNode
            switch entry.slot {
            case .map(let map): value = map.node(keyMark: entry.keyMark)
            case .leaf(let leaf): value = leaf.node
            case .union(let union): value = union.node
            }
            return ConfigNode.Entry(key: entry.key, keyMark: entry.keyMark, value: value)
        }
        return ConfigNode(.mapping(out), mark: origin.mark)
    }

    func collect(path: KeyPath, tree: ConfigNode, into records: inout [(KeyPath, KeyOrigin)]) {
        if entries.isEmpty, !path.isRoot {
            records.append(
                (path, KeyOrigin(origin: origin, overridden: [], notApplicable: nil)))
        }
        for entry in entries {
            let childPath = path.appending(key: entry.key)
            let notApplicable = NotApplicableRules.mark(for: childPath, in: tree)
            switch entry.slot {
            case .map(let map):
                map.collect(path: childPath, tree: tree, into: &records)
            case .leaf(let leaf):
                records.append(
                    (
                        childPath,
                        KeyOrigin(
                            origin: leaf.origin, overridden: leaf.overridden,
                            notApplicable: notApplicable)
                    ))
            case .union(let union):
                records.append(
                    (
                        childPath,
                        KeyOrigin(
                            origin: union.origin, overridden: [], notApplicable: notApplicable)
                    ))
                for (i, element) in union.elements.enumerated() {
                    records.append(
                        (
                            childPath.appending(index: i),
                            KeyOrigin(
                                origin: element.origin, overridden: element.overridden,
                                notApplicable: nil)
                        ))
                }
            }
        }
    }
}

private struct LeafSlot {
    var node: ConfigNode
    var origin: ValueOrigin
    var overridden: [OverriddenValue]

    /// This leaf replaced by `node` from `origin`; the replaced value joins the overridden list.
    func replaced(by node: ConfigNode, origin: ValueOrigin) -> LeafSlot {
        LeafSlot(
            node: node, origin: origin,
            overridden: overridden + [OverriddenValue(origin: self.origin, value: self.node)])
    }
}

private struct UnionElement {
    var node: ConfigNode
    var origin: ValueOrigin
    var overridden: [OverriddenValue]
}

private struct UnionSlot {
    /// The latest level that wrote the list.
    var origin: ValueOrigin
    var elements: [UnionElement]

    var node: ConfigNode {
        ConfigNode(.sequence(elements.map(\.node)), mark: origin.mark)
    }

    /// Adds one element. With `byID`, an element whose `id` equals an earlier element's
    /// replaces that element in place.
    // Spec is silent on duplicates in a union list and on where a same-id allow rule goes: an
    // element equal to one already present (marks aside) adds nothing and the earlier origin
    // stays; a same-id rule takes the earlier rule's place in the list.
    mutating func add(_ item: ConfigNode, origin: ValueOrigin, byID: Bool) {
        if byID, let id = item["id"]?.string,
            let i = elements.firstIndex(where: { $0.node["id"]?.string == id })
        {
            let old = elements[i]
            elements[i] = UnionElement(
                node: item, origin: origin,
                overridden: old.overridden + [OverriddenValue(origin: old.origin, value: old.node)])
            return
        }
        if elements.contains(where: { $0.node.isEqualIgnoringMarks(to: item) }) { return }
        elements.append(UnionElement(node: item, origin: origin, overridden: []))
    }
}

private struct Folder {
    var root: MapSlot
    var refused: [RefusedValue] = []

    init(root: MapSlot) { self.root = root }

    // MARK: One level

    mutating func apply(_ input: LevelInput) {
        let level = input.level
        guard let entries = input.tree.entries else {
            refuse(
                level, KeyPath(), input.tree.mark, "a level must be a mapping",
                hint: RefusedValue.typeHint)
            return
        }
        expandProfile(input)
        var root = self.root
        merge(&root, entries, path: KeyPath(), level: level)
        self.root = root
    }

    /// Spec 13.3: the profile expands first into the dimension keys it sets, at its level.
    private mutating func expandProfile(_ input: LevelInput) {
        guard let located = input.tree.locate(PrecedenceFold.profileKey),
            PrecedenceFold.maySet(PrecedenceFold.profileKey, at: input.level),
            let name = located.node.string
        else { return }
        guard let profile = SecurityProfile(rawValue: name) else {
            refuse(
                input.level, PrecedenceFold.profileKey, located.valueMark,
                "\"\(name)\" is not a profile, so it sets no dimension",
                hint: "use one of the profiles of spec 7.3: "
                    + SecurityProfile.allCases.map(\.rawValue).joined(separator: ", "))
            return
        }
        let origin = ValueOrigin(
            level: input.level, mark: located.valueMark, keyMark: located.keyMark,
            profile: profile)
        let keyMark = located.keyMark ?? located.valueMark
        for (key, value) in profile.expansion {
            let node = ConfigNode(.string(value), mark: located.valueMark)
            var root = self.root
            let done = Self.setLeaf(
                in: &root, keys: Self.keys(of: key)[...], node: node, keyMark: keyMark,
                origin: origin)
            self.root = root
            if !done {
                refuse(
                    input.level, key, located.valueMark, "a mapping cannot become a value",
                    hint: RefusedValue.typeHint)
            }
        }
    }

    private mutating func merge(
        _ map: inout MapSlot, _ entries: [ConfigNode.Entry], path: KeyPath, level: ConfigLevel
    ) {
        for entry in entries {
            let childPath = path.appending(key: entry.key)
            let value = entry.value
            let index = map.index(of: entry.key)
            let origin = ValueOrigin(level: level, mark: value.mark, keyMark: entry.keyMark)

            if PrecedenceFold.unionLists.contains(childPath) {
                mergeUnion(
                    &map, index: index, entry: entry, path: childPath, level: level,
                    origin: origin)
                continue
            }

            if let children = value.entries, !children.isEmpty {
                var child: MapSlot
                var isNew = false
                if let index {
                    switch map.entries[index].slot {
                    case .map(let existing):
                        child = existing
                    case .leaf(let leaf) where leaf.node.isNull:
                        // Spec is silent on null; a null value gives way to a mapping as a
                        // scalar would.
                        child = MapSlot(origin: origin, entries: [])
                    default:
                        refuse(
                            level, childPath, value.mark, "a value cannot become a mapping",
                            hint: RefusedValue.typeHint)
                        continue
                    }
                } else {
                    child = MapSlot(origin: origin, entries: [])
                    isNew = true
                }
                merge(&child, children, path: childPath, level: level)
                if let index {
                    map.entries[index].slot = .map(child)
                } else if !(isNew && child.entries.isEmpty) {
                    map.entries.append(
                        SlotEntry(key: entry.key, keyMark: entry.keyMark, slot: .map(child)))
                }
                continue
            }

            // Spec 13.3: maps merge key by key, so an empty mapping sets no key. It is accepted
            // wherever the key table has the section, even at a level that may set none of
            // the keys below it (`run: {}` in a Global file).
            let isEmptyMapping = value.entries != nil
            guard
                PrecedenceFold.maySet(childPath, at: level)
                    || (isEmptyMapping && PrecedenceFold.isSection(childPath, at: level))
            else {
                refuse(
                    level, childPath, value.mark,
                    "the \(level.rawValue) level may not set this key (spec 13.4)")
                continue
            }

            if isEmptyMapping {
                // An empty mapping: merging it adds nothing to a mapping already there.
                guard let index else {
                    map.entries.append(
                        SlotEntry(
                            key: entry.key, keyMark: entry.keyMark,
                            slot: .map(MapSlot(origin: origin, entries: []))))
                    continue
                }
                switch map.entries[index].slot {
                case .map:
                    break
                case .leaf(let leaf) where leaf.node.isNull:
                    map.entries[index] = SlotEntry(
                        key: entry.key, keyMark: entry.keyMark,
                        slot: .map(MapSlot(origin: origin, entries: [])))
                default:
                    refuse(
                        level, childPath, value.mark, "a value cannot become a mapping",
                        hint: RefusedValue.typeHint)
                }
                continue
            }

            // A scalar, a null or a list that replaces.
            guard let index else {
                map.entries.append(
                    SlotEntry(
                        key: entry.key, keyMark: entry.keyMark,
                        slot: .leaf(LeafSlot(node: value, origin: origin, overridden: []))))
                continue
            }
            switch map.entries[index].slot {
            case .leaf(let leaf):
                map.entries[index] = SlotEntry(
                    key: entry.key, keyMark: entry.keyMark,
                    slot: .leaf(leaf.replaced(by: value, origin: origin)))
            case .map, .union:
                // Spec is silent on a value that would replace a mapping; refusing it keeps a
                // later level from removing a union list (and its deny entries) wholesale.
                refuse(
                    level, childPath, value.mark, "a mapping cannot become a value",
                    hint: RefusedValue.typeHint)
            }
        }
    }

    private mutating func mergeUnion(
        _ map: inout MapSlot, index: Int?, entry: ConfigNode.Entry, path: KeyPath,
        level: ConfigLevel, origin: ValueOrigin
    ) {
        let value = entry.value
        guard PrecedenceFold.maySet(path, at: level) else {
            refuse(
                level, path, value.mark,
                "the \(level.rawValue) level may not set this key (spec 13.4)")
            return
        }
        guard let items = value.sequence else {
            refuse(
                level, path, value.mark, "a union list takes a list; nothing is removed",
                hint: RefusedValue.typeHint)
            return
        }
        var union: UnionSlot
        if let index {
            guard case .union(let existing) = map.entries[index].slot else {
                refuse(
                    level, path, value.mark, "a value cannot become a union list",
                    hint: RefusedValue.typeHint)
                return
            }
            union = existing
        } else {
            union = UnionSlot(origin: origin, elements: [])
        }
        union.origin = origin
        let byID = path == PrecedenceFold.allowKey
        for item in items {
            union.add(
                item, origin: ValueOrigin(level: level, mark: item.mark, keyMark: nil), byID: byID)
        }
        let slotEntry = SlotEntry(key: entry.key, keyMark: entry.keyMark, slot: .union(union))
        if let index {
            map.entries[index] = slotEntry
        } else {
            map.entries.append(slotEntry)
        }
    }

    // MARK: Built-in excludes and disable

    /// Adds the built-in exclude patterns to `run.security.exclude` at the defaults level.
    mutating func seedExcludes(_ patterns: [String]) {
        let mark = PrecedenceFold.builtInExcludeMark
        let origin = ValueOrigin(level: .default, mark: mark, keyMark: mark)
        var root = self.root
        let done = Self.withUnion(
            in: &root, keys: Self.keys(of: PrecedenceFold.excludeKey)[...], origin: origin
        ) {
            union in
            for pattern in patterns {
                union.add(
                    ConfigNode(.string(pattern), mark: mark),
                    origin: ValueOrigin(level: .default, mark: mark, keyMark: nil), byID: false)
            }
        }
        self.root = root
        if !done {
            refuse(
                .default, PrecedenceFold.excludeKey, mark, "a value cannot become a union list",
                hint: RefusedValue.typeHint)
        }
    }

    /// Drops the allow rules whose ids `run.network.disable` lists, except the agent
    /// definition's own rules. Never touches any other list.
    // Spec is silent on whether a disable entry also drops a rule a later level adds again;
    // the effective disable list is applied to the effective allow list once, after every
    // level is folded, so it does.
    mutating func applyDisable(agentRuleIDs: Set<String>) -> ([DroppedAllowRule], [IgnoredDisable])
    {
        guard
            case .union(let disable)? = Self.slot(
                in: root, keys: Self.keys(of: PrecedenceFold.disableKey)[...])
        else { return ([], []) }
        var disabledBy: [String: ValueOrigin] = [:]
        var ignored: [IgnoredDisable] = []
        for element in disable.elements {
            guard let id = element.node.string else { continue }
            if agentRuleIDs.contains(id) {
                ignored.append(IgnoredDisable(id: id, origin: element.origin))
            } else if disabledBy[id] == nil {
                disabledBy[id] = element.origin
            }
        }
        var dropped: [DroppedAllowRule] = []
        var root = self.root
        _ = Self.withUnion(
            in: &root, keys: Self.keys(of: PrecedenceFold.allowKey)[...], origin: nil
        ) {
            union in
            union.elements.removeAll { element in
                guard let id = element.node["id"]?.string, let by = disabledBy[id] else {
                    return false
                }
                dropped.append(
                    DroppedAllowRule(
                        id: id, rule: element.node, origin: element.origin, disabledBy: by))
                return true
            }
        }
        self.root = root
        return (dropped, ignored)
    }

    // MARK: Helpers

    private mutating func refuse(
        _ level: ConfigLevel, _ path: KeyPath, _ mark: SourceMark, _ reason: String,
        hint: String? = nil
    ) {
        refused.append(
            RefusedValue(level: level, path: path, mark: mark, reason: reason, hint: hint))
    }

    private static func keys(of path: KeyPath) -> [String] {
        path.components.compactMap {
            if case .key(let key) = $0 { return key }
            return nil
        }
    }

    private static func slot(in map: MapSlot, keys: ArraySlice<String>) -> Slot? {
        guard let first = keys.first, let index = map.index(of: first) else { return nil }
        let slot = map.entries[index].slot
        if keys.count == 1 { return slot }
        guard case .map(let child) = slot else { return nil }
        return Self.slot(in: child, keys: keys.dropFirst())
    }

    /// Sets the leaf at `keys`, creating mappings on the way with `origin`. False when a step
    /// meets a value that is not a mapping, or the leaf's place holds a mapping or union list.
    private static func setLeaf(
        in map: inout MapSlot, keys: ArraySlice<String>, node: ConfigNode, keyMark: SourceMark,
        origin: ValueOrigin
    ) -> Bool {
        guard let first = keys.first else { return false }
        let index = map.index(of: first)
        if keys.count == 1 {
            guard let index else {
                map.entries.append(
                    SlotEntry(
                        key: first, keyMark: keyMark,
                        slot: .leaf(LeafSlot(node: node, origin: origin, overridden: []))))
                return true
            }
            guard case .leaf(let leaf) = map.entries[index].slot else { return false }
            map.entries[index] = SlotEntry(
                key: first, keyMark: keyMark, slot: .leaf(leaf.replaced(by: node, origin: origin)))
            return true
        }
        var child: MapSlot
        if let index {
            guard case .map(let existing) = map.entries[index].slot else { return false }
            child = existing
        } else {
            child = MapSlot(origin: origin, entries: [])
        }
        let done = setLeaf(
            in: &child, keys: keys.dropFirst(), node: node, keyMark: keyMark, origin: origin)
        guard done else { return false }
        if let index {
            map.entries[index].slot = .map(child)
        } else {
            map.entries.append(SlotEntry(key: first, keyMark: keyMark, slot: .map(child)))
        }
        return true
    }

    /// Runs `body` on the union list at `keys`. With an `origin`, creates the list and the
    /// mappings on the way when missing; without one, does nothing when the list is missing.
    /// False when a step or the list's place holds something else.
    private static func withUnion(
        in map: inout MapSlot, keys: ArraySlice<String>, origin: ValueOrigin?,
        _ body: (inout UnionSlot) -> Void
    ) -> Bool {
        guard let first = keys.first else { return false }
        let index = map.index(of: first)
        let keyMark = origin?.keyMark ?? origin?.mark
        if keys.count == 1 {
            var union: UnionSlot
            if let index {
                guard case .union(let existing) = map.entries[index].slot else { return false }
                union = existing
            } else {
                guard let origin else { return true }
                union = UnionSlot(origin: origin, elements: [])
            }
            body(&union)
            if let index {
                map.entries[index].slot = .union(union)
            } else if let keyMark {
                map.entries.append(SlotEntry(key: first, keyMark: keyMark, slot: .union(union)))
            }
            return true
        }
        var child: MapSlot
        if let index {
            guard case .map(let existing) = map.entries[index].slot else { return false }
            child = existing
        } else {
            guard let origin else { return true }
            child = MapSlot(origin: origin, entries: [])
        }
        let done = withUnion(in: &child, keys: keys.dropFirst(), origin: origin, body)
        guard done else { return false }
        if let index {
            map.entries[index].slot = .map(child)
        } else if let keyMark {
            map.entries.append(SlotEntry(key: first, keyMark: keyMark, slot: .map(child)))
        }
        return true
    }
}
