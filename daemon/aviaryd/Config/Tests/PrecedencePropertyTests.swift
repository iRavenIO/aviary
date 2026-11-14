import AviaryKit
import Foundation
import Testing

@testable import AviaryConfig

/// CF-5 (spec 17.7): a property test over random files at all six levels. The fold is
/// deterministic, matches a reference implementation (`ReferenceFold`, written from the
/// specification text only), and every key's origin is correct. Also the safety properties of
/// 13.3: a later level never removes a deny or exclude entry, a disabled rule never comes back,
/// a level never sets a key the 13.4 table forbids, and the result does not depend on the order
/// the levels are given in or on key order inside a level.
///
/// `AVIARY_PROPERTY_ITERATIONS` sets the number of scenarios per test (default 500) and
/// `AVIARY_PROPERTY_SEED` the first seed (decimal or `0x` hex). A failure names the seed of the
/// failing scenario; rerun it alone with that seed and one iteration.
@Suite struct PrecedencePropertyTests {
    // MARK: Configuration

    static let defaultSeed: UInt64 = 0x5EED_0013_0003
    static let defaultIterations = 500

    static var iterations: Int {
        guard let text = ProcessInfo.processInfo.environment["AVIARY_PROPERTY_ITERATIONS"],
            let n = Int(text), n > 0
        else { return defaultIterations }
        return n
    }

    static var baseSeed: UInt64 {
        guard let text = ProcessInfo.processInfo.environment["AVIARY_PROPERTY_SEED"] else {
            return defaultSeed
        }
        if text.hasPrefix("0x") { return UInt64(text.dropFirst(2), radix: 16) ?? defaultSeed }
        return UInt64(text) ?? defaultSeed
    }

    static let builtInExcludes = BuiltInLists.excludes.map(\.pattern)

    /// Each property test runs as this many parameterized cases, which Swift Testing runs in
    /// parallel; case `shard` takes every scenario whose index modulo the count is `shard`, so
    /// together they cover the same seeds as one loop would.
    static let shardCount = 8
    static let shards = Array(0..<shardCount)

    /// Runs `check` on this shard's share of `iterations` scenarios and records the first one
    /// that fails, with its seed and how to rerun it.
    static func forEachScenario(
        shard: Int, forbidden: Bool = false, _ check: (RandomScenario) -> [String]
    ) {
        for i in stride(from: shard, to: iterations, by: shardCount) {
            let seed = baseSeed &+ UInt64(i)
            let scenario = RandomLevels.make(seed: seed, forbidden: forbidden)
            let problems = check(scenario)
            if !problems.isEmpty {
                let shown = problems.prefix(12).joined(separator: "\n  ")
                Issue.record(
                    """
                    seed \(seed) (0x\(String(seed, radix: 16))) (scenario \(i)); \
                    rerun with AVIARY_PROPERTY_SEED=\(seed) AVIARY_PROPERTY_ITERATIONS=1
                      \(shown)
                    levels: \(scenario.model.map { "\($0.level): \(RefValue.map($0.tree))" })
                    agent rule ids: \(scenario.agentOwnRuleIDs.sorted())
                    """)
                return
            }
        }
    }

    // MARK: Helpers

    static func keyPath(_ dotted: String) -> KeyPath {
        KeyPath(dotted.split(separator: ".").map { .key(String($0)) })
    }

    static func fold(_ scenario: RandomScenario) -> FoldResult {
        PrecedenceFold.fold(scenario.inputs, agentRuleIDs: scenario.agentOwnRuleIDs)
    }

    static func reference(_ scenario: RandomScenario) -> RefResult {
        ReferenceFold.fold(
            scenario.model, agentOwnRuleIDs: scenario.agentOwnRuleIDs,
            builtInExcludes: builtInExcludes)
    }

    static func strings(_ node: ConfigNode?) -> [String] {
        node?.sequence?.compactMap(\.string) ?? []
    }

