import AviaryKit
import Foundation
import Testing

@testable import AviaryConfig

/// The first version's scope gate (ADR 0006) and the schema number check of spec 13.6.
/// Fixtures live in `tests/fixtures/config/version-gate/`: `refused/<row id>.json` holds one
/// file per row of `VersionGate.rules`, `accepted/` files the gate must pass, and
/// `schema-version/` the schema number cases.
@Suite struct VersionGateTests {
    typealias JSONValue = SchemaFileTests.JSONValue

    static let folder = SchemaFileTests.repositoryRoot.appending(
        path: "tests/fixtures/config/version-gate")

    static let schemaFiles: [String: String] = [
        "Global": "config-global-v1.schema.json",
        "Project": "config-project-v1.schema.json",
        "Agent": "config-agent-v1.schema.json",
        "BaseImage": "config-baseimage-v1.schema.json",
    ]

    static func fixtureNames(_ subfolder: String) -> [String] {
        let url = folder.appending(path: subfolder)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []
        return names.filter { $0.hasSuffix(".json") }.map { String($0.dropLast(5)) }.sorted()
    }

    static func text(_ subfolder: String, _ name: String) throws -> String {
        try String(
            contentsOf: folder.appending(path: "\(subfolder)/\(name).json"), encoding: .utf8)
    }

    static func node(_ subfolder: String, _ name: String) throws -> ConfigNode {
        try NodeBuilder.json(text(subfolder, name), file: "/test/\(subfolder)/\(name).yaml")
    }

    /// The schema problems of a fixture against the schema of its kind; empty when valid.
    static func schemaProblems(_ subfolder: String, _ name: String) throws -> [String] {
        let value = try JSONValue(
            JSONSerialization.jsonObject(with: Data(text(subfolder, name).utf8)))
        guard case .string(let kind)? = value["kind"], let file = schemaFiles[kind] else {
            return ["no known kind"]
        }
        let set = try SchemaFileTests.SchemaSet.load()
        let schema = try #require(set.files[file])
        return set.validate(value, against: schema, file: file, path: name)
    }

    // MARK: The table

    @Test func everyRowIsComplete() {
        var seen: Set<String> = []
        for rule in VersionGate.rules {
            #expect(seen.insert(rule.id).inserted, "duplicate row id \(rule.id)")
            #expect(!rule.kinds.isEmpty, "\(rule.id): no kinds")
            #expect(!rule.pattern.steps.isEmpty, "\(rule.id): empty pattern")
            #expect(!rule.feature.isEmpty && !rule.instead.isEmpty, "\(rule.id): no text")
            #expect(rule.source.contains("spec "), "\(rule.id): no spec section")
        }
    }

    @Test func everyRowHasAFixtureAndEveryFixtureARow() {
        let ids = VersionGate.rules.map(\.id).sorted()
        #expect(Self.fixtureNames("refused") == ids)
    }

    @Test(arguments: VersionGate.rules.map(\.id))
    func refusedFixtureGivesItsRowOnly(id: String) throws {
        let rule = try #require(VersionGate.rules.first { $0.id == id })
        #expect(try Self.schemaProblems("refused", id) == [], "\(id): fixture must pass the schema")
        let root = try Self.node("refused", id)
        let findings = VersionGate.findings(root)
        #expect(findings.map(\.rule.id) == [id])
        let diagnostics = VersionGate.check(root)
        #expect(diagnostics.count == 1)
        guard let diagnostic = diagnostics.first else { return }
        #expect(diagnostic.problem.contains(VersionGate.notAvailable))
        #expect(diagnostic.problem.hasSuffix("(\(rule.feature))"))
        #expect(diagnostic.hint == rule.instead)
        #expect(diagnostic.severity == .error)
        #expect(diagnostic.filePath == "/test/refused/\(id).yaml")
        #expect(rule.pattern.matches(try KeyPath(parsing: diagnostic.keyPath)))
    }

    @Test(arguments: fixtureNames("accepted"))
    func acceptedFixturePasses(name: String) throws {
        #expect(try Self.schemaProblems("accepted", name) == [])
        #expect(VersionGate.check(try Self.node("accepted", name)) == [])
    }

