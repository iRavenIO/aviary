import AviaryKit
import Testing

@testable import AviaryConfig

/// Hand-written cases for every rule of the precedence fold,
/// with the pairs that do not apply.
@Suite struct PrecedenceFoldTests {
    // MARK: Helpers

    /// The file name a level's marks carry in these tests.
    static func file(_ level: ConfigLevel) -> String { "/test/\(level.rawValue).yaml" }

    /// A level from JSON text; its marks name the level's own file.
    static func level(_ level: ConfigLevel, _ json: String) throws -> LevelInput {
        LevelInput(level: level, tree: try NodeBuilder.json(json, file: file(level)))
    }

    /// The built-in defaults for a Mac with 32 GB of memory.
    static var defaults: LevelInput {
        LevelInput(level: .default, tree: BuiltInDefaults.tree(physicalMemory: 32 << 30))
    }

    static func path(_ text: String) -> KeyPath {
        (try? KeyPath(parsing: text)) ?? KeyPath()
    }

    static func string(_ result: FoldResult, _ text: String) -> String? {
        result.value(at: path(text))?.string
    }

    static func strings(_ result: FoldResult, _ text: String) -> [String] {
        result.value(at: path(text))?.sequence?.compactMap(\.string) ?? []
    }

    static func ids(_ result: FoldResult) -> [String] {
        result.value(at: PrecedenceFold.allowKey)?.sequence?.compactMap { $0["id"]?.string } ?? []
    }

    // MARK: Levels

