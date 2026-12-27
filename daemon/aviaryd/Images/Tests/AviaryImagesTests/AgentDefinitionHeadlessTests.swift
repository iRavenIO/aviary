import AviaryKit
import Foundation
import Testing

@testable import AviaryImages

/// `launch.headless`.
@Suite struct AgentDefinitionHeadlessTests {
    private static let agentsFolder = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // AviaryImagesTests
        .deletingLastPathComponent()  // Tests
        .deletingLastPathComponent()  // Images
        .deletingLastPathComponent()  // aviaryd
        .deletingLastPathComponent()  // daemon
        .deletingLastPathComponent()  // repository root
        .appendingPathComponent("apps/Aviary/Resources/agents")

    private func decode(_ headless: String?) throws -> AgentDefinition.Launch? {
        let member = headless.map { #", "headless": \#($0)"# } ?? ""
        let json = """
            {"id": "a", "name": "A", "command": "a",
             "install": {"script": "install-a ${version}", "version": "1.2.3",
                         "verify": "a --version"},
             "launch": {"argv": ["a"]\(member)}}
            """
        return try AgentDefinition.decode(Data(json.utf8)).launch
    }

    private func bundled(_ id: String) throws -> AgentDefinition.Launch {
        let url = Self.agentsFolder.appendingPathComponent("\(id).json")
        return try #require(try AgentDefinition.load(contentsOf: url).launch)
    }

    @Test func claudeCodeAnswersWithOneJSONObject() throws {
        let headless = try #require(try bundled("claude-code").headless)
        #expect(headless.argv == ["claude", "-p", "--output-format", "json"])
        #expect(headless.result == .claudeCodeJson)
        #expect(headless.refusesWithoutAnswer)
        #expect(headless.skipPermissionsArgs == nil)
    }

    @Test func codexRunsItsExecCommandWithTheArgumentsOfToday() throws {
        let launch = try bundled("codex")
        let headless = try #require(launch.headless)
        #expect(headless.argv.prefix(4) == ["codex", "exec", "--json", "--skip-git-repo-check"])
        #expect(Array(headless.argv.dropFirst(4)) == Array(launch.argv.dropFirst()))
        #expect(headless.result == .codexEvents)
        // `codex exec` takes no `--ask-for-approval`.
        #expect(headless.skipPermissionsArgs == ["-c", "approval_policy=never"])
    }

    @Test func aDefinitionWithoutItHasNone() throws {
        #expect(try decode(nil)?.headless == nil)
    }

    @Test func anEmptyListOfSkipArgumentsIsNotAnAbsentOne() throws {
        let launch = try decode(
            #"{"argv": ["a"], "result": "codex-events", "skipPermissionsArgs": []}"#)
        #expect(launch?.headless?.skipPermissionsArgs == [])
    }

    /// An agent that does not say so counts as one that runs its commands.
    @Test func refusingWithoutAnAnswerMustBeSaid() throws {
        for (member, wanted) in [
            ("", false), (#", "refusesWithoutAnswer": false"#, false),
            (#", "refusesWithoutAnswer": true"#, true),
        ] {
            let launch = try decode(#"{"argv": ["a"], "result": "codex-events"\#(member)}"#)
            #expect(launch?.headless?.refusesWithoutAnswer == wanted)
        }
    }

    @Test(arguments: [
        #"{"argv": ["a"], "result": "codex-events", "refusesWithoutAnswer": 1}"#,
        #"{"argv": ["a"], "result": "codex-events", "refusesWithoutAnswer": "yes"}"#,
        #"{"argv": ["a"], "result": "codex-events", "refusesWithoutAnswer": null}"#,
        #"{"argv": ["a"], "result": "codex-events", "skipPermissionsArgs": "x"}"#,
        #"{"argv": ["a"], "result": "codex-events", "skipPermissionsArgs": [1]}"#,
        #"{"argv": ["a"], "result": "codex-events", "skipPermissionsArgs": [""]}"#,
        #""a""#,
        #"{"result": "codex-events"}"#,
        #"{"argv": [], "result": "codex-events"}"#,
        #"{"argv": [" "], "result": "codex-events"}"#,
        #"{"argv": ["a", ""], "result": "codex-events"}"#,
        #"{"argv": ["a", 1], "result": "codex-events"}"#,
        #"{"argv": ["a"]}"#,
        #"{"argv": ["a"], "result": "text"}"#,
        #"{"argv": ["a"], "result": 1}"#,
        #"{"argv": ["a"], "result": "codex-events", "env": {}}"#,
    ])
    func aFaultRefusesTheDefinition(headless: String) {
        #expect(throws: AviaryError.self) { try decode(headless) }
    }
}