    /// The mark a value written at `level` has in that level's file: the mark of the value at
    /// `path`, or of the level's `run.profile` when the value came from the profile.
    static func expectedMark(
        _ scenario: RandomScenario, _ level: RefLevel, _ path: String, fromProfile: Bool
    ) -> SourceMark? {
        let tree = scenario.input(level)?.tree
        return tree?.mark(at: fromProfile ? PrecedenceFold.profileKey : keyPath(path))
    }

    /// The mark of the union-list element equal to `value` in `level`'s file; for a built-in
    /// exclude the defaults never wrote, the fold's built-in mark.
    static func expectedElementMark(
        _ scenario: RandomScenario, _ level: RefLevel, _ path: String, _ value: RefValue
    ) -> SourceMark? {
        let written = scenario.input(level)?.tree.node(at: keyPath(path))?.sequence ?? []
        if let node = written.first(where: { RefConvert.value($0) == value }) { return node.mark }
        if level == .defaults, path == "run.security.exclude" {
            return PrecedenceFold.builtInExcludeMark
        }
        return nil
    }

    static func priors(_ list: [OverriddenValue]) -> [RefPrior] {
        list.map {
            RefPrior(
                level: RefLevel($0.origin.level), value: RefConvert.value($0.value),
                fromProfile: $0.origin.profile != nil)
        }
    }

    // MARK: Comparison with the reference

    /// Every difference between the fold and the reference model for one scenario.
    static func differences(_ scenario: RandomScenario, _ folded: FoldResult? = nil) -> [String] {
        let result = folded ?? fold(scenario)
        let ref = reference(scenario)
        var out: [String] = []

        // Which paths have an origin record (see `EffectiveOrigins`).
        var expected: Set<KeyPath> = []
        for path in ref.leaves.keys { expected.insert(keyPath(path)) }
        for (path, list) in ref.unions {
            expected.insert(keyPath(path))
            for i in list.elements.indices { expected.insert(keyPath(path).appending(index: i)) }
        }
        for path in ref.emptyMaps { expected.insert(keyPath(path)) }
        let actual = Set(result.origins.paths)
        for path in expected.subtracting(actual).sorted(by: { $0.description < $1.description }) {
            out.append(
                "missing in fold: \(path) (reference \(ref.leaves[path.description].map(\.description) ?? "list or map"))"
            )
        }
        for path in actual.subtracting(expected).sorted(by: { $0.description < $1.description }) {
            out.append(
                "extra in fold: \(path) = \(result.value(at: path).map { RefConvert.value($0).description } ?? "nil")"
            )
        }

        for (path, leaf) in ref.leaves.sorted(by: { $0.key < $1.key }) {
            let kp = keyPath(path)
            guard let record = result.origins[kp], let node = result.value(at: kp) else { continue }
            let value = RefConvert.value(node)
            if value != leaf.value { out.append("\(path): fold \(value), reference \(leaf.value)") }
            if RefLevel(record.level) != leaf.level {
                out.append("\(path): origin \(record.level), reference \(leaf.level)")
            }
            if (record.origin.profile != nil) != leaf.fromProfile {
                out.append(
                    "\(path): fold profile mark \(String(describing: record.origin.profile)), reference fromProfile \(leaf.fromProfile)"
                )
            }
            if let mark = expectedMark(scenario, leaf.level, path, fromProfile: leaf.fromProfile),
                record.origin.mark != mark
            {
                out.append("\(path): origin mark \(record.origin.mark), expected \(mark)")
            }
            let overridden = priors(record.overridden)
            if overridden != leaf.overridden {
                out.append("\(path): overrode \(overridden), reference \(leaf.overridden)")
            }
            for (prior, value) in zip(leaf.overridden, record.overridden) {
                if let mark = expectedMark(
                    scenario, prior.level, path, fromProfile: prior.fromProfile),
                    value.origin.mark != mark
                {
                    out.append(
                        "\(path): overridden value mark \(value.origin.mark), expected \(mark)")
                }
            }
            let na = record.notApplicable?.display
            if na != ref.notApplicable[path] {
                out.append(
                    "\(path): not applicable \(na ?? "nil"), reference \(ref.notApplicable[path] ?? "nil")"
                )
            }
        }

        for (path, list) in ref.unions.sorted(by: { $0.key < $1.key }) {
            let kp = keyPath(path)
            guard let record = result.origins[kp] else { continue }
            let values = result.value(at: kp)?.sequence?.map(RefConvert.value) ?? []
            if values != list.elements.map(\.value) {
                out.append("\(path): fold \(values), reference \(list.elements.map(\.value))")
                continue
            }
            if RefLevel(record.level) != list.level {
                out.append("\(path): list origin \(record.level), reference \(list.level)")
            }
            let na = record.notApplicable?.display
            if na != ref.notApplicable[path] {
                out.append(
                    "\(path): not applicable \(na ?? "nil"), reference \(ref.notApplicable[path] ?? "nil")"
                )
            }
            for (i, element) in list.elements.enumerated() {
                guard let er = result.origins[kp.appending(index: i)] else { continue }
                if RefLevel(er.level) != element.level {
                    out.append(
                        "\(path)[\(i)] \(element.value): origin \(er.level), reference \(element.level)"
                    )
                }
                if let mark = expectedElementMark(scenario, element.level, path, element.value),
                    er.origin.mark != mark
                {
                    out.append("\(path)[\(i)]: origin mark \(er.origin.mark), expected \(mark)")
                }
                let overridden = priors(er.overridden)
                if overridden != element.overridden {
                    out.append(
                        "\(path)[\(i)]: overrode \(overridden), reference \(element.overridden)")
                }
            }
        }

        let dropped = result.droppedAllowRules.map(\.id)
        if dropped != ref.droppedRuleIDs {
            out.append("dropped allow rules: fold \(dropped), reference \(ref.droppedRuleIDs)")
        }
        if scenario.forbidden.isEmpty, !result.refused.isEmpty {
            out.append(
                "valid levels, yet the fold refused \(result.refused.map { "\($0.path)@\($0.level): \($0.reason)" })"
            )
        }
        return out
    }

