import AviaryKit
import Foundation
import Testing

@testable import AviaryConfig

/// Context plan task CTX-CFG-1 (amendment C45): the keys `run.context.size`,
/// `run.context.warnAt`, `run.context.actAt`, `run.context.atAct`, `auto.context`,
/// `auto.memory`, `auto.model` and `auto.provider`.
@Suite struct ContextConfigTests {
    typealias L = LoaderTests
    typealias F = PrecedenceFoldTests
    typealias W = FirewallPortsConfigTests

    // MARK: Helpers

    static let contextKeys = ["size", "warnAt", "actAt", "atAct"]
    static let autoKeys = ["context", "memory", "model", "provider"]

    /// A Project file for the web-app folder of `LoaderTests` with `body` after its header.
    static func projectText(_ body: String) -> String {
        """
        schema: 1
        kind: Project
        project:
          id: web-app-91c2e0
          name: web-app
          path: /Users/test/Projects/web-app
        \(body)
        """
    }

    /// A Global file with `body` after its header.
    static func globalText(_ body: String) -> String {
        """
        schema: 1
        kind: Global
        \(body)
        """
    }

    /// The snapshot of a Global file and a web-app Project file, each with its `body`.
    static func snapshot(global: String = "", project: String = "") -> ConfigSnapshot {
        L.load([L.globalPath: globalText(global), L.webAppPath: projectText(project)])
    }

