import AviaryKit
import Foundation
import Testing

@testable import AviaryImages

/// Plan ruling I1: `launch.modelList` names where the app reads the agent's own model list. It
/// takes one fixed value and only goes with `modelArgs`.
@Suite struct AgentModelListKeyTests {
    private func decode(launch: String) throws -> AgentDefinition {
        try AgentDefinition.decode(
            Data(
                AgentModelOptionsTests.minimal.replacingOccurrences(
                    of: "\"id\": \"a\"", with: "\"id\": \"a\", \"launch\": \(launch)"
                ).utf8))
    }

    @Test func theKeyIsKnownAndDecodes() throws {
        #expect(AgentDefinition.Launch.knownKeys.contains("modelList"))
        let launch = try #require(
            try decode(
                launch: #"""
                    {"argv": ["a"], "modelArgs": ["--model", "{model}"], "models": ["opus"],
                     "modelList": "claude-code-initialize"}
                    """#
            ).launch)
        #expect(launch.modelList == AgentDefinition.Launch.modelListClaudeCodeInitialize)
        #expect(launch.models == ["opus"])
    }

    @Test func withoutTheKeyTheListIsTheDefinitionsOwn() throws {
        let launch = try #require(
            try decode(launch: #"{"argv": ["a"], "modelArgs": ["{model}"], "models": ["x"]}"#)
                .launch)
        #expect(launch.modelList == nil)
        #expect(launch.modelOptions.models == ["x"])
    }

    /// Security negative test: any other value, a value of another type, or the key without a
    /// way to pass a model is refused, so a definition cannot name another reader.
    @Test func otherValuesAreRefused() {
        for body in [
            #""modelArgs": ["{model}"], "modelList": "claude""#,
            #""modelArgs": ["{model}"], "modelList": "/usr/bin/env""#,
            #""modelArgs": ["{model}"], "modelList": "Claude-Code-Initialize""#,
            #""modelArgs": ["{model}"], "modelList": ["claude-code-initialize"]"#,
            #""modelArgs": ["{model}"], "modelList": true"#,
            #""modelList": "claude-code-initialize""#,
        ] {
            do {
                _ = try decode(launch: #"{"argv": ["a"], "# + body + "}")
                Issue.record("decoded, but it should be refused: \(body)")
            } catch let error as AviaryError {
                #expect(error.message.contains("launch.modelList"), "\(error.message)")
            } catch {
                Issue.record("unexpected error \(error)")
            }
        }
    }

    @Test func theBuiltInClaudeCodeDefinitionNamesTheReader() throws {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 { url.deleteLastPathComponent() }
        url.appendPathComponent("apps/Aviary/Resources/agents/claude-code.json")
        let launch = try #require(try AgentDefinition.load(contentsOf: url).launch)
        #expect(launch.modelList == "claude-code-initialize")
        #expect(!launch.models.isEmpty)
    }
}
