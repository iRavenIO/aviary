import AviaryKit
import Foundation
import Testing

@testable import AviaryConfig

/// Pass 2 of spec 13.7 (plan task 10, test CF-3, schema part). Fixtures in
/// `tests/fixtures/config/schema/` are block YAML read by `MeaningFixtureYAML`, so they carry
/// real lines and columns; each ends with `# expect: line:column keyPath` lines (`-` for the
/// root) naming every error it must produce, or `# expect: none`.
@Suite struct SchemaPassTests {
    static let repositoryRoot = MeaningPassTests.repositoryRoot
    static let fixtureFolder = repositoryRoot.appendingPathComponent(
        "tests/fixtures/config/schema")

    static let fixtures = [
        "agent-definition", "baseimage-deep-ref", "enum-miss", "level", "map-keys",
        "missing-required", "out-of-range", "pattern", "unknown-key", "valid-global",
        "wrong-type",
    ]

    struct Expected: Hashable, CustomStringConvertible {
        let line: Int
        let column: Int
        let keyPath: String

        var description: String { "\(line):\(column) \(keyPath.isEmpty ? "-" : keyPath)" }
    }

    static func expectations(in text: String) throws -> Set<Expected> {
        var out: Set<Expected> = []
        var sawNone = false
        for line in text.split(separator: "\n") where line.hasPrefix("# expect: ") {
            let words = line.dropFirst("# expect: ".count).split(separator: " ").map(String.init)
            if words == ["none"] {
                sawNone = true
                continue
            }
            try #require(words.count == 2, "bad expect line: \(line)")
            let position = words[0].split(separator: ":").compactMap { Int($0) }
            try #require(position.count == 2)
            out.insert(
                Expected(
                    line: position[0], column: position[1],
                    keyPath: words[1] == "-" ? "" : words[1]))
        }
        try #require(sawNone != !out.isEmpty, "a fixture needs expect lines or expect: none")
        return out
    }

    static func load(_ name: String) throws -> (ConfigDocument, String) {
        let url = fixtureFolder.appendingPathComponent(name + ".yaml")
        let data = try Data(contentsOf: url)
        let text = try #require(String(data: data, encoding: .utf8))
        var reader = MeaningFixtureYAML(text: text, file: url.path)
        let root = try reader.parse()
        return (ConfigDocument(fileURL: url, root: root, rawText: data), text)
    }

    /// A document from a JSON text, with the synthetic marks of `NodeBuilder.json`.
    static func json(_ text: String) throws -> ConfigDocument {
        ConfigDocument(
            fileURL: URL(fileURLWithPath: NodeBuilder.defaultFile),
            root: try NodeBuilder.json(text), rawText: Data(text.utf8))
    }

    @Test func everyFixtureIsListed() throws {
        let names = try FileManager.default.contentsOfDirectory(atPath: Self.fixtureFolder.path)
            .filter { $0.hasSuffix(".yaml") }.map { String($0.dropLast(5)) }
        #expect(Set(names) == Set(Self.fixtures))
    }

    /// Every error names the file, line, column and key path, and carries a hint.
    @Test(arguments: fixtures) func fixture(_ name: String) throws {
        let (document, text) = try Self.load(name)
        let expected = try Self.expectations(in: text)
        let diagnostics = SchemaPass.check(document)
        let got = Set(
            diagnostics.map { Expected(line: $0.line, column: $0.column, keyPath: $0.keyPath) })
        #expect(got == expected, "\(name): \(diagnostics.map { $0.render() })")
        #expect(diagnostics.count == got.count, "\(name): duplicate findings")
        for diagnostic in diagnostics {
            #expect(diagnostic.filePath == document.fileURL.path)
            #expect(diagnostic.severity == .error)
            #expect(!diagnostic.problem.isEmpty)
            #expect(!(diagnostic.hint ?? "").isEmpty, "\(name): \(diagnostic.render())")
        }
        let ordered = diagnostics.map { [$0.line, $0.column] }
        #expect(ordered == ordered.sorted { $0.lexicographicallyPrecedes($1) })
    }