    @Test func theAcceptedFixturesExist() {
        #expect(
            Self.fixtureNames("accepted") == [
                "auto-context-apply", "auto-model-apply", "auto-provider-local-model",
                "context-compact", "context-pause", "global-v1", "project-v1", "tls-passthrough",
            ])
    }

    // MARK: Messages and marks

    @Test func aRefusedValueIsReportedAtTheValueWithItsFix() {
        let b = NodeBuilder.self
        let root = b.mapping([
            b.entry("schema", b.int(1, at: b.mark(1, 9))),
            b.entry("kind", b.string("Project", at: b.mark(2, 7))),
            b.entry(
                "run",
                b.mapping(
                    [
                        b.entry(
                            "filesystem",
                            b.mapping(
                                [
                                    b.entry(
                                        "mode", b.string("direct", at: b.mark(6, 11)),
                                        keyAt: b.mark(6, 5))
                                ], at: b.mark(6, 5)),
                            keyAt: b.mark(5, 3))
                    ], at: b.mark(5, 3)),
                keyAt: b.mark(4, 1)),
        ])
        let diagnostics = VersionGate.check(root)
        #expect(
            diagnostics.map { $0.render(homeDirectory: "/Users/nobody") } == [
                "/test/config.yaml:6:11: error: run.filesystem.mode: \"direct\" is not available"
                    + " in this version (Direct mount)\n  hint: use isolated"
            ])
    }

    @Test func aRefusedSectionIsReportedAtItsKey() {
        let b = NodeBuilder.self
        let root = b.mapping([
            b.entry("schema", b.int(1, at: b.mark(1, 9))),
            b.entry("kind", b.string("Project", at: b.mark(2, 7))),
            b.entry(
                "image",
                b.mapping(
                    [
                        b.entry(
                            "runtimes",
                            b.mapping(
                                [b.entry("node", b.string("22.11.0", at: b.mark(5, 11)))],
                                at: b.mark(5, 5)),
                            keyAt: b.mark(4, 3))
                    ], at: b.mark(4, 3)),
                keyAt: b.mark(3, 1)),
        ])
        let diagnostic = VersionGate.check(root).first
        #expect(diagnostic?.line == 4)
        #expect(diagnostic?.column == 3)
        #expect(diagnostic?.keyPath == "image.runtimes")
        #expect(
            diagnostic?.problem
                == "not available in this version (the typed image section runtimes)")
        #expect(diagnostic?.hint == "install runtimes in image.steps")
    }

    @Test func aWrittenValueOtherThanTheOneAllowedIsNamed() throws {
        let root = try NodeBuilder.json(
            #"{"schema": 1, "kind": "Global", "run": {"guest": {"user": "root"}}}"#)
        #expect(
            VersionGate.check(root).map(\.problem) == [
                "\"root\" is not available in this version (root and declared users)"
            ])
    }

    // MARK: Scope of the rows

    @Test func nothingBelowARefusedNodeIsReported() throws {
        let root = try NodeBuilder.json(
            #"""
            {"schema": 1, "kind": "Project",
             "agents": {"codex": {"run": {"profile": "full-access", "guest": {"user": "root"}}}},
             "run": {"profile": "direct"}}
            """#)
        #expect(
            VersionGate.findings(root).map(\.path.description) == [
                "agents.codex.run", "run.profile",
            ])
    }

    @Test func rowsApplyOnlyToTheirKinds() throws {
        // `image` is not a Global key, and `vm.warm` is not a Project key: the schema pass
        // reports those, not the gate.
        let global = try NodeBuilder.json(
            #"{"schema": 1, "kind": "Global", "image": {"os": "macos"}}"#)
        #expect(VersionGate.check(global) == [])
        let project = try NodeBuilder.json(
            #"{"schema": 1, "kind": "Project", "vm": {"warm": {"linux": 2}}}"#)
        #expect(VersionGate.check(project) == [])
    }

    @Test func anAgentOrBaseImageFileGivesOnlyTheKindRow() throws {
        let root = try NodeBuilder.json(
            #"{"schema": 1, "kind": "Agent", "id": "codex", "run": {"profile": "direct"}}"#)
        #expect(VersionGate.findings(root).map(\.rule.id) == ["kind-agent"])
    }

    @Test func aMissingOrUnknownKindIsLeftToTheSchemaPass() throws {
        let missing = try NodeBuilder.json(#"{"schema": 1, "run": {"profile": "direct"}}"#)
        #expect(VersionGate.check(missing) == [])
        let unknown = try NodeBuilder.json(
            #"{"schema": 1, "kind": "Workspace", "run": {"profile": "direct"}}"#)
        #expect(VersionGate.check(unknown) == [])
    }

    @Test func valuesOfAnotherTypeAreLeftToTheSchemaPass() throws {
        let root = try NodeBuilder.json(
            #"""
            {"schema": 1, "kind": "Global",
             "run": {"guest": {"user": 5}, "network": {"quic": "yes"}},
             "vm": {"warm": {"linux": "one"}}}
            """#)
        #expect(VersionGate.check(root) == [])
    }

    /// Amendment C59: only the bundled agents may be enabled; `droid`, which is in the built-in
    /// tree but has no definition, and an unknown id are refused.
    @Test func onlyTheBundledAgentsMayBeEnabled() throws {
        let root = try NodeBuilder.json(
            #"""
            {"schema": 1, "kind": "Global",
             "agents": {"claude-code": {"enabled": true}, "codex": {"enabled": true},
                        "droid": {"enabled": true}, "my-agent": {"enabled": true}}}
            """#)
        #expect(
            VersionGate.findings(root).map(\.path.description) == [
                "agents.droid.enabled", "agents.my-agent.enabled",
            ])
    }

    /// The gate takes the list of bundled ids from outside; a list without `codex` refuses it.
    @Test func theAgentRowFollowsTheListPassedIn() throws {
        let rule = VersionGate.agentEnabled(bundledAgents: ["claude-code"])
        #expect(rule.pattern.matches(try KeyPath(parsing: "agents.codex.enabled")))
        #expect(!rule.pattern.matches(try KeyPath(parsing: "agents.claude-code.enabled")))
        let both = VersionGate.agentEnabled(bundledAgents: V1Defaults.bundledAgentIDs)
        #expect(!both.pattern.matches(try KeyPath(parsing: "agents.codex.enabled")))
        #expect(both.pattern.matches(try KeyPath(parsing: "agents.droid.enabled")))
        #expect(both.source.contains("C59"))
    }

    /// The bundled list is the definitions the app ships.
    @Test func theBundledListMatchesTheDefinitionFiles() throws {
        let folder = SchemaFileTests.repositoryRoot.appending(path: "apps/Aviary/Resources/agents")
        let ids = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            .filter { $0.hasSuffix(".json") }.map { String($0.dropLast(5)) }.sorted()
        #expect(ids == V1Defaults.bundledAgentIDs.sorted())
    }

    @Test func theSpecificationExamplesAskForDeferredFeatures() throws {
        let examples = SchemaFileTests.repositoryRoot.appending(
            path: "tests/fixtures/config/examples")
        func ids(_ name: String) throws -> [String] {
            let text = try String(
                contentsOf: examples.appending(path: "\(name).json"), encoding: .utf8)
            return VersionGate.findings(try NodeBuilder.json(text)).map(\.rule.id)
        }
        // The Global example of 13.5 writes one warm Linux VM.
        #expect(try ids("global-config") == ["warm-linux"])
        #expect(try ids("agent-codex") == ["kind-agent"])
        #expect(try ids("baseimage-company-base") == ["kind-baseimage"])
    }

    // MARK: Pattern text

    @Test func patternsReadPlaceholdersExclusionsAndIndexes() throws {
        let pattern = GateKeyPattern("agents.<id other than claude-code, droid>.list[*][*].x")
        #expect(
            pattern.steps == [
                .key("agents"), .anyKey(except: ["claude-code", "droid"]), .key("list"),
                .anyIndex, .anyIndex, .key("x"),
            ])
        #expect(pattern.matches(try KeyPath(parsing: "agents.codex.list[0][3].x")))
        #expect(!pattern.matches(try KeyPath(parsing: "agents.droid.list[0][3].x")))
        #expect(!pattern.matches(try KeyPath(parsing: "agents.codex.list[0].x")))
        #expect(
            GateKeyPattern("agents.<id>.run").steps == [
                .key("agents"), .anyKey(except: []), .key("run"),
            ])
    }

    // MARK: Schema number

    @Test func aNewerSchemaIsRefused() throws {
        let diagnostic = try #require(
            SchemaVersionGate.check(try Self.node("schema-version", "newer")))
        #expect(diagnostic.keyPath == "schema")
        #expect(
            diagnostic.problem
                == "This file was written by a newer Aviary (schema 2; this version reads schema 1)"
        )
        #expect(diagnostic.hint == "update Aviary, or use a file written for schema 1")
    }

    @Test func anOlderSchemaIsRefusedWithoutMigration() throws {
        let diagnostic = try #require(
            SchemaVersionGate.check(try Self.node("schema-version", "older")))
        #expect(diagnostic.keyPath == "schema")
        #expect(
            diagnostic.problem
                == "schema 0 is older than 1, and migrations are not available in this version")
        #expect(diagnostic.hint == "rewrite the file for schema 1")
    }

    @Test func theCurrentSchemaPasses() throws {
        #expect(SchemaVersionGate.check(try Self.node("schema-version", "current")) == nil)
        #expect(Self.fixtureNames("schema-version") == ["current", "newer", "older"])
    }

    @Test func aMissingOrMistypedSchemaIsLeftToTheSchemaPass() throws {
        #expect(SchemaVersionGate.check(try NodeBuilder.json(#"{"kind": "Global"}"#)) == nil)
        #expect(
            SchemaVersionGate.check(try NodeBuilder.json(#"{"schema": "2", "kind": "Global"}"#))
                == nil)
        #expect(
            SchemaVersionGate.check(try NodeBuilder.json(#"{"schema": -1, "kind": "Global"}"#))
                == nil)
    }

    // MARK: Whole numbers written with a fraction

    /// The root of a fixture of `integral-float/`, read by the YAML pass, so `2.0` is a number
    /// node as in a real file.
    static func integralFloat(_ name: String) throws -> ConfigNode {
        let url = folder.appending(path: "integral-float/\(name).json")
        let outcome = YAMLPass.run(try Data(contentsOf: url), fileURL: url)
        return try #require(outcome.document?.root, "\(name): \(outcome.diagnostics)")
    }

    /// The schema pass reads `2.0` as the integer 2, so both gates must read it the same way
    /// (review finding H1).
    @Test func aWholeNumberWithAFractionIsReadAsItsInteger() throws {
        #expect(Self.fixtureNames("integral-float").count == 5)
        let newer = try Self.integralFloat("schema-newer")
        #expect(newer["schema"]?.value == .float(2))
        #expect(
            SchemaVersionGate.check(newer)?.problem
                == "This file was written by a newer Aviary (schema 2; this version reads schema 1)"
        )
        #expect(
            SchemaVersionGate.check(try Self.integralFloat("schema-older"))?.problem
                == "schema 0 is older than 1, and migrations are not available in this version")
        for (name, id) in [
            ("warm-linux", "warm-linux"), ("concurrent-builds", "concurrent-builds"),
            ("registry-cooldown", "registry-cooldown"),
        ] {
            let root = try Self.integralFloat(name)
            #expect(VersionGate.findings(root).map(\.rule.id) == [id], "\(name)")
        }
        let warm = VersionGate.check(try Self.integralFloat("warm-linux"))
        #expect(warm.map(\.problem) == ["1 is not available in this version (warm VMs)"])
        // An exponent is a number too; a current schema written as 1.0 passes.
        let root = { (text: String) throws -> ConfigNode in
            try #require(
                YAMLPass.run(Data(text.utf8), fileURL: URL(fileURLWithPath: "/t/c.yaml")).document
            ).root
        }
        #expect(SchemaVersionGate.check(try root("schema: 2e0\nkind: Global\n")) != nil)
        #expect(SchemaVersionGate.check(try root("schema: 1.0\nkind: Global\n")) == nil)
        #expect(
            VersionGate.check(try root("kind: Global\nvm:\n  warm:\n    linux: 0.0\n")).isEmpty)
        #expect(VersionGate.check(try root("kind: Global\nvm:\n  warm:\n    linux: 0.5\n")).isEmpty)
    }

    @Test func theSchemaNumberIsReportedAtItsValue() {
        let b = NodeBuilder.self
        let root = b.mapping([
            b.entry("schema", b.int(3, at: b.mark(1, 9)), keyAt: b.mark(1, 1)),
            b.entry("kind", b.string("Global", at: b.mark(2, 7))),
        ])
        let diagnostic = SchemaVersionGate.check(root)
        #expect(diagnostic?.line == 1)
        #expect(diagnostic?.column == 9)
    }
}
