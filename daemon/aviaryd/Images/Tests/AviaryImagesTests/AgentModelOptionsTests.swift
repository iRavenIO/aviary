import AviaryKit
import Foundation
import Testing

@testable import AviaryImages

/// Amendment C33: how a definition names the agent's model and effort, and the check every
/// value passes before it can reach a command line.
@Suite struct AgentModelOptionsTests {
    static let minimal = """
        {"id": "a", "name": "A", "command": "a",
         "install": {"script": "install-a ${version}", "version": "1.2.3", "verify": "a --version"}}
        """

    /// The launch block proposed for `claude-code.json`; flags and levels from `claude --help`
    /// of Claude Code 2.1.326: `--model <model>`, `--effort <level>` with low, medium, high,
    /// xhigh, max, and the aliases it names.
    static let claudeLaunch = """
        {"argv": ["claude"], "skipPermissionsArgs": ["--dangerously-skip-permissions"],
         "resumeArgs": ["--resume", "{session}"], "continueArgs": ["--continue"],
         "modelArgs": ["--model", "{model}"], "models": ["fable", "opus", "sonnet"],
         "effortArgs": ["--effort", "{effort}"],
         "effortLevels": ["low", "medium", "high", "xhigh", "max"]}
        """

    private func decode(launch: String) throws -> AgentDefinition {
        try AgentDefinition.decode(
            Data(
                Self.minimal.replacingOccurrences(
                    of: "\"id\": \"a\"", with: "\"id\": \"a\", \"launch\": \(launch)"
                ).utf8))
    }

    private func expectInvalid(
        launch: String, mentioning text: String,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        do {
            _ = try decode(launch: launch)
            Issue.record("decoded, but it should be refused", sourceLocation: sourceLocation)
        } catch let error as AviaryError {
            #expect(
                error.message.contains(text), "\(error.message)", sourceLocation: sourceLocation)
        } catch {
            Issue.record("unexpected error \(error)", sourceLocation: sourceLocation)
        }
    }

    @Test func theProposedClaudeCodeBlockDecodes() throws {
        let options = try #require(try decode(launch: Self.claudeLaunch).launch?.modelOptions)
        #expect(options.takesModel && options.takesEffort)
        #expect(options.models == ["fable", "opus", "sonnet"])
        #expect(options.effortLevels == ["low", "medium", "high", "xhigh", "max"])
        #expect(options.modelArguments("opus") == ["--model", "opus"])
        #expect(options.effortArguments("xhigh") == ["--effort", "xhigh"])
    }

    @Test func aDefinitionWithoutTheKeysTakesNoSetting() throws {
        let options = try #require(try decode(launch: #"{"argv": ["a"]}"#).launch?.modelOptions)
        #expect(options == .none)
        #expect(!options.takesModel && !options.takesEffort)
        #expect(options.modelArguments("opus") == nil)
        #expect(options.effortArguments("high") == nil)
    }

    /// Security negative test: a definition whose placeholder is not one whole element (so a
    /// value could join another argument), is missing, or comes twice, is refused.
    @Test func badDefinitionsAreRefused() {
        let base = #""argv": ["a"]"#
        for (body, text) in [
            (#""modelArgs": ["--model={model}"]"#, "launch.modelArgs"),
            (#""modelArgs": ["--model", "{model}{model}"]"#, "launch.modelArgs"),
            (#""modelArgs": ["{model}", "{model}"]"#, "launch.modelArgs"),
            (#""modelArgs": ["--model"]"#, "launch.modelArgs"),
            (#""modelArgs": ["", "{model}"]"#, "launch.modelArgs"),
            (#""modelArgs": "--model""#, "launch.modelArgs"),
            (#""models": ["opus"]"#, "launch.modelArgs"),
            (#""modelArgs": ["{model}"], "models": ["-x"]"#, "launch.models"),
            (#""modelArgs": ["{model}"], "models": ["a b"]"#, "launch.models"),
            (#""effortArgs": ["--effort", "{effort}"]"#, "launch.effortLevels"),
            (#""effortArgs": ["--effort", "{effort}"], "effortLevels": []"#, "launch.effortLevels"),
            (#""effortLevels": ["high"]"#, "launch.effortArgs"),
            (
                #""effortArgs": ["--effort={effort}"], "effortLevels": ["high"]"#,
                "launch.effortArgs"
            ),
            (#""effortArgs": ["{effort}"], "effortLevels": ["--high"]"#, "launch.effortLevels"),
        ] {
            expectInvalid(launch: "{\(base), \(body)}", mentioning: text)
        }
    }

    @Test func validValuesPass() {
        for good in [
            "opus", "sonnet", "claude-opus-4-1", "claude-opus-4-1[1m]", "a.b_c", "4", "[x]",
            String(repeating: "a", count: 64),
        ] {
            #expect(AgentModelValue.isValid(good), "\(good)")
        }
    }

    /// Security negative test: nothing that could become an option, a second argument, a
    /// shell word or a look-alike passes.
    @Test func badValuesFailTheCheck() {
        let bad = [
            "", "-", "-x", "--model", "--dangerously-skip-permissions", "a b", " opus", "opus ",
            "a=b", "--model=opus", "opus\n", "\nopus", "op\rus", "op\tus", "op\0us", "$(id)",
            "${HOME}", "`id`", "a;b", "a|b", "a&b", "a>b", "a<b", "a'b", "a\"b", "a\\b", "a/b",
            "~", "*", "?", "a#b", "a,b", "a:b", "a{b}", "a(b)", "a!b", "a%b", "a@b",
            String(repeating: "a", count: 65),
            // Look-alikes: Cyrillic o, fullwidth o, hyphen, non-breaking hyphen, en dash,
            // minus sign, non-breaking space, zero-width space, combining accent.
            "\u{043E}pus", "\u{FF4F}pus", "opus\u{2010}4", "opus\u{2011}4", "\u{2013}x",
            "\u{2212}x", "opus\u{00A0}", "op\u{200B}us", "opu\u{0301}s",
        ]
        let options = AgentModelOptions(
            modelArgs: ["--model", "{model}"], effortArgs: ["--effort", "{effort}"],
            effortLevels: ["low", "high"])
        for value in bad {
            #expect(!AgentModelValue.isValid(value), "\(value.debugDescription)")
            #expect(options.modelArguments(value) == nil, "\(value.debugDescription)")
            #expect(options.effortArguments(value) == nil, "\(value.debugDescription)")
        }
    }

    /// Security negative test: an effort outside the definition's list is not passed, even
    /// when it matches the pattern.
    @Test func anEffortOutsideTheListIsNotPassed() {
        let options = AgentModelOptions(
            effortArgs: ["--effort", "{effort}"], effortLevels: ["low", "high"])
        #expect(options.effortArguments("high") == ["--effort", "high"])
        for value in ["medium", "max", "HIGH", "high ", "ultra"] {
            #expect(options.effortArguments(value) == nil, "\(value)")
        }
    }
}