    /// The four cases CF-3 names, with their full text.
    @Test func cf3MessagesRenderInFull() throws {
        func rendered(_ name: String) throws -> [String] {
            let (document, _) = try Self.load(name)
            let prefix = document.fileURL.path
            return SchemaPass.check(document).map {
                $0.render(homeDirectory: "/nowhere").replacingOccurrences(of: prefix, with: "F")
            }
        }
        #expect(
            try rendered("unknown-key") == [
                "F:5:5: error: run.network.mdoe: unknown key `mdoe`; did you mean `mode`\n"
                    + "  hint: rename it to `mode`, or remove it",
                "F:6:3: error: run.colour: unknown key `colour`\n"
                    + "  hint: remove it; the keys allowed here are agent, changes, context, env, "
                    + "filesystem, guest, image, network, ports, profile, security, vm",
            ])
        #expect(
            try rendered("wrong-type").first
                == "F:5:11: error: run.network.quic: must be a boolean, not a string\n"
                + "  hint: write true or false")
        #expect(
            try rendered("out-of-range").prefix(2) == [
                "F:4:24: error: vm.memoryBudgetPercent: 95 is more than the maximum 90\n"
                    + "  hint: use a value from 25 to 90",
                "F:10:15: error: run.network.allow[0].port: 70000 is more than the maximum "
                    + "65535\n  hint: use a value from 1 to 65535",
            ])
        let enumMiss = try rendered("enum-miss")
        #expect(
            enumMiss.last
                == "F:10:11: error: run.network.mode: \"deny\" is not one of allowlist, open, "
                + "blocked, agent-mcp\n"
                + "  hint: deny-by-default is \"allowlist\"")
        #expect(
            enumMiss.first
                == "F:8:12: error: run.profile: \"strickt\" is not one of strict, open-network, "
                + "direct, full-access\n  hint: use strict or open-network")
    }

    @Test func otherMessages() throws {
        func problems(_ name: String) throws -> [String: String] {
            let (document, _) = try Self.load(name)
            var out: [String: String] = [:]
            for d in SchemaPass.check(document) { out[d.keyPath] = d.problem }
            return out
        }
        let missing = try problems("missing-required")
        #expect(missing[""] == "missing required key `schema`")
        #expect(missing["project"] == "missing required key `id`")
        #expect(missing["run.network.allow[0]"] == "missing required key `host`")
        let pattern = try problems("pattern")
        #expect(
            pattern["image.tools[0].sha256"]
                == "\"abc123\" does not match the pattern ^[0-9A-Fa-f]{64}$")
        let level = try problems("level")
        #expect(level["run.env"] == "cannot be set in the Global file")
        let (levelDocument, _) = try Self.load("level")
        let levelFinding = SchemaPass.check(levelDocument).first { $0.keyPath == "run.env" }
        #expect(
            levelFinding?.hint == "set it in an Agent file, in a Project file or for a single run")
        #expect(levelFinding?.keyPathRole == .subject)
        #expect(
            try problems("map-keys")["agents.Codex"]
                == "key `Codex` does not match the pattern ^[a-z][a-z0-9-]*$")
    }

    /// The level check follows the file's level: a key the Agent level may set is refused in
    /// the Global file and accepted in an Agent file and in a Project file's agent block.
    @Test func levelFollowsTheKind() throws {
        let agent = try Self.json(
            #"{"schema": 1, "kind": "Agent", "id": "codex", "run": {"env": {"A": "1"}}}"#)
        #expect(SchemaPass.check(agent).isEmpty)
        let project = try Self.json(
            #"""
            {"schema": 1, "kind": "Project",
             "project": {"id": "api-3f9a2c", "name": "api", "path": "/p/api"},
             "agents": {"codex": {"run": {"network": {"disable": ["x"]}}}},
             "run": {"network": {"recordBodies": false}}}
            """#)
        #expect(SchemaPass.check(project).isEmpty)
        let agentRefused = try Self.json(
            #"{"schema": 1, "kind": "Agent", "id": "codex", "run": {"vm": {"profile": "large"}, "network": {"recordBodies": false}}}"#
        )
        #expect(
            SchemaPass.check(agentRefused).map(\.keyPath) == ["run.network.recordBodies"])
    }

    @Test func kindSelection() throws {
        let noKind = try Self.json(#"{"schema": 1}"#)
        #expect(SchemaPass.check(noKind).map(\.problem) == ["missing required key `kind`"])
        let badKind = try Self.json(#"{"schema": 1, "kind": "Workspace"}"#)
        #expect(
            SchemaPass.check(badKind).map(\.problem) == [
                "\"Workspace\" is not one of Agent, BaseImage, Global, Project"
            ])
        let notMapping = try Self.json(#"["a"]"#)
        #expect(
            SchemaPass.check(notMapping).first?.problem
                == "the file must be a mapping, not a sequence")
        let global = try Self.json(#"{"schema": 1, "kind": "Global"}"#)
        #expect(SchemaPass.check(global).isEmpty)
        let found = SchemaPass.check(global, expectedKind: .project)
        #expect(
            found.contains {
                $0.keyPath == "kind" && $0.problem == "must be \"Project\", not \"Global\""
            })
        #expect(found.contains { $0.problem == "missing required key `project`" })
    }

    /// Draft 2020-12: a number whose fraction is zero is an integer; any other is not.
    @Test func integralNumbersAreIntegers() throws {
        let whole = try Self.json(#"{"schema": 1, "kind": "Global", "run": {"vm": {"cpus": 4.0}}}"#)
        #expect(SchemaPass.check(whole).isEmpty)
        let fraction = try Self.json(
            #"{"schema": 1, "kind": "Global", "run": {"vm": {"cpus": 4.5}}}"#)
        #expect(SchemaPass.check(fraction).map(\.problem) == ["must be an integer, not a number"])
    }

    /// `schema` has a maximum of 1 in the Global and Project schemas, a second guard behind the
    /// schema number gate (finding H1).
    @Test func schemaAboveOneIsRefused() throws {
        for value in ["2", "2.0"] {
            let global = try Self.json(#"{"schema": \#(value), "kind": "Global"}"#)
            #expect(
                SchemaPass.check(global).map(\.problem) == ["2 is more than the maximum 1"],
                "\(value)")
        }
        let project = try Self.json(
            #"""
            {"schema": 3, "kind": "Project",
             "project": {"id": "api-3f9a2c", "name": "api", "path": "/p/api"}}
            """#)
        #expect(SchemaPass.check(project).map(\.keyPath) == ["schema"])
    }

    /// A pattern written `^...$` must match the whole value: ICU's `$` also matches before a
    /// final line break, so a value with one used to pass (finding H2).
    @Test func anchoredPatternsMatchTheWholeValue() throws {
        let project = try Self.json(
            #"""
            {"schema": 1, "kind": "Project",
             "project": {"id": "api-3f9a2c\n", "name": "my api", "path": "/p/api"},
             "run": {"network": {
               "allowPrivate": ["0.0.0.0/0\n", "10.0.0.0/8\r", "10.1.0.0/16"],
               "allow": [{"id": "gh\n", "host": "example.com\n"}]}}}
            """#)
        let found = SchemaPass.check(project)
        #expect(
            Set(found.map(\.keyPath)) == [
                "project.id", "run.network.allowPrivate[0]", "run.network.allowPrivate[1]",
                "run.network.allow[0].id", "run.network.allow[0].host",
            ], "\(found.map { $0.render() })")
        #expect(found.allSatisfy { $0.problem.contains("does not match the pattern") })
        // A pattern without both anchors stays a search: `\S` asks for one non-blank character.
        let names = try Self.json(
            #"""
            {"schema": 1, "kind": "Project",
             "project": {"id": "api-3f9a2c", "name": " my api\n", "path": "/p/api"}}
            """#)
        #expect(SchemaPass.check(names).isEmpty)
        let blank = try Self.json(
            #"""
            {"schema": 1, "kind": "Project",
             "project": {"id": "api-3f9a2c", "name": " \n", "path": "/p/api"}}
            """#)
        #expect(SchemaPass.check(blank).map(\.keyPath) == ["project.name"])
        #expect(SchemaCheckContext.isAnchored("^a$"))
        #expect(!SchemaCheckContext.isAnchored("\\S"))
        #expect(!SchemaCheckContext.isAnchored("^a\\$"))
        #expect(SchemaCheckContext.isAnchored("^a\\\\$"))
    }

    @Test func validateThrowsEveryFinding() throws {
        let (document, _) = try Self.load("pattern")
        do {
            try SchemaPass.validate(document)
            Issue.record("validate did not throw")
        } catch let error as AviaryError {
            #expect(error.code == .configInvalid)
            #expect(error.diagnostics.count == 4)
        }
        let (valid, _) = try Self.load("valid-global")
        try SchemaPass.validate(valid)
    }

    /// The six examples of 13.5 pass, except the two sha256 placeholders 13.5 writes on purpose
    /// (the same known problems `SchemaKindTests` expects).
    @Test(arguments: SchemaKindTests.examples) func example(_ name: String) throws {
        let url = Self.repositoryRoot.appendingPathComponent(
            "tests/fixtures/config/examples/\(name)")
        let text = try String(contentsOf: url, encoding: .utf8)
        let diagnostics = SchemaPass.check(try Self.json(text))
        let expected = SchemaKindTests.knownExampleProblems[name] ?? []
        #expect(
            diagnostics.map(\.keyPath) == expected, "\(name): \(diagnostics.map { $0.render() })")
        for diagnostic in diagnostics {
            #expect(diagnostic.problem.contains("does not match the pattern ^[0-9A-Fa-f]{64}$"))
            #expect(diagnostic.hint == "write the SHA-256 as 64 hexadecimal characters")
        }
    }

    @Test func editDistance() {
        #expect(SchemaFinding.editDistance("mdoe", "mode") == 2)
        #expect(SchemaFinding.editDistance("", "abc") == 3)
        #expect(SchemaFinding.editDistance("kitten", "sitting") == 3)
        #expect(SchemaFinding.closest(to: "mdoe", among: ["allow", "mode"]) == "mode")
        #expect(SchemaFinding.closest(to: "colour", among: ["mode", "env"]) == nil)
    }
}