    @Test func theTypeHasAllSixLevelsAndVersionOneFeedsFour() {
        // The six, with the two policy levels in their places.
        #expect(
            ConfigLevel.allCases == [
                .default, .policyDefault, .global, .agent, .project, .projectAgent, .run, .policy,
            ])
        #expect(ConfigLevel.allCases.map(\.rank) == [1, 2, 3, 4, 5, 6, 7, 8])
        #expect(ConfigLevel.firstVersion == [.default, .global, .project, .run])
        #expect(
            ConfigLevel.allCases.map(\.badge) == [
                "DEFAULT", "POLICY", "GLOBAL", "AGENT", "PROJECT", "PROJECT", "RUN", "POLICY",
            ])
        #expect(ConfigLevel.policy.keyTableLevel == nil)
        #expect(ConfigLevel.policyDefault.keyTableLevel == nil)
        #expect(ConfigLevel.projectAgent.keyTableLevel == .project)
        #expect(ConfigLevel.default.keyTableLevel == nil)
    }

    @Test func levelsFoldInFixedOrderLaterWinning() throws {
        let inputs = [
            try Self.level(.run, #"{"run": {"vm": {"profile": "r"}}}"#),
            try Self.level(.agent, #"{"run": {"vm": {"profile": "a"}}}"#),
            try Self.level(.projectAgent, #"{"run": {"vm": {"profile": "pa"}}}"#),
            try Self.level(.global, #"{"run": {"vm": {"profile": "g"}}}"#),
            try Self.level(.project, #"{"run": {"vm": {"profile": "p"}}}"#),
            Self.defaults,
        ]
        let result = PrecedenceFold.fold(inputs)
        #expect(Self.string(result, "run.vm.profile") == "r")
        let origin = try #require(result.origins["run.vm.profile"])
        #expect(origin.level == .run)
        #expect(origin.origin.mark.file == Self.file(.run))
        #expect(
            origin.overridden.map(\.origin.level) == [
                .default, .global, .agent, .project, .projectAgent,
            ])
        #expect(origin.overridden.map(\.value.string) == ["standard", "g", "a", "p", "pa"])
        #expect(origin.overridden[0].origin.mark.file == BuiltInDefaults.file)
        #expect(origin.overridden[1].origin.mark.file == Self.file(.global))
        #expect(result.refused.isEmpty)
    }

    @Test func theFoldIsDeterministic() throws {
        let inputs = [
            Self.defaults,
            try Self.level(
                .global,
                #"{"run": {"profile": "open-network", "network": {"deny": ["a.example"]}}}"#),
            try Self.level(
                .project,
                #"{"run": {"network": {"allow": [{"id": "x", "host": "x.example"}]}}}"#),
        ]
        let first = PrecedenceFold.fold(inputs)
        let second = PrecedenceFold.fold(inputs)
        #expect(first == second)
        #expect(first.origins.paths == second.origins.paths)
    }

    // MARK: Profiles

    @Test func aProfileExpandsAtTheLevelWhereItIsWritten() throws {
        let global = try Self.level(.global, #"{"run": {"profile": "open-network"}}"#)
        let result = PrecedenceFold.fold([Self.defaults, global])
        #expect(Self.string(result, "run.network.mode") == "open")
        let mode = try #require(result.origins["run.network.mode"])
        #expect(mode.level == .global)
        #expect(mode.origin.profile == .openNetwork)
        let profileMark = try #require(global.tree.mark(at: PrecedenceFold.profileKey))
        #expect(mode.origin.mark == profileMark)
        #expect(mode.overridden.map(\.origin.level) == [.default, .default])
        #expect(mode.overridden.first?.origin.profile == .openNetwork)
        #expect(mode.overridden.last?.origin.profile == nil)
        // The other dimensions are set again by the same profile at the same level.
        for key in ["run.filesystem.mode", "run.guest.user", "run.changes.apply"] {
            #expect(result.origins[key]?.level == .global, "\(key)")
            #expect(result.origins[key]?.origin.profile == .openNetwork, "\(key)")
        }
        #expect(result.origins["run.profile"]?.origin.profile == nil)
    }

    @Test func explicitKeysAtTheSameLevelOverrideTheProfile() throws {
        let global = try Self.level(
            .global, #"{"run": {"profile": "open-network", "network": {"mode": "allowlist"}}}"#)
        let result = PrecedenceFold.fold([Self.defaults, global])
        #expect(Self.string(result, "run.network.mode") == "allowlist")
        let mode = try #require(result.origins["run.network.mode"])
        #expect(mode.level == .global)
        #expect(mode.origin.profile == nil)
        let last = try #require(mode.overridden.last)
        #expect(last.origin.level == .global)
        #expect(last.origin.profile == .openNetwork)
        #expect(last.value.string == "open")
    }

    @Test func aLaterProfileReplacesAllFourDimensions() throws {
        let global = try Self.level(
            .global,
            #"""
            {"run": {"filesystem": {"mode": "direct"}, "network": {"mode": "open"},
                     "guest": {"user": "root"}, "changes": {"apply": "automatic"}}}
            """#)
        let project = try Self.level(.project, #"{"run": {"profile": "strict"}}"#)
        let result = PrecedenceFold.fold([Self.defaults, global, project])
        let expected = [
            ("run.filesystem.mode", "isolated"), ("run.network.mode", "allowlist"),
            ("run.guest.user", "agent"), ("run.changes.apply", "manual"),
        ]
        for (key, value) in expected {
            #expect(Self.string(result, key) == value, "\(key)")
            #expect(result.origins[key]?.level == .project, "\(key)")
            #expect(result.origins[key]?.origin.profile == .strict, "\(key)")
            #expect(result.origins[key]?.overridden.last?.origin.level == .global, "\(key)")
        }
    }

    @Test func aLaterSingleKeyReplacesOnlyThatKey() throws {
        let global = try Self.level(.global, #"{"run": {"profile": "open-network"}}"#)
        let project = try Self.level(.project, #"{"run": {"network": {"mode": "allowlist"}}}"#)
        let result = PrecedenceFold.fold([Self.defaults, global, project])
        #expect(Self.string(result, "run.network.mode") == "allowlist")
        #expect(result.origins["run.network.mode"]?.level == .project)
        #expect(Self.string(result, "run.profile") == "open-network")
        for key in ["run.filesystem.mode", "run.guest.user", "run.changes.apply"] {
            #expect(result.origins[key]?.level == .global, "\(key)")
        }
    }

    @Test func aDirectProfileLeavesChangeApplyInPlace() throws {
        let global = try Self.level(.global, #"{"run": {"changes": {"apply": "automatic"}}}"#)
        let project = try Self.level(.project, #"{"run": {"profile": "full-access"}}"#)
        let result = PrecedenceFold.fold([Self.defaults, global, project])
        #expect(Self.string(result, "run.filesystem.mode") == "direct")
        #expect(Self.string(result, "run.guest.user") == "root")
        #expect(Self.string(result, "run.changes.apply") == "automatic")
        #expect(result.origins["run.changes.apply"]?.level == .global)
    }

    // MARK: Maps, scalars, lists that replace

    @Test func mapsMergeKeyByKey() throws {
        let agent = try Self.level(.agent, #"{"run": {"env": {"A": "1", "B": "agent"}}}"#)
        let project = try Self.level(
            .project,
            #"{"run": {"env": {"B": "project", "C": "3"}, "changes": {"limits": {"maxFiles": 10}}}}"#
        )
        let result = PrecedenceFold.fold([Self.defaults, agent, project])
        #expect(Self.string(result, "run.env.A") == "1")
        #expect(Self.string(result, "run.env.B") == "project")
        #expect(Self.string(result, "run.env.C") == "3")
        #expect(result.origins["run.env.A"]?.level == .agent)
        #expect(result.origins["run.env.B"]?.level == .project)
        #expect(result.origins["run.env.B"]?.overridden.map(\.origin.level) == [.agent])
        #expect(result.value(at: Self.path("run.changes.limits.maxFiles"))?.int == 10)
        #expect(result.origins["run.changes.limits.maxFiles"]?.level == .project)
        #expect(Self.string(result, "run.changes.limits.maxBytes") == "20 MB")
        #expect(result.origins["run.changes.limits.maxBytes"]?.level == .default)
        #expect(result.origins["run.changes.limits"] == nil)
    }

    @Test func listsThatAreNotUnionListsReplace() throws {
        let agent = try Self.level(.agent, #"{"run": {"agent": {"args": ["--a", "--b"]}}}"#)
        let project = try Self.level(
            .project,
            #"{"run": {"agent": {"args": ["--c"]}, "filesystem": {"vmLocal": ["node_modules"]}}}"#
        )
        let result = PrecedenceFold.fold([Self.defaults, agent, project])
        #expect(Self.strings(result, "run.agent.args") == ["--c"])
        #expect(Self.strings(result, "run.filesystem.vmLocal") == ["node_modules"])
        let vmLocal = try #require(result.origins["run.filesystem.vmLocal"])
        #expect(vmLocal.level == .project)
        #expect(vmLocal.overridden.first?.value.sequence?.count == BuiltInLists.vmLocal.count)
        #expect(result.origins["run.filesystem.vmLocal[0]"] == nil)
    }

    // MARK: Union lists

    @Test func unionListsAddAcrossLevels() throws {
        let global = try Self.level(
            .global,
            #"""
            {"run": {"network": {"deny": ["g.example"], "tlsPassthrough": ["tg.example"],
                                 "allow": [{"id": "g", "host": "g.example"}]},
                     "changes": {"protected": ["g/**"]}, "security": {"exclude": ["g.secret"]}}}
            """#)
        let agent = try Self.level(
            .agent,
            #"{"run": {"network": {"deny": ["a.example"], "tlsPassthrough": ["ta.example"]}}}"#)
        let project = try Self.level(
            .project,
            #"""
            {"run": {"network": {"deny": ["p.example"], "allowPrivate": ["10.0.0.0/8"]},
                     "changes": {"protected": ["p/**"]}, "security": {"exclude": ["p.secret"]}}}
            """#)
        let projectAgent = try Self.level(
            .projectAgent, #"{"run": {"network": {"allowPrivate": ["192.168.1.0/24"]}}}"#)
        let run = try Self.level(
            .run,
            #"{"run": {"network": {"deny": ["r.example"], "allow": [{"id": "r", "host": "r.example"}]}}}"#
        )
        let result = PrecedenceFold.fold(
            [Self.defaults, global, agent, project, projectAgent, run], builtInExcludes: ["*.pem"])
        #expect(result.refused.isEmpty)
        #expect(
            Self.strings(result, "run.network.deny") == [
                "g.example", "a.example", "p.example", "r.example",
            ])
        #expect(
            (0..<4).map { result.origins["run.network.deny[\($0)]"]?.level } == [
                .global, .agent, .project, .run,
            ])
        #expect(result.origins["run.network.deny"]?.level == .run)
        #expect(Self.strings(result, "run.network.tlsPassthrough") == ["tg.example", "ta.example"])
        #expect(
            Self.strings(result, "run.network.allowPrivate") == ["10.0.0.0/8", "192.168.1.0/24"])
        #expect(result.origins["run.network.allowPrivate[1]"]?.level == .projectAgent)
        #expect(Self.strings(result, "run.changes.protected") == ["g/**", "p/**"])
        #expect(Self.strings(result, "run.security.exclude") == ["*.pem", "g.secret", "p.secret"])
        #expect(Self.ids(result) == ["g", "r"])
        #expect(result.origins["run.network.allow[1]"]?.level == .run)
        #expect(PrecedenceFold.unionLists.count == 8)
    }

    @Test func aDuplicateInAUnionListKeepsTheEarlierEntry() throws {
        let global = try Self.level(.global, #"{"run": {"network": {"deny": ["x.example"]}}}"#)
        let project = try Self.level(
            .project, #"{"run": {"network": {"deny": ["x.example", "y.example"]}}}"#)
        let result = PrecedenceFold.fold([Self.defaults, global, project])
        #expect(Self.strings(result, "run.network.deny") == ["x.example", "y.example"])
        #expect(result.origins["run.network.deny[0]"]?.level == .global)
    }

    @Test func anAllowRuleWithTheSameIDAtALaterLevelReplacesTheEarlier() throws {
        let global = try Self.level(
            .global,
            #"""
            {"run": {"network": {"allow": [{"id": "x", "host": "old.example"},
                                           {"id": "y", "host": "y.example"}]}}}
            """#)
        let project = try Self.level(
            .project, #"{"run": {"network": {"allow": [{"id": "x", "host": "new.example"}]}}}"#)
        let result = PrecedenceFold.fold([Self.defaults, global, project])
        #expect(Self.ids(result) == ["x", "y"])
        #expect(result.value(at: Self.path("run.network.allow[0].host"))?.string == "new.example")
        let rule = try #require(result.origins["run.network.allow[0]"])
        #expect(rule.level == .project)
        #expect(rule.overridden.map(\.origin.level) == [.global])
        #expect(rule.overridden.first?.value["host"]?.string == "old.example")
        #expect(result.origins["run.network.allow[1]"]?.level == .global)
    }

    @Test func disableDropsAllowRuleIDs() throws {
        let global = try Self.level(
            .global,
            #"""
            {"run": {"network": {"allow": [{"id": "npm", "host": "registry.npmjs.org"},
                                           {"id": "github", "host": "github.com"}]}}}
            """#)
        let agent = try Self.level(.agent, #"{"run": {"network": {"disable": ["github"]}}}"#)
        let project = try Self.level(.project, #"{"run": {"network": {"disable": ["npm"]}}}"#)
        let result = PrecedenceFold.fold([Self.defaults, global, agent, project])
        #expect(Self.ids(result).isEmpty)
        #expect(result.droppedAllowRules.map(\.id) == ["npm", "github"])
        #expect(result.droppedAllowRules.map(\.disabledBy.level) == [.project, .agent])
        #expect(result.droppedAllowRules.map(\.origin.level) == [.global, .global])
        #expect(Self.strings(result, "run.network.disable") == ["github", "npm"])
    }

    @Test func disableNeverDropsTheAgentDefinitionsOwnRules() throws {
        let agent = try Self.level(
            .agent,
            #"{"run": {"network": {"allow": [{"id": "anthropic-api", "host": "api.anthropic.com"}]}}}"#
        )
        let project = try Self.level(
            .project, #"{"run": {"network": {"disable": ["anthropic-api"]}}}"#)
        let result = PrecedenceFold.fold(
            [Self.defaults, agent, project], agentRuleIDs: ["anthropic-api"])
        #expect(Self.ids(result) == ["anthropic-api"])
        #expect(result.droppedAllowRules.isEmpty)
        #expect(result.ignoredDisables.map(\.id) == ["anthropic-api"])
        #expect(result.ignoredDisables.first?.origin.level == .project)
    }

    // A project tries to remove a Global deny entry or a built-in exclude pattern.
    @Test func aProjectCannotRemoveAGlobalDenyEntry() throws {
        let global = try Self.level(.global, #"{"run": {"network": {"deny": ["evil.example"]}}}"#)
        let tries = [
            #"{"run": {"network": {"deny": []}}}"#,
            #"{"run": {"network": {"disable": ["evil.example"]}}}"#,
            #"{"run": {"network": {"deny": null}}}"#,
            #"{"run": {"network": {"deny": "other.example"}}}"#,
            #"{"run": {"network": "open"}}"#,
            #"{"run": null}"#,
            #"{"run": {"profile": "full-access"}}"#,
        ]
        for text in tries {
            let project = try Self.level(.project, text)
            let result = PrecedenceFold.fold([Self.defaults, global, project])
            #expect(Self.strings(result, "run.network.deny") == ["evil.example"], "\(text)")
            #expect(result.origins["run.network.deny[0]"]?.level == .global, "\(text)")
        }
    }

    @Test func aProjectCannotRemoveABuiltInExcludePattern() throws {
        let tries = [
            #"{"run": {"security": {"exclude": []}}}"#,
            #"{"run": {"security": {"exclude": null}}}"#,
            #"{"run": {"security": "none"}}"#,
            #"{"run": {"network": {"disable": [".env", "*.pem"]}}}"#,
            #"{"run": {"security": {"exclude": [".env", "build/secret.txt"]}}}"#,
        ]
        let builtIn = PrecedenceFold.builtInExcludePatterns
        #expect(builtIn.contains(".env"))
        for text in tries {
            let project = try Self.level(.project, text)
            let result = PrecedenceFold.fold([Self.defaults, project])
            let effective = Self.strings(result, "run.security.exclude")
            #expect(Array(effective.prefix(builtIn.count)) == builtIn, "\(text)")
            for i in builtIn.indices {
                let origin = result.origins["run.security.exclude[\(i)]"]
                #expect(origin?.level == .default, "\(text)")
                #expect(origin?.origin.mark.file == BuiltInDefaults.file, "\(text)")
            }
        }
        let added = try Self.level(
            .project, #"{"run": {"security": {"exclude": [".env", "build/secret.txt"]}}}"#)
        let result = PrecedenceFold.fold([Self.defaults, added])
        #expect(Self.strings(result, "run.security.exclude") == builtIn + ["build/secret.txt"])
    }

    @Test func builtInExcludesArePresentWithoutAnyLevel() {
        let result = PrecedenceFold.fold([])
        #expect(
            Self.strings(result, "run.security.exclude") == PrecedenceFold.builtInExcludePatterns)
    }

    // MARK: Not applicable

    // At fold level: inherited run.changes.apply automatic with a Project direct.
    @Test func inheritedChangeApplyUnderDirectIsNotApplicable() throws {
        let global = try Self.level(.global, #"{"run": {"changes": {"apply": "automatic"}}}"#)
        for text in [
            #"{"run": {"profile": "direct"}}"#, #"{"run": {"filesystem": {"mode": "direct"}}}"#,
        ] {
            let project = try Self.level(.project, text)
            let result = PrecedenceFold.fold([Self.defaults, global, project])
            #expect(result.refused.isEmpty, "\(text)")
            #expect(Self.string(result, "run.changes.apply") == "automatic", "\(text)")
            let apply = try #require(result.origins["run.changes.apply"])
            #expect(apply.level == .global, "\(text)")
            #expect(apply.notApplicable?.display == "not applicable: direct writes", "\(text)")
            #expect(apply.notApplicable?.because == KeyPath(keys: "run", "filesystem", "mode"))
        }
        let isolated = PrecedenceFold.fold([Self.defaults, global])
        #expect(isolated.origins["run.changes.apply"]?.notApplicable == nil)
    }

    @Test func openModeOnlyKeysAreNotApplicableUnderAllowlist() throws {
        let global = try Self.level(
            .global,
            #"{"run": {"network": {"mode": "allowlist", "quic": true, "tlsPassthrough": ["t.example"]}}}"#
        )
        let allowlist = PrecedenceFold.fold([Self.defaults, global])
        #expect(allowlist.origins["run.network.quic"]?.notApplicable?.reason == "allowlist mode")
        // The bypass list applies in allowlist mode too.
        #expect(allowlist.origins["run.network.tlsPassthrough"]?.notApplicable == nil)
        #expect(allowlist.value(at: Self.path("run.network.quic"))?.bool == true)
        let project = try Self.level(.project, #"{"run": {"profile": "open-network"}}"#)
        let open = PrecedenceFold.fold([Self.defaults, global, project])
        #expect(open.origins["run.network.quic"]?.notApplicable == nil)
        #expect(open.origins["run.network.tlsPassthrough"]?.notApplicable == nil)
    }

    // MARK: Key table

    @Test func aLevelMayOnlySetTheKeysTheKeyTableGivesIt() throws {
        let global = try Self.level(
            .global,
            #"{"run": {"network": {"allowPrivate": ["10.0.0.0/8"], "disable": ["x"]}, "env": {"A": "1"}}}"#
        )
        let project = try Self.level(
            .project,
            #"{"app": {"banner": false}, "run": {"changes": {"protectedDefaults": false}}}"#)
        let run = try Self.level(
            .run,
            #"{"run": {"network": {"recordBodies": false}, "changes": {"limits": {"maxFiles": 1}}}}"#
        )
        let result = PrecedenceFold.fold([Self.defaults, global, project, run])
        #expect(
            Set(result.refused.map(\.path.description)) == [
                "run.network.allowPrivate", "run.network.disable", "run.env.A", "app.banner",
                "run.changes.protectedDefaults", "run.network.recordBodies",
                "run.changes.limits.maxFiles",
            ])
        #expect(result.value(at: Self.path("run.env")) == nil)
        #expect(Self.strings(result, "run.network.allowPrivate").isEmpty)
        #expect(result.value(at: Self.path("app.banner"))?.bool == true)
        #expect(result.value(at: Self.path("run.changes.limits.maxFiles"))?.int == 200)
        #expect(result.refused.first?.mark.file == Self.file(.global))
    }

    @Test func maySetReadsTheGeneratedKeyTable() {
        let p = Self.path
        #expect(PrecedenceFold.maySet(p("run.network.allowPrivate"), at: .project))
        #expect(PrecedenceFold.maySet(p("run.network.allowPrivate"), at: .projectAgent))
        #expect(!PrecedenceFold.maySet(p("run.network.allowPrivate"), at: .global))
        #expect(PrecedenceFold.maySet(p("run.image.version"), at: .run))
        #expect(!PrecedenceFold.maySet(p("run.image.version"), at: .project))
        #expect(PrecedenceFold.maySet(p("run.env.ANY_NAME"), at: .agent))
        #expect(PrecedenceFold.maySet(p("vm.profiles.huge.cpus"), at: .global))
        #expect(PrecedenceFold.maySet(p("image.packages.apt"), at: .project))
        #expect(!PrecedenceFold.maySet(p("image.os"), at: .global))
        #expect(PrecedenceFold.maySet(p("run.network.allow[3].host"), at: .run))
        #expect(!PrecedenceFold.maySet(p("run.nothing"), at: .global))
        #expect(PrecedenceFold.maySet(p("anything.at.all"), at: .default))
        // Every leaf key of the table agrees with maySet at its own levels.
        // A Policy file is no level: its paths sit under force, defaults and allow.
        for kind in ConfigKind.allCases where kind != .policy {
            for info in ConfigKeyTable.keys(for: kind) where !info.levels.isEmpty {
                let path = KeyPath(info.path.split(separator: ".").map { .key(String($0)) })
                for level in ConfigLevel.allCases {
                    guard let column = level.keyTableLevel else { continue }
                    // Level 5 is `agents.<id>.run`: run keys only.
                    let allowed =
                        info.levels.contains(column)
                        && (level != .projectAgent || info.path.hasPrefix("run."))
                    #expect(
                        PrecedenceFold.maySet(path, at: level) == allowed,
                        "\(info.path) at \(level)")
                }
            }
        }
    }

    // MARK: Origins

    @Test func everyKeyHasAnOriginWithItsMark() throws {
        let project = try Self.level(.project, #"{"run": {"vm": {"cpus": 6}}}"#)
        let result = PrecedenceFold.fold([Self.defaults, project])
        let cpus = try #require(result.origins["run.vm.cpus"])
        let mark = try #require(project.tree.mark(at: Self.path("run.vm.cpus")))
        #expect(cpus.origin.mark == mark)
        #expect(cpus.origin.keyMark == project.tree.locate(Self.path("run.vm.cpus"))?.keyMark)
        #expect(cpus.overridden.isEmpty)
        // Every leaf of the effective tree has a record, and only those paths and list elements.
        var leaves: [KeyPath] = []
        result.tree.walk { path, located in
            switch located.node.value {
            case .mapping(let entries) where !entries.isEmpty: break
            default:
                if !path.isRoot { leaves.append(path) }
            }
        }
        let unionElementsOutsideUnions = leaves.filter { path in
            guard case .index = path.components.last else { return false }
            return !PrecedenceFold.unionLists.contains(path.parent)
        }
        let expected = leaves.filter { !unionElementsOutsideUnions.contains($0) }
            .filter { path in
                // Paths inside list elements (such as allow[0].host) have no record.
                !path.components.dropLast().contains {
                    if case .index = $0 { return true } else { return false }
                }
            }
        #expect(result.origins.paths == expected)
        #expect(
            result.origins["run.agent.skipPermissions"]?.origin.mark.file == BuiltInDefaults.file)
    }

    // MARK: Level inputs from files

    @Test func aProjectFileFeedsLevelsFourAndFive() throws {
        let document = try NodeBuilder.json(
            #"""
            {"schema": 1, "kind": "Project", "project": {"id": "p", "name": "P", "path": "/x"},
             "image": {"disk": "50GB"}, "run": {"vm": {"profile": "large"}},
             "agents": {"codex": {"run": {"vm": {"cpus": 2}}}}}
            """#, file: "/test/project.yaml")
        let levels = LevelInput.levels(fromDocument: document, kind: .project, agentID: "codex")
        #expect(levels.map(\.level) == [.project, .projectAgent])
        #expect(levels[0].tree.keys == ["image", "run"])
        #expect(levels[1].tree.keys == ["run"])
        #expect(levels[1].tree.node(at: Self.path("run.vm.cpus"))?.int == 2)
        #expect(
            LevelInput.levels(fromDocument: document, kind: .project, agentID: "droid").count == 1)
        let result = PrecedenceFold.fold([Self.defaults] + levels)
        #expect(result.refused.isEmpty)
        #expect(result.origins["run.vm.cpus"]?.level == .projectAgent)
        #expect(result.origins["image.disk"]?.level == .project)
        #expect(result.value(at: Self.path("project")) == nil)
    }

    @Test func globalAndAgentFilesFeedTheirLevels() throws {
        let global = try NodeBuilder.json(
            #"{"schema": 1, "kind": "Global", "app": {"banner": false}}"#, file: "/g.yaml")
        let levels = LevelInput.levels(fromDocument: global, kind: .global, agentID: nil)
        #expect(levels.map(\.level) == [.global])
        #expect(levels[0].tree.keys == ["app"])
        let agent = try NodeBuilder.json(
            #"{"schema": 1, "kind": "Agent", "id": "codex", "definition": {}, "run": {}}"#,
            file: "/a.yaml")
        let agentLevels = LevelInput.levels(fromDocument: agent, kind: .agent, agentID: "codex")
        #expect(agentLevels.map(\.level) == [.agent])
        #expect(agentLevels[0].tree.keys == ["run"])
        #expect(LevelInput.levels(fromDocument: agent, kind: .baseImage, agentID: nil).isEmpty)
    }
}
