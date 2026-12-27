import AviaryKit
import Foundation
import Testing

@testable import AviaryConfig

/// The frozen effective configuration: canonical JSON, the
/// `configHash`, the origins JSON and the one change allowed after the freeze. Groundwork for
/// The effective configuration is the same for the same input.
@Suite struct EffectiveConfigTests {
    // MARK: Helpers

    /// 16 GB of physical memory, injected; the tests never read the machine.
    static let memory16GB: UInt64 = 16 << 30

    static let builder = EffectiveConfigBuilder.withoutWholeValidation

    static func file(_ level: ConfigLevel) -> String { "/test/\(level.rawValue).yaml" }

    static func defaults(memory: UInt64 = memory16GB) -> LevelInput {
        LevelInput(level: .default, tree: V1Defaults.tree(physicalMemory: memory))
    }

    static func level(_ level: ConfigLevel, _ json: String, file: String? = nil) throws
        -> LevelInput
    {
        LevelInput(level: level, tree: try NodeBuilder.json(json, file: file ?? Self.file(level)))
    }

    /// Defaults, Global, Project and Run: the four levels version 1 feeds.
    static func inputs(files: [ConfigLevel: String] = [:]) throws -> [LevelInput] {
        [
            defaults(),
            try level(
                .global,
                #"""
                {"run": {"network": {"deny": ["evil.example.com"],
                  "allow": [{"id": "gh", "host": "github.com", "port": 443}]},
                 "changes": {"apply": "manual"}},
                 "vm": {"memoryBudgetPercent": 60}}
                """#, file: files[.global]),
            try level(
                .project,
                #"""
                {"run": {"env": {"B": "2", "A": "1"},
                  "network": {"allow": [{"id": "npm", "host": "registry.npmjs.org"}],
                   "deny": ["bad.example.com"]}},
                 "image": {"disk": "64GB", "packages": {"apt": ["git", "curl"]}}}
                """#, file: files[.project]),
            try level(
                .run,
                #"{"run": {"vm": {"profile": "large"}, "network": {"mode": "open"}}}"#,
                file: files[.run]),
        ]
    }

    static func build(_ inputs: [LevelInput]) throws -> EffectiveConfig {
        try builder.build(inputs).config
    }

    /// A small deterministic generator, so a shuffle is the same on every run of the tests.
    struct SplitMix64: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    /// `node` with the entries of every mapping shuffled. Sequences keep their order.
    static func shuffled(_ node: ConfigNode, _ rng: inout SplitMix64) -> ConfigNode {
        switch node.value {
        case .mapping(let entries):
            var out: [ConfigNode.Entry] = []
            for entry in entries {
                out.append(
                    ConfigNode.Entry(
                        key: entry.key, keyMark: entry.keyMark,
                        value: shuffled(entry.value, &rng)))
            }
            out.shuffle(using: &rng)
            return ConfigNode(.mapping(out), mark: node.mark)
        case .sequence(let items):
            var out: [ConfigNode] = []
            for item in items { out.append(shuffled(item, &rng)) }
            return ConfigNode(.sequence(out), mark: node.mark)
        default:
            return node
        }
    }

    /// `node` with the value at `path` changed by `change`, or removed when it returns `nil`.
    static func changing(
        _ node: ConfigNode, at path: ArraySlice<KeyPath.Component>,
        _ change: (ConfigNode) -> ConfigNode?
    ) -> ConfigNode? {
        guard let step = path.first else { return change(node) }
        switch (step, node.value) {
        case (.key(let key), .mapping(let entries)):
            var out: [ConfigNode.Entry] = []
            for entry in entries {
                if entry.key == key {
                    if let value = changing(entry.value, at: path.dropFirst(), change) {
                        out.append(
                            ConfigNode.Entry(key: key, keyMark: entry.keyMark, value: value))
                    }
                } else {
                    out.append(entry)
                }
            }
            return ConfigNode(.mapping(out), mark: node.mark)
        case (.index(let index), .sequence(let items)):
            var out = items
            if let value = changing(items[index], at: path.dropFirst(), change) {
                out[index] = value
            } else {
                out.remove(at: index)
            }
            return ConfigNode(.sequence(out), mark: node.mark)
        default:
            return node
        }
    }

    /// A different scalar of the same kind.
    static func otherScalar(_ node: ConfigNode) -> ConfigNode? {
        switch node.value {
        case .null: return ConfigNode(.bool(false), mark: node.mark)
        case .bool(let b): return ConfigNode(.bool(!b), mark: node.mark)
        case .int(let i): return ConfigNode(.int(i + 1), mark: node.mark)
        case .float(let d): return ConfigNode(.float(d + 0.5), mark: node.mark)
        case .string(let s): return ConfigNode(.string(s + "x"), mark: node.mark)
        default: return nil
        }
    }

    static func jsonObject(_ data: Data) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    // MARK: Canonical JSON and hash

    @Test func canonicalJSONIsRFC8785WithoutMarks() throws {
        let tree = try NodeBuilder.json(
            #"{"b": 1, "a": {"y": true, "x": "s\n"}, "l": [2, 1.5, null], "e": {}}"#)
        let text = String(decoding: try EffectiveConfig.canonicalJSON(of: tree), as: UTF8.self)
        #expect(text == #"{"a":{"x":"s\n","y":true},"b":1,"e":{},"l":[2,1.5,null]}"#)
        #expect(
            try EffectiveConfig.configHash(of: tree)
                == ContentHash.sha256Hex(Data(text.utf8)))
    }

    @Test func theHashIsTheSHA256OfTheStoredBytes() throws {
        let config = try Self.build(try Self.inputs())
        #expect(ContentHash.isSHA256Hex(config.configHash))
        #expect(config.configHash == ContentHash.sha256Hex(config.canonicalJSON))
        #expect(config.configHash == (try EffectiveConfig.configHash(of: config.tree)))
        #expect(config.canonicalJSONString == String(decoding: config.canonicalJSON, as: UTF8.self))
        // The stored JSON names no file and no level.
        #expect(!config.canonicalJSONString.contains("/test/"))
        #expect(!config.canonicalJSONString.contains(BuiltInDefaults.file))
    }

    @Test func foldingTheSameInputsTwiceGivesTheSameBytes() throws {
        let first = try Self.build(try Self.inputs())
        let second = try Self.build(try Self.inputs())
        #expect(first.canonicalJSON == second.canonicalJSON)
        #expect(first.configHash == second.configHash)
        #expect(first.originsJSON == second.originsJSON)
        #expect(first == second)
    }

    @Test func shufflingMappingOrderChangesNoByte() throws {
        let base = try Self.build(try Self.inputs())
        var rng = SplitMix64(state: 0x5EED)
        for _ in 0..<20 {
            let inputs = try Self.inputs().map {
                LevelInput(level: $0.level, tree: Self.shuffled($0.tree, &rng))
            }
            let config = try Self.build(inputs.shuffled(using: &rng))
            #expect(config.canonicalJSON == base.canonicalJSON)
            #expect(config.configHash == base.configHash)
            #expect(config.originsJSON == base.originsJSON)
        }
    }

    @Test func marksAndFilePathsDoNotReachTheHash() throws {
        let base = try Self.build(try Self.inputs())
        let moved = try Self.build(
            try Self.inputs(files: [
                .global: "/elsewhere/config.yaml", .project: "/other/p.yaml",
                .run: "<run flags>",
            ]))
        #expect(moved.configHash == base.configHash)
        #expect(moved.canonicalJSON == base.canonicalJSON)
        // The origins do name the files, so they differ.
        #expect(moved.originsJSON != base.originsJSON)
        #expect(moved.originsJSONString.contains("/elsewhere/config.yaml"))
    }

    @Test func everyKeyChangeChangesTheHash() throws {
        let config = try Self.build(try Self.inputs())
        var seen: Set<String> = [config.configHash]
        var paths: [KeyPath] = []
        config.tree.walk { path, located in
            if !path.isRoot { paths.append(path) }
            _ = located
        }
        #expect(paths.count > 50)
        for path in paths {
            let node = try #require(config.tree.node(at: path))
            // A changed scalar.
            if let changed = Self.otherScalar(node),
                let tree = Self.changing(config.tree, at: path.components[...], { _ in changed })
            {
                let hash = try EffectiveConfig.configHash(of: tree)
                #expect(!seen.contains(hash), "changing \(path) did not change the hash")
                seen.insert(hash)
            }
            // The key removed.
            if let tree = Self.changing(config.tree, at: path.components[...], { _ in nil }) {
                let hash = try EffectiveConfig.configHash(of: tree)
                #expect(hash != config.configHash, "removing \(path) did not change the hash")
            }
        }
        // A key added, and a union list in another order.
        let added = try #require(
            Self.changing(config.tree, at: [.key("run")][...]) { run in
                ConfigNode(
                    .mapping(
                        (run.entries ?? [])
                            + [ConfigNode.Entry(key: "extra", keyMark: run.mark, value: run)]),
                    mark: run.mark)
            })
        #expect(try EffectiveConfig.configHash(of: added) != config.configHash)
        let denyPath = PrecedenceFold.denyKey
        let reordered = try #require(
            Self.changing(config.tree, at: denyPath.components[...]) { deny in
                ConfigNode(.sequence((deny.sequence ?? []).reversed()), mark: deny.mark)
            })
        #expect(try EffectiveConfig.configHash(of: reordered) != config.configHash)
    }

    @Test func aChangeAtALevelChangesTheHash() throws {
        let base = try Self.build(try Self.inputs())
        var inputs = try Self.inputs()
        inputs[3] = try Self.level(
            .run, #"{"run": {"vm": {"profile": "small"}, "network": {"mode": "open"}}}"#)
        let changed = try Self.build(inputs)
        #expect(changed.configHash != base.configHash)
        #expect(changed.run.vm?.profile == "small")
    }

    @Test func physicalMemoryChangesTheHash() throws {
        // Standard memory is min(12 GB, 40% of physical memory), so identical
        // files give a different hash on a Mac with another amount of memory.
        let small = try Self.build([Self.defaults(memory: 16 << 30)])
        let large = try Self.build([Self.defaults(memory: 64 << 30)])
        #expect(small.settings.vm?.profiles?["standard"]?.memory == "6GB")
        #expect(large.settings.vm?.profiles?["standard"]?.memory == "12GB")
        #expect(small.configHash != large.configHash)
    }

    @Test func numbersJSONCannotHoldAreRefused() throws {
        let nan = try NodeBuilder.json(#"{"a": 1}"#)
        let bad = ConfigNode(
            .mapping([
                ConfigNode.Entry(
                    key: "a", keyMark: nan.mark, value: .init(.float(.nan), mark: nan.mark))
            ]),
            mark: nan.mark)
        #expect(throws: AviaryError.self) { try EffectiveConfig.configHash(of: bad) }
        let huge = ConfigNode(
            .mapping([
                ConfigNode.Entry(
                    key: "a", keyMark: nan.mark, value: .init(.int(Int.max), mark: nan.mark))
            ]),
            mark: nan.mark)
        #expect(throws: AviaryError.self) { try EffectiveConfig.configHash(of: huge) }
    }

    // MARK: Origins JSON

    @Test func originsJSONListsEveryKey() throws {
        let fold = PrecedenceFold.fold(try Self.inputs())
        let config = try Self.builder.build(fold).config
        let object = try Self.jsonObject(config.originsJSON)
        #expect(object.count == fold.origins.count)
        for (path, record) in fold.origins.all {
            let member = try #require(object[path.description] as? [String: Any], "\(path)")
            #expect(member["level"] as? String == record.level.rawValue)
            #expect(member["file"] as? String == record.origin.mark.file)
            #expect(member["line"] as? Int == record.origin.mark.line)
            #expect((member["overridden"] as? [Any])?.count == record.overridden.count)
        }
        // Every scalar of the tree outside a union list's elements has a record.
        var scalars: [String] = []
        config.tree.walk { path, located in
            if located.node.entries == nil, located.node.sequence == nil,
                !path.components.contains(where: {
                    if case .index = $0 { return true }
                    return false
                })
            {
                scalars.append(path.description)
            }
        }
        #expect(!scalars.isEmpty)
        for path in scalars {
            #expect(object[path] != nil, "no origin for \(path)")
        }
        // Union lists and their elements.
        #expect(object["run.network.deny"] != nil)
        #expect(object["run.network.deny[0]"] != nil)
        #expect(object["run.network.allow[1]"] != nil)
    }

    @Test func originsJSONCarriesOverriddenValuesProfilesAndNotApplicable() throws {
        let config = try Self.build(try Self.inputs())
        let object = try Self.jsonObject(config.originsJSON)
        let mode = try #require(object["run.network.mode"] as? [String: Any])
        #expect(mode["level"] as? String == "run")
        let overridden = try #require(mode["overridden"] as? [[String: Any]])
        #expect(overridden.first?["level"] as? String == "default")
        #expect(overridden.first?["profile"] as? String == "open-network")
        #expect(overridden.first?["value"] as? String == "open")
        let quic = try #require(object["run.network.quic"] as? [String: Any])
        #expect(quic["notApplicable"] == nil)

        // Allowlist mode makes run.network.quic not applicable. The built-in default is open
        // so the run level names allowlist.
        var inputs = try Self.inputs()
        inputs[inputs.count - 1] = try Self.level(
            .run, #"{"run": {"network": {"mode": "allowlist"}}}"#)
        let allowlist = try Self.build(inputs)
        let marked = try Self.jsonObject(allowlist.originsJSON)
        let na = try #require(
            (marked["run.network.quic"] as? [String: Any])?["notApplicable"] as? [String: Any])
        #expect(na["because"] as? String == "run.network.mode")
        #expect(na["reason"] as? String == NotApplicableRules.allowlistModeReason)
    }

    // MARK: Typed view

    @Test func typedAccessorsReadTheEffectiveValues() throws {
        let config = try Self.build(try Self.inputs())
        #expect(config.run.network?.mode == .open)
        #expect(config.run.vm?.profile == "large")
        #expect(config.run.changes?.apply == .manual)
        #expect(config.run.env == ["A": "1", "B": "2"])
        #expect(config.run.network?.allow?.compactMap(\.id) == ["gh", "npm"])
        #expect(config.run.network?.deny == ["evil.example.com", "bad.example.com"])
        #expect(config.image.disk == "64GB")
        #expect(config.image.os == .linux)
        #expect(config.settings.vm?.memoryBudgetPercent == 60)
        #expect(config.settings.storage?.root == "~/Library/Application Support/Aviary")
        #expect(config.value(at: KeyPath(keys: "run", "profile"))?.string == "open-network")
    }

    @Test func aValueThatMissesItsTypeIsAConfigError() throws {
        let inputs = [
            Self.defaults(),
            try Self.level(.project, #"{"run": {"network": {"mode": "deny"}}}"#),
        ]
        do {
            _ = try Self.build(inputs)
            Issue.record("a mode outside the enum was frozen")
        } catch let error as AviaryError {
            #expect(error.code == .configInvalid)
            let diagnostic = try #require(error.diagnostics.first)
            #expect(diagnostic.keyPath == "run.network.mode")
            #expect(diagnostic.filePath == Self.file(.project))
        }
    }

    // MARK: Builder

    @Test func theWholeValidationHookSeesTheTreeAndBlocksOnErrors() throws {
        let finding = Diagnostic(
            filePath: "/test/project.yaml", line: 3, column: 5, keyPath: "run.network.mode",
            problem: "refused as a whole")
        let blocking = EffectiveConfigBuilder { tree in
            tree.node(at: KeyPath(keys: "run", "network", "mode"))?.string == "open"
                ? [finding] : []
        }
        do {
            _ = try blocking.build(try Self.inputs())
            Issue.record("an error of the whole validation did not block")
        } catch let error as AviaryError {
            #expect(error.code == .configInvalid)
            #expect(error.diagnostics == [finding])
        }

        var warning = finding
        warning.severity = .warning
        let warning2 = warning
        let warns = EffectiveConfigBuilder { _ in [warning2] }
        let output = try warns.build(try Self.inputs())
        #expect(output.warnings == [warning])
        #expect(output.config == (try Self.build(try Self.inputs())))
    }

    @Test func aValueTheFoldLeftOutBlocksTheBuild() throws {
        let path = KeyPath(keys: "vm", "memoryBudgetPercent")
        #expect(!PrecedenceFold.maySet(path, at: .run))
        let inputs = [
            Self.defaults(), try Self.level(.run, #"{"vm": {"memoryBudgetPercent": 90}}"#),
        ]
        do {
            _ = try Self.build(inputs)
            Issue.record("a key the Run level may not set was frozen without it")
        } catch let error as AviaryError {
            #expect(error.code == .configInvalid)
            #expect(error.diagnostics.first?.keyPath == "vm.memoryBudgetPercent")
            #expect(error.diagnostics.first?.filePath == Self.file(.run))
        }
    }

    @Test func theOutputCarriesDroppedAndIgnoredDisables() throws {
        var inputs = try Self.inputs()
        inputs.append(
            try Self.level(.project, #"{"run": {"network": {"disable": ["gh", "own"]}}}"#))
        let output = try Self.builder.build(inputs, agentRuleIDs: ["own"])
        #expect(output.droppedAllowRules.map(\.id) == ["gh"])
        #expect(output.ignoredDisables.map(\.id) == ["own"])
        #expect(output.config.run.network?.allow?.compactMap(\.id) == ["npm"])
    }

    // MARK: The one change after the freeze

    static let allowOrigin = ValueOrigin(
        level: .project, mark: NodeBuilder.mark(12, 9, file: "/test/allow.yaml"),
        keyMark: NodeBuilder.mark(11, 5, file: "/test/allow.yaml"))

    @Test func addingAnAllowRuleLeavesTheOriginalUnchanged() throws {
        let original = try Self.build(try Self.inputs())
        let snapshot = original
        let rule = ConfigRule(host: "pypi.org", id: "pypi", port: 443)
        let added = try original.addingAllowRule(rule, writtenAt: Self.allowOrigin)

        #expect(original == snapshot)
        #expect(original.run.network?.allow?.compactMap(\.id) == ["gh", "npm"])
        #expect(original.allowRulesAddedDuringRun.isEmpty)

        #expect(added.run.network?.allow?.compactMap(\.id) == ["gh", "npm", "pypi"])
        #expect(added.run.network?.allow?.last == rule)
        #expect(added.allowRulesAddedDuringRun == ["pypi"])
        #expect(added.configHash != original.configHash)
        #expect(added.configHash == ContentHash.sha256Hex(added.canonicalJSON))
        let record = try #require(added.origins["run.network.allow[2]"])
        #expect(record.level == .project)
        #expect(record.origin.mark.file == "/test/allow.yaml")
        // Everything but the allow list is as it was.
        let withoutAllow = { (tree: ConfigNode) in
            Self.changing(tree, at: PrecedenceFold.allowKey.components[...]) { _ in nil }
        }
        let a = try #require(withoutAllow(original.tree))
        let b = try #require(withoutAllow(added.tree))
        #expect(try EffectiveConfig.configHash(of: a) == (try EffectiveConfig.configHash(of: b)))
        #expect(added.origins.count == original.origins.count + 1)
        #expect(try Self.jsonObject(added.originsJSON)["run.network.allow[2]"] != nil)
    }

    @Test func addingIsDeterministicAndCreatesTheListWhenAbsent() throws {
        let bare = try Self.build([Self.defaults()])
        #expect(bare.value(at: PrecedenceFold.allowKey) == nil)
        let rule = ConfigRule(host: "pypi.org", id: "pypi")
        let one = try bare.addingAllowRule(rule, writtenAt: Self.allowOrigin)
        let two = try bare.addingAllowRule(rule, writtenAt: Self.allowOrigin)
        #expect(one.canonicalJSON == two.canonicalJSON)
        #expect(one.originsJSON == two.originsJSON)
        #expect(one.run.network?.allow == [rule])
        #expect(one.origins["run.network.allow"]?.level == .project)
        #expect(one.origins["run.network.allow[0]"] != nil)
        // The origins stay in tree walk order.
        var walked: [KeyPath] = []
        one.tree.walk { path, _ in
            if one.origins[path] != nil { walked.append(path) }
        }
        #expect(walked == one.origins.paths)
    }

    @Test func aSameIDRuleReplacesTheEffectiveRule() throws {
        let original = try Self.build(try Self.inputs())
        let rule = ConfigRule(host: "api.github.com", id: "gh")
        let added = try original.addingAllowRule(rule, writtenAt: Self.allowOrigin)
        #expect(added.run.network?.allow?.compactMap(\.id) == ["gh", "npm"])
        #expect(added.run.network?.allow?.first?.host == "api.github.com")
        let record = try #require(added.origins["run.network.allow[0]"])
        #expect(record.level == .project)
        #expect(record.overridden.map(\.origin.level) == [.global])
        #expect(record.overridden.first?.value["host"]?.string == "github.com")
        // The list's own record keeps the latest level that wrote it.
        #expect(added.origins["run.network.allow"]?.level == .project)
    }

    @Test func aRuleWithoutAnIDIsRefused() throws {
        let original = try Self.build([Self.defaults()])
        #expect(throws: AviaryError.self) {
            try original.addingAllowRule(ConfigRule(host: "x.example"), writtenAt: Self.allowOrigin)
        }
    }
}
