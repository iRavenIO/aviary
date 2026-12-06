import AviaryKit
import Foundation
import Testing

@testable import AviaryImages

// The task text as the definition passes it (amendment C69): `launch.promptArgs` ends with
// `--` and `{prompt}`, so a prompt that starts with `-` is never an option.

@Suite struct AgentDefinitionPromptTests {
    private static let agentsFolder = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // AviaryImagesTests
        .deletingLastPathComponent()  // Tests
        .deletingLastPathComponent()  // Images
        .deletingLastPathComponent()  // aviaryd
        .deletingLastPathComponent()  // daemon
        .deletingLastPathComponent()  // repository root
        .appendingPathComponent("apps/Aviary/Resources/agents")

    private static func json(promptArgs: String) -> String {
        """
        {"id": "a", "name": "A", "command": "a",
         "install": {"script": "install-a ${version}", "version": "1.2.3", "verify": "a --version"},
         "launch": {"argv": ["a"], "promptArgs": \(promptArgs)}}
        """
    }

    private func decode(_ json: String) throws -> AgentDefinition {
        try AgentDefinition.decode(Data(json.utf8))
    }

    @Test(arguments: ["claude-code", "codex"])
    func bundledDefinitionsPassThePromptAfterTheEndOfOptions(id: String) throws {
        let url = Self.agentsFolder.appendingPathComponent("\(id).json")
        let launch = try #require(try AgentDefinition.load(contentsOf: url).launch)
        #expect(launch.promptArgs == ["--", "{prompt}"])
        let prompt = try #require(RunPrompt("fix the tests"))
        #expect(launch.promptArguments(prompt) == ["--", "fix the tests"])
    }

    /// Negative: a prompt that starts with `-` is never an option; it follows `--` whole.
    @Test func aPromptThatStartsWithADashIsNeverAnOption() throws {
        let definition = try decode(Self.json(promptArgs: #"["--", "{prompt}"]"#))
        let launch = try #require(definition.launch)
        for text in ["--dangerously-skip-permissions", "-p", "--", "- x", "--model=opus extra"] {
            let prompt = try #require(RunPrompt(text))
            let args = try #require(launch.promptArguments(prompt))
            #expect(args == ["--", text], "\(text)")
            #expect(args.firstIndex(of: "--") == 0)
            #expect(args.count == 2)
        }
    }

    @Test func aDefinitionWithoutPromptArgsRendersNone() throws {
        let definition = try decode(
            #"{"id": "a", "name": "A", "command": "a", "install": {"script": "s ${version}", "#
                + #""version": "1.2.3", "verify": "a --version"}, "launch": {"argv": ["a"]}}"#)
        let launch = try #require(definition.launch)
        #expect(launch.promptArgs == nil)
        #expect(launch.promptArguments(try #require(RunPrompt("x"))) == nil)
    }

    @Test func extraArgumentsBeforeTheEndOfOptionsAreKept() throws {
        let definition = try decode(Self.json(promptArgs: #"["--print", "--", "{prompt}"]"#))
        let launch = try #require(definition.launch)
        #expect(
            launch.promptArguments(try #require(RunPrompt("-x"))) == ["--print", "--", "-x"])
    }

    /// Negative: every form that could let the prompt be read as an option, or as part of
    /// another argument, is refused when the definition is read.
    @Test(arguments: [
        #"["{prompt}"]"#,  // no end of options
        #"["{prompt}", "--"]"#,  // the prompt before the end of options
        #"["--", "{prompt}", "x"]"#,  // not the last element
        #"["--", "x", "{prompt}"]"#,  // not right after the end of options
        #"["--", "--prompt={prompt}"]"#,  // part of another element
        #"["--{prompt}"]"#,  // part of the end of options
        #"["--", "{prompt}{prompt}"]"#,  // twice in one element
        #"["{prompt}", "--", "{prompt}"]"#,  // twice
        #"["", "--", "{prompt}"]"#,  // an empty element
        #"[]"#,  // empty
        #""-- {prompt}""#,  // not an array
        #"["--", 3]"#,  // not strings
    ])
    func aBadPromptArgsIsRefused(promptArgs: String) {
        do {
            _ = try decode(Self.json(promptArgs: promptArgs))
            Issue.record("decoded, but it should be refused: \(promptArgs)")
        } catch let error as AviaryError {
            #expect(error.code == .internal)
            #expect(error.message.contains("launch.promptArgs"), "message: \(error.message)")
        } catch {
            Issue.record("unexpected error \(error)")
        }
    }

    /// Negative: a `Launch` made in code with a bad form renders nothing.
    @Test func aBadFormMadeInCodeRendersNothing() throws {
        let prompt = try #require(RunPrompt("-x"))
        for list in [["{prompt}"], ["--", "{prompt}", "-y"], ["-x", "{prompt}"]] {
            let launch = AgentDefinition.Launch(argv: ["a"], promptArgs: list)
            #expect(launch.promptArguments(prompt) == nil, "\(list)")
        }
    }
}