    // MARK: CF-5

    @Test(arguments: shards) func theFoldMatchesTheReferenceWithEveryOrigin(shard: Int) {
        Self.forEachScenario(shard: shard) { Self.differences($0) }
    }

    /// The result does not depend on input order within what 13.3 fixes. Every scenario gives
    /// its levels in a random order and its mapping keys in a random order. Folding the same
    /// levels in the reverse order must give an identical result, marks and record order
    /// included; two equal results from two orders also show the fold is deterministic for that
    /// input. Writing the keys inside each level in another order must change no effective
    /// value and no origin level (marks move with the keys, so they are not compared there).
    @Test(arguments: shards) func theResultDoesNotDependOnLevelOrderOrKeyOrder(shard: Int) {
        Self.forEachScenario(shard: shard) { scenario in
            let a = Self.fold(scenario)
            var out: [String] = []
            var reversed = scenario
            reversed.inputs.reverse()
            if Self.fold(reversed) != a {
                out.append("folding the same levels in another order changed the result")
            }
            var rng = SeededGenerator(seed: ~scenario.seed)
            var other = scenario
            other.inputs = scenario.inputs.map { input in
                let tree = RefConvert.node(
                    RefConvert.value(input.tree), file: RefLevel(input.level).file, rng: &rng)
                return LevelInput(level: input.level, tree: tree)
            }
            let b = Self.fold(other)
            if RefConvert.value(a.tree) != RefConvert.value(b.tree) {
                out.append("effective values differ after reordering keys inside levels")
            }
            let la = Dictionary(
                uniqueKeysWithValues: a.origins.all.map { ($0.path, $0.origin.level) })
            let lb = Dictionary(
                uniqueKeysWithValues: b.origins.all.map { ($0.path, $0.origin.level) })
            if la != lb { out.append("origin levels differ after reordering keys inside levels") }
            return out
        }
    }

    // MARK: Safety properties of 13.3

    /// "Nothing can remove a deny entry or a built-in exclude pattern" (13.3), and a disabled
    /// rule never comes back. Both checks read the same fold of each scenario.
    @Test(arguments: shards) func aLaterLevelNeverUndoesADenyAnExcludeOrADisable(shard: Int) {
        Self.forEachScenario(shard: shard) { scenario in
            let full = Self.fold(scenario)
            return Self.denyAndExcludeProblems(scenario, full)
                + Self.disableProblems(scenario, full)
        }
    }

