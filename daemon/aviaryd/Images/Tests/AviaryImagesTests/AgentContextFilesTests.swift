import AviaryKit
import Foundation
import Testing

@testable import AviaryImages

// `context.files`, the `managedSettings` path and the hook set files.

@Suite struct AgentContextFilesTests {
    private static func json(context: String) -> String {
        """
        {"id": "a", "name": "A", "command": "a",
         "install": {"script": "install-a ${version}", "version": "1.2.3", "verify": "a --version"},
         "context": \(context)}
        """
    }

    private static func files(_ entries: String) -> String {
        json(context: #"{"files": \#(entries)}"#)
    }

    private func decode(_ json: String) throws -> AgentDefinition {
        try AgentDefinition.decode(Data(json.utf8))
    }

    private func expectRefused(_ json: String, mentioning text: String) {
        do {
            _ = try decode(json)
            Issue.record("decoded, but it should be refused: \(json)")
        } catch let error as AviaryError {
            #expect(error.message.contains(text), "message: \(error.message)")
        } catch {
            Issue.record("unexpected error \(error)")
        }
    }

    private static func entry(
        id: String = "x", title: String = "X", base: String = "home", path: String = "a/b",
        extra: String = ""
    ) -> String {
        #"{"id": "\#(id)", "title": "\#(title)", "base": "\#(base)", "path": "\#(path)"\#(extra)}"#
    }

    @Test func aFileEntryDecodesWithFolderFalseByDefault() throws {
        let definition = try decode(
            Self.files(
                "[\(Self.entry()), \(Self.entry(id: "y", base: "workspace", extra: #", "folder": true"#))]"
            ))
        let files = try #require(definition.context?.files)
        #expect(
            files == [
                AgentContextFile(id: "x", title: "X", base: .home, path: "a/b"),
                AgentContextFile(id: "y", title: "X", base: .workspace, path: "a/b", folder: true),
            ])
    }

    @Test func noFilesKeyMeansNoFiles() throws {
        #expect(try decode(Self.json(context: "{}")).context?.files == [])
    }

    @Test func eachRuleOfAnEntryIsEnforced() {
        for id in ["", "A", "a_b", "a b", String(repeating: "a", count: 33)] {
            expectRefused(Self.files("[\(Self.entry(id: id))]"), mentioning: ".id")
        }
        expectRefused(Self.files("[\(Self.entry()), \(Self.entry())]"), mentioning: "repeats")
        expectRefused(Self.files("[\(Self.entry(title: ""))]"), mentioning: ".title")
        expectRefused(
            Self.files("[\(Self.entry(title: String(repeating: "t", count: 65)))]"),
            mentioning: ".title")
        expectRefused(Self.files("[\(Self.entry(base: "root"))]"), mentioning: ".base")
        for path in ["", "/a", "a/", "a//b", "./a", "a/./b", "../a", "a/../b", "a\\u0000b"] {
            expectRefused(Self.files("[\(Self.entry(path: path))]"), mentioning: ".path")
        }
        expectRefused(
            Self.files("[\(Self.entry(path: String(repeating: "a", count: 513)))]"),
            mentioning: ".path")
        expectRefused(
            Self.files("[\(Self.entry(extra: #", "folder": 1"#))]"), mentioning: ".folder")
        expectRefused(Self.files("[\(Self.entry(extra: #", "mode": "x""#))]"), mentioning: "mode")
        expectRefused(Self.files("[1]"), mentioning: "\"context.files[0]\" must be")
        expectRefused(Self.files("{}"), mentioning: "context.files")
    }