    /// The schema findings under `prefix` of a Global file whose root holds `json` entries.
    static func globalSchema(_ json: String, prefix: String) throws -> [Diagnostic] {
        let document = try SchemaPassTests.json(#"{"schema": 1, "kind": "Global", "# + json + "}")
        return SchemaPass.check(document).filter { $0.keyPath.hasPrefix(prefix) }
    }

    static func runLevel(_ json: String) throws -> ConfigNode {
        try NodeBuilder.json(json, file: "/test/run.flags")
    }

    // MARK: Key table

    @Test func theKeyTableNamesTheLevelsOfTheAmendment() {
        func levels(_ key: String) -> [ConfigKeyInfo.Level]? {
            ConfigKeyTable.global.first { $0.path == key }?.levels
        }
        #expect(levels("run.context.size") == [.global, .project, .run])
        #expect(levels("run.context.warnAt") == [.global, .project])
        #expect(levels("run.context.actAt") == [.global, .project])
        #expect(levels("run.context.atAct") == [.global, .project, .run])
        for key in Self.autoKeys {
            #expect(levels("auto.\(key)") == [.global, .project], "\(key)")
            let project = ConfigKeyTable.project.first { $0.path == "auto.\(key)" }
            #expect(project?.levels == [.global, .project], "\(key)")
            #expect(!ConfigKeyTable.agent.contains { $0.path.hasPrefix("auto") })
        }
    }

    @Test func noContextOrAutoKeyIsAUnionList() {
        for path in PrecedenceFold.unionLists {
            #expect(!path.description.hasPrefix("run.context"))
            #expect(!path.description.hasPrefix("auto"))
        }
    }

    // MARK: Defaults

    @Test func theDefaultsAreAutoSeventyNinetyNotifyAndEveryDomainOff() throws {
        let config = try L.resolve(L.load(try L.validFiles())).config
        let context = try #require(config.run.context)
        #expect(context.size == "auto")
        #expect(context.warnAt == 70)
        #expect(context.actAt == 90)
        #expect(context.atAct == .notify)
        let auto = try #require(config.settings.auto)
        #expect(auto.context == .off)
        #expect(auto.memory == .off)
        #expect(auto.model == .off)
        #expect(auto.provider == .rules)
        for key in Self.contextKeys {
            #expect(config.origins["run.context.\(key)"]?.level == .default, "\(key)")
        }
        for key in Self.autoKeys {
            #expect(config.origins["auto.\(key)"]?.level == .default, "\(key)")
        }
    }

    // MARK: Levels

    @Test func eachContextKeyIsAcceptedAtEachOfItsLevels() throws {
        let values = [
            "size": #""200000""#, "warnAt": "60", "actAt": "80", "atAct": #""notify""#,
        ]
        let levels: [String: [ConfigLevel]] = [
            "size": [.global, .project, .run], "warnAt": [.global, .project],
            "actAt": [.global, .project], "atAct": [.global, .project, .run],
        ]
        for key in Self.contextKeys {
            for level in levels[key] ?? [] {
                let json = #"{"run": {"context": {""# + key + #"": "# + values[key]! + "}}}"
                let fold = PrecedenceFold.fold([F.defaults, try F.level(level, json)])
                #expect(fold.refused.isEmpty, "\(key) at \(level): \(fold.refused)")
                #expect(fold.origins["run.context.\(key)"]?.level == level, "\(key) at \(level)")
            }
        }
    }

    @Test func eachContextKeyIsRefusedAtALevelItDoesNotHave() throws {
        let cases: [(String, String, ConfigLevel)] = [
            ("size", #""200000""#, .agent), ("warnAt", "60", .agent), ("actAt", "80", .agent),
            ("atAct", #""notify""#, .agent), ("warnAt", "60", .run), ("actAt", "80", .run),
        ]
        for (key, value, level) in cases {
            let json = #"{"run": {"context": {""# + key + #"": "# + value + "}}}"
            let fold = PrecedenceFold.fold([F.defaults, try F.level(level, json)])
            #expect(
                fold.refused.map(\.path.description) == ["run.context.\(key)"],
                "\(key) at \(level)")
            #expect(fold.origins["run.context.\(key)"]?.level == .default, "\(key) at \(level)")
        }
    }

    @Test func eachAutoKeyIsAcceptedAtGlobalAndProjectOnly() throws {
        for key in Self.autoKeys {
            let value = key == "provider" ? #""rules""# : #""suggest""#
            let json = #"{"auto": {""# + key + #"": "# + value + "}}"
            for level in [ConfigLevel.global, .project] {
                let fold = PrecedenceFold.fold([F.defaults, try F.level(level, json)])
                #expect(fold.refused.isEmpty, "\(key) at \(level): \(fold.refused)")
                #expect(fold.origins["auto.\(key)"]?.level == level, "\(key) at \(level)")
            }
            for level in [ConfigLevel.agent, .run] {
                let fold = PrecedenceFold.fold([F.defaults, try F.level(level, json)])
                #expect(fold.refused.map(\.path.description) == ["auto.\(key)"], "\(key)")
                #expect(fold.origins["auto.\(key)"]?.level == .default, "\(key) at \(level)")
            }
        }
    }

    @Test func aProjectFileFeedsItsAutoSectionToTheProjectLevel() throws {
        let snapshot = Self.snapshot(
            global: "auto:\n  context: suggest\n  model: suggest",
            project: "auto:\n  context: off\n  memory: suggest")
        #expect(snapshot.isValid, "\(snapshot.diagnostics)")
        let config = try L.resolve(snapshot).config
        #expect(config.settings.auto?.context == .off)
        #expect(config.settings.auto?.memory == .suggest)
        #expect(config.settings.auto?.model == .suggest)
        #expect(config.origins["auto.context"]?.level == .project)
        #expect(config.origins["auto.model"]?.level == .global)
    }

    @Test func anAgentFileMayNotSetContextOrAutoKeys() throws {
        let document = try SchemaPassTests.json(
            #"{"schema": 1, "kind": "Agent", "id": "codex", "run": {"context": {"size": "auto"}}}"#)
        #expect(
            SchemaPass.check(document).map(\.keyPath).contains("run.context.size"))
        let auto = try SchemaPassTests.json(
            #"{"schema": 1, "kind": "Agent", "id": "codex", "auto": {"model": "off"}}"#)
        #expect(SchemaPass.check(auto).map(\.keyPath).contains("auto"))
    }

    @Test func aRunLevelAutoOrMarkIsRefused() throws {
        let snapshot = L.load(try L.validFiles())
        for (json, key) in [
            (#"{"run": {"context": {"warnAt": 60}}}"#, "run.context.warnAt"),
            (#"{"auto": {"model": "suggest"}}"#, "auto.model"),
        ] {
            let error = try #require(L.refusal(snapshot, run: try Self.runLevel(json)))
            #expect(error.diagnostics.map(\.keyPath) == [key], "\(json)")
        }
    }

    // MARK: Ranges

    @Test(arguments: ["auto", "100000", "200000", "1000000"])
    func aValidSizeIsAccepted(_ value: String) throws {
        #expect(ContextChecks.sizeProblem(value) == nil)
        let json = #""run": {"context": {"size": ""# + value + #""}}"#
        #expect(try Self.globalSchema(json, prefix: "run.context") == [])
        #expect(try W.whole(["context": ["size": value]]) == [])
        #expect(ContextChecks.tokens(value) == (value == "auto" ? nil : Int(value)))
    }

    @Test(arguments: ["99999", "1000001", "9999999", "Auto", "big", "0100000", ""])
    func aWrongSizeIsRefused(_ value: String) throws {
        let json = #""run": {"context": {"size": ""# + value + #""}}"#
        let schema = try Self.globalSchema(json, prefix: "run.context")
        let whole = try W.whole(["context": ["size": value]])
        #expect(!(schema + whole).isEmpty, "\(value)")
        #expect(ContextChecks.sizeProblem(value) != nil)
        #expect(ContextChecks.tokens(value) == nil)
        let all = schema + whole
        #expect(all.allSatisfy { $0.keyPath == "run.context.size" })
        #expect(all.allSatisfy { ($0.hint ?? "").contains("auto") })
    }

    @Test func aSizeAboveTheRangeNamesTheRange() throws {
        let found = try W.whole(["context": ["size": "1000001"]])
        #expect(found.map(\.problem) == [#""1000001" is not between 100000 and 1000000 tokens"#])
    }

    @Test func aSizeWrittenAsANumberIsRefusedWithAHintToQuoteIt() throws {
        let found = try Self.globalSchema(#""run": {"context": {"size": 200000}}"#, prefix: "run")
        #expect(found.map(\.keyPath) == ["run.context.size"])
        #expect(found.first?.hint?.contains("in quotes") == true)
    }

    static let markEdges: [(String, Int, Bool)] = [
        ("warnAt", 49, false), ("warnAt", 50, true), ("warnAt", 95, true), ("warnAt", 96, false),
        ("actAt", 59, false), ("actAt", 60, true), ("actAt", 99, true), ("actAt", 100, false),
    ]

    @Test(arguments: markEdges)
    func theMarksKeepTheirRanges(_ key: String, _ value: Int, _ valid: Bool) throws {
        let json = #""run": {"context": {""# + key + #"": "# + String(value) + "}}"
        let found = try Self.globalSchema(json, prefix: "run.context")
        #expect(found.isEmpty == valid, "\(key) \(value): \(found.map(\.problem))")
    }

    @Test(arguments: ["off", "suggest", "apply", "on", "Suggest"])
    func theAutoLevelsAreOffSuggestApply(_ value: String) throws {
        let found = try Self.globalSchema(#""auto": {"model": ""# + value + #""}"#, prefix: "auto")
        #expect(found.isEmpty == ["off", "suggest", "apply"].contains(value), "\(value)")
    }

    @Test(arguments: ["rules", "local-model", "model", ""])
    func theProvidersAreRulesAndLocalModel(_ value: String) throws {
        let found = try Self.globalSchema(
            #""auto": {"provider": ""# + value + #""}"#, prefix: "auto")
        #expect(found.isEmpty == ["rules", "local-model"].contains(value), "\(value)")
    }

    // MARK: Order of the marks

    @Test func actAtMustBeAboveWarnAtInTheWhole() throws {
        let found = try W.whole(["context": ["warnAt": 80, "actAt": 80]])
        #expect(found.count == 1)
        let problem = try #require(found.first?.problem)
        #expect(found.first?.keyPath == "run.context.actAt")
        #expect(problem.contains("run.context.actAt is 80"))
        #expect(problem.contains("run.context.warnAt, which is 80"))
        #expect(try W.whole(["context": ["warnAt": 80, "actAt": 81]]) == [])
    }

    @Test func theOrderIsCheckedAcrossLevels() throws {
        // Global warns at 85, the Project acts at 80: each file is valid, the whole is not.
        let snapshot = Self.snapshot(
            global: "run:\n  context:\n    warnAt: 85",
            project: "run:\n  context:\n    actAt: 80")
        #expect(snapshot.isValid, "\(snapshot.diagnostics)")
        let error = try #require(L.refusal(snapshot))
        #expect(error.diagnostics.map(\.keyPath) == ["run.context.actAt"])
        let problem = error.diagnostics.first?.problem ?? ""
        #expect(problem.contains("80") && problem.contains("85"))
        #expect(problem.contains("run.context.warnAt") && problem.contains("run.context.actAt"))
    }

    @Test func aWarnMarkAboveTheDefaultActMarkIsRefused() throws {
        let snapshot = Self.snapshot(project: "run:\n  context:\n    warnAt: 92")
        #expect(snapshot.isValid, "\(snapshot.diagnostics)")
        let error = try #require(L.refusal(snapshot))
        #expect(error.diagnostics.first?.problem.contains("which is 92") == true)
    }

    @Test func aHigherLevelCanRepairTheOrder() throws {
        let snapshot = Self.snapshot(
            global: "run:\n  context:\n    warnAt: 85",
            project: "run:\n  context:\n    warnAt: 60\n    actAt: 80")
        let config = try L.resolve(snapshot).config
        #expect(config.run.context?.warnAt == 60)
        #expect(config.run.context?.actAt == 80)
    }

    @Test func oneFileWithBothMarksOutOfOrderIsInvalid() {
        let snapshot = Self.snapshot(global: "run:\n  context:\n    warnAt: 90\n    actAt: 70")
        #expect(!snapshot.isValid)
        let keys = snapshot.diagnostics.map(\.keyPath)
        #expect(keys == ["run.context.actAt"], "\(snapshot.diagnostics)")
    }

    // MARK: Version gate

    static let gated: [(id: String, json: String, value: String)] = [
        ("context-compact", #""run": {"context": {"atAct": "compact"}}"#, "compact"),
        ("context-pause", #""run": {"context": {"atAct": "pause"}}"#, "pause"),
        ("auto-context-apply", #""auto": {"context": "apply"}"#, "apply"),
        ("auto-memory-apply", #""auto": {"memory": "apply"}"#, "apply"),
        ("auto-model-apply", #""auto": {"model": "apply"}"#, "apply"),
        ("auto-provider-local-model", #""auto": {"provider": "local-model"}"#, "local-model"),
    ]

    @Test func eachGatedValueIsRefusedWithItsMessage() throws {
        for (id, json, value) in Self.gated {
            #expect(try Self.globalSchema(json, prefix: "") == [], "\(id): in the schema")
            let root = try NodeBuilder.json(#"{"schema": 1, "kind": "Global", "# + json + "}")
            let found = VersionGate.check(root)
            let rule = try #require(VersionGate.rules.first { $0.id == id })
            #expect(found.count == 1, "\(id)")
            #expect(
                found.first?.problem
                    == "\"\(value)\" is \(VersionGate.notAvailable) (\(rule.feature))", "\(id)")
            #expect(rule.feature.hasSuffix("is not built yet"), "\(id)")
            #expect(found.first?.hint == rule.instead)
        }
    }

    @Test func theGateMessagesReadPlainly() throws {
        let messages = Dictionary(
            uniqueKeysWithValues: VersionGate.rules.map { ($0.id, $0.feature) })
        #expect(messages["context-compact"] == "compact at the act mark is not built yet")
        #expect(messages["context-pause"] == "pause at the act mark is not built yet")
        #expect(messages["auto-context-apply"] == "applying advice on the context is not built yet")
        #expect(messages["auto-memory-apply"] == "applying advice on memory is not built yet")
        #expect(messages["auto-model-apply"] == "applying advice on the model is not built yet")
        #expect(
            messages["auto-provider-local-model"] == "advice from the local model is not built yet")
    }

    @Test func theAcceptedValuesPassTheGate() throws {
        let root = try NodeBuilder.json(
            #"{"schema": 1, "kind": "Global", "run": {"context": {"atAct": "notify"}}, "#
                + #""auto": {"context": "suggest", "memory": "off", "model": "suggest", "#
                + #""provider": "rules"}}"#)
        #expect(VersionGate.check(root) == [])
    }

    @Test func aGatedValueInAProjectFileMakesItInvalid() {
        let snapshot = Self.snapshot(project: "auto:\n  model: apply")
        #expect(!snapshot.isValid)
        #expect(snapshot.diagnostics.map(\.keyPath) == ["auto.model"])
    }

    @Test func aGatedValueAtTheRunLevelIsRefused() throws {
        let snapshot = L.load(try L.validFiles())
        for value in ["compact", "pause"] {
            let run = try Self.runLevel(#"{"run": {"context": {"atAct": ""# + value + #""}}}"#)
            let error = try #require(L.refusal(snapshot, run: run))
            #expect(error.diagnostics.map(\.keyPath) == ["run.context.atAct"])
            #expect(error.diagnostics.first?.problem.contains(VersionGate.notAvailable) == true)
        }
    }

    // MARK: Fold

    @Test func theHighestLevelThatSetsTheSizeWins() throws {
        let fold = PrecedenceFold.fold([
            F.defaults,
            try F.level(.global, #"{"run": {"context": {"size": "200000"}}}"#),
            try F.level(.project, #"{"run": {"context": {"size": "300000"}}}"#),
            try F.level(.run, #"{"run": {"context": {"size": "auto"}}}"#),
        ])
        #expect(fold.refused.isEmpty, "\(fold.refused)")
        #expect(F.string(fold, "run.context.size") == "auto")
        #expect(fold.origins["run.context.size"]?.level == .run)
        let noRun = PrecedenceFold.fold([
            F.defaults,
            try F.level(.global, #"{"run": {"context": {"size": "200000"}}}"#),
            try F.level(.project, #"{"run": {"context": {"size": "300000"}}}"#),
        ])
        #expect(F.string(noRun, "run.context.size") == "300000")
    }

    @Test func eachMarkFoldsOnItsOwn() throws {
        let fold = PrecedenceFold.fold([
            F.defaults,
            try F.level(.global, #"{"run": {"context": {"warnAt": 60, "actAt": 95}}}"#),
            try F.level(.project, #"{"run": {"context": {"actAt": 85, "atAct": "notify"}}}"#),
        ])
        #expect(fold.value(at: F.path("run.context.warnAt"))?.wholeNumber == 60)
        #expect(fold.value(at: F.path("run.context.actAt"))?.wholeNumber == 85)
        #expect(fold.origins["run.context.warnAt"]?.level == .global)
        #expect(fold.origins["run.context.actAt"]?.level == .project)
        #expect(fold.origins["run.context.atAct"]?.level == .project)
        #expect(fold.origins["run.context.size"]?.level == .default)
    }

    @Test func theProjectAutoLevelWinsOverTheGlobal() throws {
        let fold = PrecedenceFold.fold([
            F.defaults,
            try F.level(.global, #"{"auto": {"context": "suggest", "memory": "suggest"}}"#),
            try F.level(.project, #"{"auto": {"context": "off"}}"#),
        ])
        #expect(F.string(fold, "auto.context") == "off")
        #expect(F.string(fold, "auto.memory") == "suggest")
        #expect(F.string(fold, "auto.model") == "off")
        #expect(F.string(fold, "auto.provider") == "rules")
    }

    @Test func aRunLevelSizeReachesTheConfiguration() throws {
        let snapshot = Self.snapshot(project: "run:\n  context:\n    size: \"400000\"")
        let run = try Self.runLevel(#"{"run": {"context": {"size": "500000"}}}"#)
        let config = try L.resolve(snapshot, run: run).config
        #expect(config.run.context?.size == "500000")
        #expect(ContextChecks.tokens(config.run.context?.size ?? "") == 500_000)
        #expect(try L.resolve(snapshot).config.run.context?.size == "400000")
    }
}