    /// Every built-in exclude and every deny or exclude entry any level writes is in effect,
    /// and what is in effect up to one level (a prefix picked by the scenario's seed) stays in
    /// effect after every later level.
    static func denyAndExcludeProblems(_ scenario: RandomScenario, _ full: FoldResult) -> [String] {
        let ordered = scenario.inputs.sorted { $0.level < $1.level }
        let deny = Set(strings(full.value(at: PrecedenceFold.denyKey)))
        let exclude = Set(strings(full.value(at: PrecedenceFold.excludeKey)))
        var out: [String] = []
        for missing in Set(builtInExcludes).subtracting(exclude) {
            out.append("built-in exclude \(missing) is not in effect")
        }
        for input in ordered {
            for entry in strings(input.tree.node(at: PrecedenceFold.denyKey))
            where !deny.contains(entry) {
                out.append("deny entry \(entry) written at \(input.level) is not in effect")
            }
            for entry in strings(input.tree.node(at: PrecedenceFold.excludeKey))
            where !exclude.contains(entry) {
                out.append("exclude entry \(entry) written at \(input.level) is not in effect")
            }
        }
        guard ordered.count > 1 else { return out }
        var rng = SeededGenerator(seed: scenario.seed ^ 0xD15C)
        let k = Int.random(in: 1..<ordered.count, using: &rng)
        var prefix = scenario
        prefix.inputs = Array(ordered.prefix(k))
        let partial = fold(prefix)
        let level = ordered[k - 1].level
        for entry in Set(strings(partial.value(at: PrecedenceFold.denyKey))).subtracting(deny) {
            out.append("deny entry \(entry), in effect up to \(level), was removed later")
        }
        for entry in Set(strings(partial.value(at: PrecedenceFold.excludeKey))).subtracting(exclude)
        {
            out.append("exclude entry \(entry), in effect up to \(level), was removed later")
        }
        return out
    }

    /// No allow rule whose id `run.network.disable` lists is in effect, except the agent
    /// definition's own rules, whatever level added it; and no rule is lost any other way.
    static func disableProblems(_ scenario: RandomScenario, _ result: FoldResult) -> [String] {
        let disabled = Set(strings(result.value(at: PrecedenceFold.disableKey)))
        let allow = result.value(at: PrecedenceFold.allowKey)?.sequence ?? []
        let effectiveIDs = Set(allow.compactMap { $0["id"]?.string })
        let own = scenario.agentOwnRuleIDs
        var out: [String] = []
        for id in effectiveIDs where disabled.contains(id) && !own.contains(id) {
            out.append("allow rule \(id) is in effect although run.network.disable lists it")
        }
        for input in scenario.inputs {
            for rule in input.tree.node(at: PrecedenceFold.allowKey)?.sequence ?? [] {
                guard let id = rule["id"]?.string, !effectiveIDs.contains(id) else { continue }
                if own.contains(id) {
                    out.append("the agent definition's own rule \(id) was dropped")
                } else if !disabled.contains(id) {
                    out.append(
                        "allow rule \(id) written at \(input.level) was lost without a disable")
                }
            }
        }
        return out
    }

    /// Scenarios where some levels also write a key the 13.4 table forbids there: each such
    /// value is refused, no value in effect or overridden comes from a level that may not set
    /// it, and the rest still matches the reference, which leaves those values out.
    @Test(arguments: shards) func aLevelNeverSetsAKeyTheKeyTableForbids(shard: Int) {
        Self.forEachScenario(shard: shard, forbidden: true) { scenario in
            let result = Self.fold(scenario)
            var out = Self.differences(scenario, result)
            for write in scenario.forbidden {
                let kp = Self.keyPath(write.path)
                let refused = result.refused.contains { r in
                    RefLevel(r.level) == write.level
                        && Array(r.path.components.prefix(kp.components.count)) == kp.components
                }
                if !refused { out.append("\(write.path) at \(write.level) was not refused") }
            }
            for (path, record) in result.origins.all {
                // An element of a list counts as the list's key.
                let keys = path.components.compactMap { c -> String? in
                    if case .key(let k) = c { return k } else { return nil }
                }
                let dotted = keys.joined(separator: ".")
                let origins = [record.origin] + record.overridden.map(\.origin)
                for origin in origins where !RefKeyTable.allowed(dotted, at: RefLevel(origin.level))
                {
                    // A mapping created on the way to a refused key is not a key of its own.
                    if result.value(at: path)?.entries != nil { continue }
                    out.append("\(path) has a value from \(origin.level), which 13.4 forbids there")
                }
            }
            return out
        }
    }