    @Test func atMostSixteenEntries() throws {
        let many = (0..<17).map { Self.entry(id: "f\($0)") }
        expectRefused(Self.files("[\(many.joined(separator: ","))]"), mentioning: "context.files")
        let sixteen = (0..<16).map { Self.entry(id: "f\($0)") }
        #expect(
            try decode(Self.files("[\(sixteen.joined(separator: ","))]")).context?.files.count == 16
        )
    }

    @Test func aPathOf512BytesPasses() throws {
        let path = String(repeating: "a", count: 512)
        #expect(try decode(Self.files("[\(Self.entry(path: path))]")).context?.files.count == 1)
    }

    /// Security negative test: the wire's clean-path rule, and only below
    /// `/etc/<agent id>/` (the agent here is `a`).
    @Test func managedSettingsIsAJSONFileUnderEtc() throws {
        for path in ["/etc/a/x.json", "/etc/a/managed-settings.d/50-aviary-run.json"] {
            let text = Self.json(context: #"{"managedSettings": "\#(path)"}"#)
            #expect(try decode(text).context?.managedSettings == path)
        }
        for path in [
            "/usr/x.json", "/etc/x.txt", "/etcx/y.json", "/etc/x.json/", "/etc/../x.json",
            "/etc/x.json", "/etc//a/x.json", "/etc/a//x.json", "/etc/./a/x.json", "/etc/a/./x.json",
            "/etc/a/../a/x.json", "/etc/sudoers.d/x.json", "/etc/ab/x.json",
            "/etc/claude-code/x.json", "etc/a/x.json", "/etc/a/x.json/",
        ] {
            expectRefused(
                Self.json(context: #"{"managedSettings": "\#(path)"}"#),
                mentioning: "managedSettings")
        }
    }

    @Test func theBundledDefinitionNamesTheFilesAndTheHookSet() throws {
        let context = try #require(
            try AgentDefinition.load(contentsOf: AgentDefinitionTests.bundledURL).context)
        #expect(context.hookSets == ["aviary-context"])
        #expect(
            context.managedSettings == "/etc/claude-code/managed-settings.d/50-aviary-run.json")
        #expect(
            context.files.map(\.id) == [
                "user-memory", "project-memory", "project-memory-local", "auto-memory",
                "project-mcp", "user-settings", "project-settings", "user-skills",
                "project-skills",
            ])
        #expect(
            context.files.filter(\.folder).map(\.id) == [
                "auto-memory", "user-skills", "project-skills",
            ])
        #expect(context.files[0].base == .home && context.files[0].path == ".claude/CLAUDE.md")
        #expect(context.files[1].base == .workspace && context.files[1].path == "CLAUDE.md")
    }

    // MARK: hookSetSettings

    private func resources(_ root: URL) -> BaseImageResources {
        BaseImageResources(
            imageBuilder: root.appendingPathComponent("Helpers/b"),
            guestBinary: root.appendingPathComponent("Resources/guest/g"),
            guestUnit: root.appendingPathComponent("Resources/guest/u"),
            cloudInitTemplates: root.appendingPathComponent("Resources/cloud-init"),
            agents: root.appendingPathComponent("Resources/agents"))
    }

    private func temporary(_ body: (URL, BaseImageResources) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("hookset-\(UUID().uuidString)")
        let folder = root.appendingPathComponent("Resources/hook-sets/a")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try body(folder, resources(root))
    }

    @Test func aHookSetIsReadAsItIs() throws {
        try temporary { folder, resources in
            let text = Data(#"{"hooks":{}}"#.utf8)
            try text.write(to: folder.appendingPathComponent("s.json"))
            #expect(try resources.hookSetSettings(agent: "a", set: "s") == text)
        }
    }

    @Test func aMissingOversizedOrWrongShapedFileIsRefused() throws {
        try temporary { folder, resources in
            #expect(throws: AviaryError.self) {
                try resources.hookSetSettings(agent: "a", set: "s")
            }
            try Data("[]".utf8).write(to: folder.appendingPathComponent("list.json"))
            #expect(throws: AviaryError.self) {
                try resources.hookSetSettings(agent: "a", set: "list")
            }
            try Data("nope".utf8).write(to: folder.appendingPathComponent("bad.json"))
            #expect(throws: AviaryError.self) {
                try resources.hookSetSettings(agent: "a", set: "bad")
            }
            let big =
                Data(#"{"k":""#.utf8) + Data(repeating: 0x61, count: 16 * 1024) + Data(#""}"#.utf8)
            try big.write(to: folder.appendingPathComponent("big.json"))
            #expect(throws: AviaryError.self) {
                try resources.hookSetSettings(agent: "a", set: "big")
            }
        }
    }

    /// Security negative test: a readable hook set lies where each name
    /// would resolve, so only the refusal of the name makes the call throw.
    @Test func aNameThatLeavesTheFolderIsRefused() throws {
        try temporary { folder, resources in
            let hookSets = folder.deletingLastPathComponent()
            let object = Data(#"{"hooks":{}}"#.utf8)
            // ("..", "x") reads Resources/x.json; (".", "x") reads hook-sets/x.json.
            try object.write(
                to: hookSets.deletingLastPathComponent().appendingPathComponent("x.json"))
            try object.write(to: hookSets.appendingPathComponent("x.json"))
            try object.write(to: folder.appendingPathComponent("..x.json"))
            try object.write(to: folder.appendingPathComponent(".x.json"))
            for (agent, set) in [
                ("..", "x"), (".", "x"), ("a", "..x"), ("a", ".x"), ("a", "../x"), ("a/b", "x"),
                ("", "x"), ("a", ""), ("-a", "x"),
            ] {
                #expect(throws: AviaryError.self) {
                    try resources.hookSetSettings(agent: agent, set: set)
                }
            }
        }
    }

    @Test func theBundledHookSetIsExactlyTheCapOutputCapEffortAndReadGateHooks() throws {
        let root = AgentDefinitionTests.bundledURL
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("hook-sets", isDirectory: true)
        let resources = BaseImageResources(
            imageBuilder: root, guestBinary: root.appendingPathComponent("g/g"),
            guestUnit: root, cloudInitTemplates: root, agents: root, hookSets: root)
        let data = try resources.hookSetSettings(agent: "claude-code", set: "aviary-context")
        let expected = Data(
            #"{"hooks":{"PostToolUse":[{"matcher":"*","hooks":[{"type":"command","command":"/usr/local/libexec/aviary-guest hook cap-output","timeout":10}]}],"PreToolUse":[{"matcher":"Agent","hooks":[{"type":"command","command":"/usr/local/libexec/aviary-guest hook cap-effort","timeout":10}]},{"matcher":"Read","hooks":[{"type":"command","command":"/usr/local/libexec/aviary-guest hook read-gate","timeout":10}]}]}}"#
                .utf8)
        let a = try JSONSerialization.jsonObject(with: data) as? NSDictionary
        let b = try JSONSerialization.jsonObject(with: expected) as? NSDictionary
        #expect(a == b)
    }
}
