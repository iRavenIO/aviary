import AviaryKit
import Foundation
import Testing

@testable import AviaryImages

@Suite struct AgentDefinitionTests {
    /// The definition that ships in the app.
    static let bundledURL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // AviaryImagesTests
        .deletingLastPathComponent()  // Tests
        .deletingLastPathComponent()  // Images
        .deletingLastPathComponent()  // aviaryd
        .deletingLastPathComponent()  // daemon
        .deletingLastPathComponent()  // repository root
        .appendingPathComponent("apps/Aviary/Resources/agents/claude-code.json")

    static let minimal = """
        {"id": "a", "name": "A", "command": "a",
         "install": {"script": "install-a ${version}", "version": "1.2.3", "verify": "a --version"}}
        """

    private func decode(_ json: String) throws -> AgentDefinition {
        try AgentDefinition.decode(Data(json.utf8))
    }

    private func expectInvalid(_ json: String, mentioning text: String) {
        do {
            _ = try decode(json)
            Issue.record("decoded, but it should be refused")
        } catch let error as AviaryError {
            #expect(error.code == .internal)
            #expect(error.message.contains(text), "message: \(error.message)")
        } catch {
            Issue.record("unexpected error \(error)")
        }
    }

    /// Next version plan, B2: `guidePath` is absolute or `~/`, within the bounds.
    @Test func guidePathIsCheckedAndBounded() throws {
        func with(_ path: String) -> String {
            Self.minimal.replacingOccurrences(
                of: "{\"id\"", with: "{\"guidePath\": \"\(path)\", \"id\"")
        }
        #expect(try decode(Self.minimal).guidePath == nil)
        #expect(
            try decode(with("/etc/claude-code/CLAUDE.md")).guidePath == "/etc/claude-code/CLAUDE.md"
        )
        #expect(try decode(with("~/.codex/AGENTS.md")).guidePath == "~/.codex/AGENTS.md")
        let long = "/" + String(repeating: "a", count: 255)
        for bad in [
            "", "~/", "~", "/", "relative/x", "/etc/../x", "~/../x", "/a/..", "~//x", "/a/", long,
        ] {
            expectInvalid(with(bad), mentioning: "guidePath")
        }
        let edge = "/" + String(repeating: "a", count: 254)
        #expect(try decode(with(edge)).guidePath == edge)
        expectInvalid(
            Self.minimal.replacingOccurrences(of: "{\"id\"", with: "{\"guidePath\": 3, \"id\""),
            mentioning: "guidePath")
    }

    @Test func bundledDefinitionsNameTheirGuidePath() throws {
        let agents = Self.bundledURL.deletingLastPathComponent()
        let claude = try AgentDefinition.load(contentsOf: Self.bundledURL)
        let codex = try AgentDefinition.load(
            contentsOf: agents.appendingPathComponent("codex.json"))
        #expect(claude.guidePath == "/etc/claude-code/CLAUDE.md")
        #expect(codex.guidePath == "~/.codex/AGENTS.md")
    }

    @Test func bundledClaudeCodeDecodes() throws {
        let definition = try AgentDefinition.load(contentsOf: Self.bundledURL)
        #expect(definition.id == "claude-code")
        #expect(definition.name == "Claude Code")
        #expect(definition.command == "claude")
        #expect(definition.install.verify == "claude --version")
    }

    /// The script is the one the seed writes (`seed.ClaudeInstallScript` in the image builder),
    /// which installs the pinned native binary (B20).
    @Test func bundledClaudeCodeCallsTheSeedInstallScript() throws {
        let definition = try AgentDefinition.load(contentsOf: Self.bundledURL)
        let script = definition.install.script
        #expect(!script.contains("npm"))
        #expect(script == "/usr/local/libexec/aviary-install-claude-code ${version}")
        let raw = try String(contentsOf: Self.bundledURL, encoding: .utf8)
        #expect(!raw.contains("npm install"))
    }

    @Test func bundledVersionIsPinnedOrThePlaceholder() throws {
        let install = try AgentDefinition.load(contentsOf: Self.bundledURL).install
        if install.version == AgentDefinition.Install.unpinnedVersion {
            #expect(!install.isPinned)
            #expect(throws: AviaryError.self) { try install.resolvedScript() }
        } else {
            #expect(install.isPinned, "version \(install.version) is neither pinned nor <pinned>")
        }
    }

    @Test func bundledDefinitionKeepsTheTopLevelKeysOfSpec12_1() throws {
        let data = try Data(contentsOf: Self.bundledURL)
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let spec: Set<String> = [
            "id", "name", "command", "color", "install", "launch", "guests", "credentials",
            "rules", "decoder", "hooks", "turnEnd", "configFiles", "importFromHost", "persist",
            // Amendment C45: the context block of docs/plans/context-plan.md section 4.
            "context",
            // Amendment C83: where the agent guide is written.
            "guidePath",
        ]
        #expect(Set(object.keys) == spec)
    }

    @Test func minimalDefinitionDecodes() throws {
        let definition = try decode(Self.minimal)
        #expect(
            definition
                == AgentDefinition(
                    id: "a", name: "A", command: "a",
                    install: .init(
                        script: "install-a ${version}", version: "1.2.3", verify: "a --version")))
    }

    private func withLaunch(_ launch: String) -> String {
        Self.minimal.replacingOccurrences(
            of: "\"id\": \"a\"", with: "\"id\": \"a\", \"launch\": \(launch)")
    }

    @Test func absentLaunchMeansTheCommand() throws {
        let definition = try decode(Self.minimal)
        #expect(definition.launch == nil)
        #expect(definition.launchArgv == ["a"])
    }

    @Test func launchObjectDecodes() throws {
        let definition = try decode(
            withLaunch(
                #"{"argv": ["/bin/bash", "-l"], "skipPermissionsArgs": ["--yes"], "#
                    + #""rootEnv": {"IS_SANDBOX": "1"}}"#))
        #expect(definition.launchArgv == ["/bin/bash", "-l"])
        #expect(definition.launch?.skipPermissionsArgs == ["--yes"])
        #expect(definition.launch?.rootEnv == ["IS_SANDBOX": "1"])
    }

    @Test func badLaunchIsRefused() {
        expectInvalid(withLaunch(#"{"argv": ["a"], "extra": 1}"#), mentioning: "launch.extra")
        expectInvalid(withLaunch(#"{"argv": []}"#), mentioning: "launch.argv")
        expectInvalid(withLaunch(#"{"argv": [""]}"#), mentioning: "launch.argv")
        expectInvalid(withLaunch(#"{"argv": [1]}"#), mentioning: "launch.argv")
        expectInvalid(withLaunch(#"{}"#), mentioning: "launch.argv")
        expectInvalid(withLaunch(#"["a"]"#), mentioning: "launch")
        expectInvalid(
            withLaunch(#"{"argv": ["a"], "skipPermissionsArgs": "x"}"#),
            mentioning: "skipPermissionsArgs")
        expectInvalid(
            withLaunch(#"{"argv": ["a"], "rootEnv": {"K": 1}}"#), mentioning: "launch.rootEnv.K")
    }

    @Test func resolvedScriptPutsInTheVersion() throws {
        let install = try decode(Self.minimal).install
        #expect(try install.resolvedScript() == "install-a 1.2.3")
    }

    @Test func unknownTopLevelKeyIsRefused() {
        let json = Self.minimal.replacingOccurrences(
            of: "\"id\": \"a\"", with: "\"id\": \"a\", \"extra\": 1")
        expectInvalid(json, mentioning: "\"extra\"")
    }

    @Test func serverToolsIsAKnownKey() throws {
        let json = Self.minimal.replacingOccurrences(
            of: "\"id\": \"a\"", with: "\"id\": \"a\", \"serverTools\": []")
        #expect(try decode(json).id == "a")
    }

    @Test func unknownInstallKeyIsRefused() {
        let json = Self.minimal.replacingOccurrences(
            of: "\"verify\": \"a --version\"", with: "\"verify\": \"a --version\", \"sha\": \"x\"")
        expectInvalid(json, mentioning: "install.sha")
    }

    @Test func missingInstallIsRefused() {
        expectInvalid(#"{"id": "a", "name": "A", "command": "a"}"#, mentioning: "\"install\"")
    }

    @Test func missingOrEmptyInstallFieldsAreRefused() throws {
        for field in ["script", "version", "verify"] {
            let entry = try Regex("\"\(field)\": \"[^\"]*\",?\\s*")
            let without = Self.minimal.replacing(entry, with: "")
            #expect(without != Self.minimal)
            expectInvalid(without, mentioning: "install.\(field)")
            let value = try Regex("\"\(field)\": \"[^\"]*\"")
            let empty = Self.minimal.replacing(value, with: "\"\(field)\": \" \"")
            #expect(empty != Self.minimal)
            expectInvalid(empty, mentioning: "install.\(field)")
        }
    }

    @Test func nonStringFieldIsRefused() {
        let json = Self.minimal.replacingOccurrences(of: "\"1.2.3\"", with: "123")
        expectInvalid(json, mentioning: "install.version")
    }

    @Test func notJSONIsRefused() {
        expectInvalid("not json", mentioning: "not JSON")
        expectInvalid("[1]", mentioning: "not a JSON object")
    }

    @Test func missingFileIsNotFound() {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("aviary-no-such-\(UUID().uuidString).json")
        #expect(
            throws: AviaryError(
                .notFound, message: "The agent definition \(url.lastPathComponent) cannot be read.")
        ) {
            try AgentDefinition.load(contentsOf: url)
        }
    }

    @Test(arguments: [
        ("1.2.3", true), ("10.20.30-beta.1", true), ("1.2.3+build5", true),
        ("<pinned>", false), ("latest", false), ("stable", false), ("1.2", false),
        ("v1.2.3", false), ("1.2.3 ", false), ("", false),
    ])
    func pinnedVersionFormat(version: String, pinned: Bool) {
        let install = AgentDefinition.Install(script: "x ${version}", version: version, verify: "x")
        #expect(install.isPinned == pinned)
    }

    @Test func unpinnedVersionCannotResolve() {
        let install = AgentDefinition.Install(
            script: "x ${version}", version: AgentDefinition.Install.unpinnedVersion, verify: "x")
        #expect(throws: AviaryError.self) { try install.resolvedScript() }
    }

    @Test func scriptWithoutVersionCannotResolve() {
        let install = AgentDefinition.Install(script: "x latest", version: "1.2.3", verify: "x")
        #expect(throws: AviaryError.self) { try install.resolvedScript() }
    }

    // MARK: persist (plan ruling T15)

    private func withPersist(_ entries: String) -> String {
        """
        {"id": "a", "name": "A", "command": "a", "persist": \(entries),
         "install": {"script": "install-a ${version}", "version": "1.2.3", "verify": "a --version"}}
        """
    }

    @Test func bundledClaudeCodePersistsItsProjectsAndTodos() throws {
        let definition = try AgentDefinition.load(contentsOf: Self.bundledURL)
        #expect(definition.persist == ["~/.claude/projects", "~/.claude/todos"])
    }

    @Test func persistIsEmptyWhenAbsent() throws {
        #expect(try decode(Self.minimal).persist == [])
    }

    @Test func persistKeepsEntriesAsWritten() throws {
        let definition = try decode(withPersist(#"["~/.claude/projects", "~/a b/c"]"#))
        #expect(definition.persist == ["~/.claude/projects", "~/a b/c"])
    }

    @Test func persistAllowsEightEntriesAndRefusesNine() throws {
        let eight = (1...8).map { "\"~/d\($0)\"" }.joined(separator: ", ")
        #expect(try decode(withPersist("[\(eight)]")).persist.count == 8)
        expectInvalid(withPersist("[\(eight), \"~/d9\"]"), mentioning: "at most 8")
    }

    @Test(arguments: [
        #"["~/a/../b"]"#, #"["~/.."]"#, #"["~/a/.."]"#, #"["~/./a"]"#,
    ])
    func persistRefusesDotParts(_ entries: String) {
        expectInvalid(withPersist(entries), mentioning: ". or .. part")
    }

    @Test(arguments: [#"["~/a//b"]"#, #"["~/a/"]"#, #"["~//a"]"#])
    func persistRefusesEmptyParts(_ entries: String) {
        expectInvalid(withPersist(entries), mentioning: "empty")
    }

    @Test(arguments: [#"["/etc"]"#, #"["~"]"#, #"["~user/a"]"#, #"[".claude"]"#, #"["~/"]"#])
    func persistRefusesEntriesNotBelowTheHome(_ entries: String) {
        expectInvalid(withPersist(entries), mentioning: "persist")
    }

    /// Ruling T16: at most 512 bytes after `~/`, as on the guest.
    @Test func persistRefusesNulAndOverlongEntries() {
        expectInvalid(withPersist(#"["~/a\u0000b"]"#), mentioning: "control character")
        let long = String(repeating: "x", count: 513)
        expectInvalid(withPersist("[\"~/\(long)\"]"), mentioning: "513 bytes")
        let edge = String(repeating: "x", count: 512)
        #expect(throws: Never.self) { try decode(withPersist("[\"~/\(edge)\"]")) }
    }

    /// Review C-3: the shapes the wire check and the guest refuse are refused at load, with
    /// the entry named.
    @Test func persistRefusesAnEntryBelowAnother() {
        expectInvalid(
            withPersist(#"["~/.config", "~/.config/claude"]"#),
            mentioning: #"entry "~/.config/claude" and the entry "~/.config" lie one below"#)
        expectInvalid(
            withPersist(#"["~/.config/claude", "~/.config"]"#),
            mentioning: #"entry "~/.config" and the entry "~/.config/claude""#)
    }

    @Test(arguments: [#"["~/a\u001Bb"]"#, #"["~/a\nb"]"#, #"["~/a\u007Fb"]"#, #"["~/a\u0085b"]"#])
    func persistRefusesControlCharacters(_ entries: String) {
        expectInvalid(withPersist(entries), mentioning: "control character")
    }

    /// Review C-2: an entry may name a file; `~/a` and `~/ab` are siblings, not nested.
    @Test func persistAllowsAFileEntryAndSiblingPrefixes() throws {
        let definition = try decode(withPersist(#"["~/.claude.json", "~/a", "~/ab"]"#))
        #expect(definition.persist == ["~/.claude.json", "~/a", "~/ab"])
    }

    @Test func persistRefusesTwinsAndWrongTypes() {
        expectInvalid(withPersist(#"["~/a", "~/a"]"#), mentioning: "twice")
        expectInvalid(withPersist(#""~/a""#), mentioning: "not an array")
        expectInvalid(withPersist(#"[1]"#), mentioning: "not a string")
    }
}

@Suite struct AgentDefinitionResumeTests {
    private func decode(_ launch: String) throws -> AgentDefinition {
        let text = """
            {"id": "a", "name": "A", "command": "a",
             "install": {"script": "install-a ${version}", "version": "1.2.3", "verify": "a -v"},
             "launch": \(launch)}
            """
        return try AgentDefinition.decode(Data(text.utf8))
    }

    @Test func resumeAndContinueArgsDecode() throws {
        let definition = try decode(
            #"{"argv": ["a"], "resumeArgs": ["--resume", "{session}"], "continueArgs": ["--continue"]}"#
        )
        #expect(definition.launch?.resumeArgs == ["--resume", "{session}"])
        #expect(definition.launch?.continueArgs == ["--continue"])
        #expect(try decode(#"{"argv": ["a"]}"#).launch?.resumeArgs == nil)
        #expect(AgentDefinition.knownKeys.contains("launch"))
        #expect(AgentDefinition.Launch.knownKeys.isSuperset(of: ["resumeArgs", "continueArgs"]))
    }

    @Test func badResumeArgsAreRefused() {
        #expect(throws: AviaryError.self) {
            try decode(#"{"argv": ["a"], "resumeArgs": "x"}"#)
        }
        #expect(throws: AviaryError.self) {
            try decode(#"{"argv": ["a"], "continueArgs": [1]}"#)
        }
    }

    /// Review L3: resume arguments that do not name the session, or name it twice, would start
    /// another conversation while the run records that it resumes; an empty continue list too.
    @Test func resumeArgsWithoutExactlyOneSessionAndEmptyContinueArgsAreRefused() throws {
        let bad = [
            #"{"argv": ["a"], "resumeArgs": []}"#,
            #"{"argv": ["a"], "resumeArgs": ["--resume"]}"#,
            #"{"argv": ["a"], "resumeArgs": ["--resume", "{session}", "{session}"]}"#,
            #"{"argv": ["a"], "resumeArgs": ["--resume={session}{session}"]}"#,
            #"{"argv": ["a"], "continueArgs": []}"#,
            #"{"argv": ["a"], "continueArgs": [""]}"#,
        ]
        for text in bad {
            #expect(throws: AviaryError.self, "\(text)") { try decode(text) }
        }
        #expect(
            try decode(#"{"argv": ["a"], "resumeArgs": ["--resume={session}"]}"#).launch?
                .resumeArgs == ["--resume={session}"])
    }

    @Test func theBundledClaudeCodeDefinitionResumesBySessionOrContinues() throws {
        let url = AgentDefinitionTests.bundledURL
        let definition = try AgentDefinition.load(contentsOf: url)
        #expect(definition.launch?.resumeArgs == ["--resume", "{session}"])
        #expect(definition.launch?.continueArgs == ["--continue"])
    }
}