    @Test func theKeyTableMatchesSpec13_4() {
        for key in RefKeyTable.run {
            for level in RefLevel.allCases {
                let fold = PrecedenceFold.maySet(Self.keyPath(key.path), at: level.configLevel)
                #expect(
                    fold == key.allowed(at: level), "\(key.path) at \(level): fold says \(fold)")
            }
        }
        for (path, owner) in RandomLevels.extraKeys {
            // Level 5 and `image` is the known disagreement below.
            for level in RefLevel.allCases where !(level == .projectAgent && owner == .project) {
                let fold = PrecedenceFold.maySet(Self.keyPath(path), at: level.configLevel)
                let spec = level == .defaults || level == owner
                #expect(fold == spec, "\(path) at \(level): fold says \(fold)")
            }
        }
        #expect(PrecedenceFold.maySet(Self.keyPath("run.env.GOFLAGS"), at: .run))
        #expect(!PrecedenceFold.maySet(Self.keyPath("run.env.GOFLAGS"), at: .global))
    }

    /// Spec 13.3: level 5 is `agents.<agent-id>.run`, a `run` section only, and 13.4: "Keys
    /// under image may be set only in a Project or BaseImage file". The 13.4 column P counts
    /// `agents.<id>.run` for run keys, not for `image`. The fold once mapped level 5 to column
    /// P for every key; the reference model caught it and the fold now refuses it.
    @Test func levelFiveHoldsNoImageKeys() throws {
        let input = LevelInput(
            level: .projectAgent,
            tree: try NodeBuilder.json(
                #"{"image": {"disk": "200GB"}}"#, file: RefLevel.projectAgent.file))
        let result = PrecedenceFold.fold([input])
        #expect(!PrecedenceFold.maySet(Self.keyPath("image.disk"), at: .projectAgent))
        #expect(result.value(at: Self.keyPath("image.disk")) == nil)
        #expect(result.refused.contains { $0.level == .projectAgent })
    }

    @Test func theGeneratorCoversEveryLevelKeyAndProfile() {
        var keys: Set<String> = []
        var levels: Set<RefLevel> = []
        var profiles: Set<String> = []
        var repeatedRuleIDs = false
        // A property of the generator, not of the fold: a fixed sample is enough.
        for i in 0..<min(Self.iterations, 2000) {
            let scenario = RandomLevels.make(seed: Self.baseSeed &+ UInt64(i))
            var ids: [String] = []
            for input in scenario.model {
                levels.insert(input.level)
                for key in RefKeyTable.run where Self.lookup(input.tree, key.path) != nil {
                    keys.insert(key.path)
                }
                if case .string(let p)? = Self.lookup(input.tree, "run.profile") {
                    profiles.insert(p)
                }
                if case .list(let rules)? = Self.lookup(input.tree, "run.network.allow") {
                    ids += rules.compactMap(\.ruleID)
                }
            }
            if Set(ids).count < ids.count { repeatedRuleIDs = true }
        }
        #expect(Set(RefLevel.allCases).subtracting(levels).isEmpty)
        #expect(Set(RefKeyTable.run.map(\.path)).subtracting(keys).isEmpty)
        #expect(profiles == ["strict", "open-network", "direct", "full-access"])
        #expect(repeatedRuleIDs)
    }

    static func lookup(_ tree: [String: RefValue], _ path: String) -> RefValue? {
        var current: RefValue = .map(tree)
        for part in path.split(separator: ".") {
            guard case .map(let m) = current, let next = m[String(part)] else { return nil }
            current = next
        }
        return current
    }
}
