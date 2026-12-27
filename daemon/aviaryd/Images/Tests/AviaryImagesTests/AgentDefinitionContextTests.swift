import AviaryKit
import Foundation
import Testing

@testable import AviaryImages

// The definition's `context` block. The
// MCP arguments come from the definition, so a definition is the boundary: every refusal of an
// `mcpArgs` entry is a security negative test.

@Suite struct AgentDefinitionContextTests {
    private static func json(context: String) -> String {
        """
        {"id": "a", "name": "A", "command": "a",
         "install": {"script": "install-a ${version}", "version": "1.2.3", "verify": "a --version"},
         "context": \(context)}
        """
    }

    private func decode(_ json: String) throws -> AgentDefinition {
        try AgentDefinition.decode(Data(json.utf8))
    }

    private func expectRefused(_ json: String, mentioning text: String) {
        do {
            _ = try decode(json)
            Issue.record("decoded, but it should be refused: \(json)")
        } catch let error as AviaryError {
            #expect(error.code == .internal)
            #expect(error.message.contains(text), "message: \(error.message)")
        } catch {
            Issue.record("unexpected error \(error)")
        }
    }

    @Test func bundledClaudeCodeHasTheContextBlock() throws {
        let definition = try AgentDefinition.load(contentsOf: AgentDefinitionTests.bundledURL)
        let context = try #require(definition.context)
        #expect(context.usage == "anthropic-messages")
        #expect(
            context.windows == [
                .init(model: "*", tokens: 200_000, autoCompact: 200_000),
                .init(model: "*[1m]", tokens: 1_000_000, autoCompact: 400_000),
            ])
        // one argument, so Claude Code's variadic --mcp-config takes one value.
        #expect(context.mcpArgs == ["--strict-mcp-config", "--mcp-config={file}"])
    }

    @Test func theWindowOfAModelIsTheMostSpecificMatch() throws {
        let context = try #require(
            try AgentDefinition.load(contentsOf: AgentDefinitionTests.bundledURL).context)
        #expect(context.window(forModel: "opus")?.autoCompact == 200_000)
        #expect(context.window(forModel: "opus[1m]")?.autoCompact == 400_000)
        #expect(context.window(forModel: "claude-sonnet-5-5[1m]")?.tokens == 1_000_000)
        #expect(context.window(forModel: nil) == nil)
        #expect(context.window(forModel: "a b") == nil)
    }

    @Test func theLaterStageKeysAreStoredUnused() throws {
        let definition = try decode(
            Self.json(
                context: #"""
                    {"mcpArgs": ["--strict-mcp-config", "--mcp-config", "{file}"],
                     "hookSets": ["aviary-context"],
                     "managedSettings": "/etc/a/managed-settings.json"}
                    """#))
        let context = try #require(definition.context)
        #expect(context.mcpArgs == ["--strict-mcp-config", "--mcp-config", "{file}"])
        #expect(context.hookSets == ["aviary-context"])
        #expect(context.managedSettings == "/etc/a/managed-settings.json")
    }

    @Test func siftIsPostOrWrap() throws {
        for (raw, expected) in [("post", AgentDefinition.Context.SiftAttach.post), ("wrap", .wrap)]
        {
            let definition = try decode(Self.json(context: "{\"sift\": \"\(raw)\"}"))
            #expect(definition.context?.sift == expected)
        }
        #expect(try decode(Self.json(context: "{}")).context?.sift == nil)
        expectRefused(Self.json(context: #"{"sift": "pre"}"#), mentioning: "sift")
        expectRefused(Self.json(context: #"{"sift": true}"#), mentioning: "sift")
    }

    @Test func aDefinitionWithoutTheBlockHasNoContext() throws {
        let definition = try decode(AgentDefinitionTests.minimal)
        #expect(definition.context == nil)
    }

    @Test func windowsAreChecked() {
        expectRefused(
            Self.json(context: #"{"windows": [{"model": "*", "tokens": 0}]}"#),
            mentioning: "tokens")
        expectRefused(
            Self.json(context: #"{"windows": [{"model": "a b", "tokens": 10}]}"#),
            mentioning: "model")
        expectRefused(
            Self.json(context: #"{"windows": [{"model": "*", "tokens": 10, "autoCompact": 11}]}"#),
            mentioning: "autoCompact")
        expectRefused(
            Self.json(context: #"{"windows": [{"model": "*", "tokens": 10, "other": 1}]}"#),
            mentioning: "windows[0].other")
    }

    @Test func anUnknownKeyOfTheBlockIsRefused() {
        expectRefused(Self.json(context: #"{"sizeFlag": "x"}"#), mentioning: "context.sizeFlag")
        expectRefused(Self.json(context: #"[]"#), mentioning: "\"context\" must be")
    }

    @Test func laterStageKeysAreCheckedToo() {
        expectRefused(
            Self.json(context: #"{"mcpArgs": ["$(x)"]}"#), mentioning: "mcpArgs")
        expectRefused(
            Self.json(context: #"{"managedSettings": "relative/x.json"}"#),
            mentioning: "managedSettings")
        expectRefused(
            Self.json(context: #"{"managedSettings": "/etc/../x"}"#), mentioning: "managedSettings")
        expectRefused(Self.json(context: #"{"hookSets": ["a b"]}"#), mentioning: "hookSets")
    }

    // MARK:: only option names besides the placeholder

    /// Security negative test: an entry that is not an option name is refused, so a
    /// definition cannot end option parsing, pass a value or a file, or add a short option.
    /// Security negative test: the same rule for `mcpArgs` with `{file}`.
    @Test func mcpArgsEntriesOtherThanOptionNamesAreRefused() throws {
        for args in [
            #"["--", "{file}"]"#, #"["--settings=/x", "{file}"]"#, #"["word", "{file}"]"#,
            #"["-x", "{file}"]"#, #"["--mcp-config"]"#, #"["{file}", "{file}"]"#,
            #"["--mcp-config", "{size}"]"#,
        ] {
            expectRefused(Self.json(context: #"{"mcpArgs": \#(args)}"#), mentioning: "mcpArgs")
        }
        let context = try #require(
            try decode(Self.json(context: #"{"mcpArgs": ["--mcp-config={file}"]}"#)).context)
        #expect(context.mcpArgs == ["--mcp-config={file}"])
    }

    /// Security negative test: a context built without the parser is checked at launch

    /// The keys of the retired size and command controls are unknown keys like any other:
    /// only the app's own definitions are read, and none has them.
    @Test func retiredKeysAreRefused() {
        for (key, value) in [
            ("sizeArgs", #"["--autocompact", "{size}"]"#), ("sizeRange", "[100000, 1000000]"),
            ("compactCommand", #""/compact""#), ("clearCommand", #""/clear""#),
        ] {
            expectRefused(
                Self.json(context: "{\"\(key)\": \(value)}"), mentioning: "context.\(key)")
        }
    }
}
