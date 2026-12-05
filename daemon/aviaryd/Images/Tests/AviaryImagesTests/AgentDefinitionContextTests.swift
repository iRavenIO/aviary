import AviaryKit
import Foundation
import Testing

@testable import AviaryImages

// The definition's `context` block (docs/plans/context-plan.md section 4, amendment C45). The
// size argument comes from the definition, so a definition is the boundary: every refusal of a
// `sizeArgs` entry is a security negative test.

@Suite struct AgentDefinitionContextTests {
    private static func json(context: String) -> String {
        """
        {"id": "a", "name": "A", "command": "a",
         "install": {"script": "install-a ${version}", "version": "1.2.3", "verify": "a --version"},
         "context": \(context)}
        """
    }

    private static func sized(_ args: String) -> String {
        json(context: #"{"sizeArgs": \#(args), "sizeRange": [100000, 1000000]}"#)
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
        #expect(context.sizeArgs == ["--autocompact", "{size}"])
        #expect(context.sizeRange == 100_000...1_000_000)
        #expect(context.compactCommand == "/compact")
        #expect(context.clearCommand == "/clear")
        // Review N4: one argument, so Claude Code's variadic --mcp-config takes one value.
        #expect(context.mcpArgs == ["--strict-mcp-config", "--mcp-config={file}"])
        #expect(definition.modelOptions.contextSizeRange == 100_000...1_000_000)
        #expect(context.sizeArguments(250_000) == ["--autocompact", "250000"])
        #expect(context.sizeArguments(99_999) == nil)
        #expect(context.sizeArguments(1_000_001) == nil)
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
                     "managedSettings": "/etc/claude-code/managed-settings.json"}
                    """#))
        let context = try #require(definition.context)
        #expect(context.mcpArgs == ["--strict-mcp-config", "--mcp-config", "{file}"])
        #expect(context.hookSets == ["aviary-context"])
        #expect(context.managedSettings == "/etc/claude-code/managed-settings.json")
        // No sizeArgs: no size control.
        #expect(context.sizeArgs == nil)
        #expect(definition.modelOptions.contextSizeRange == nil)
    }

    @Test func aDefinitionWithoutTheBlockHasNoSizeControl() throws {
        let definition = try decode(AgentDefinitionTests.minimal)
        #expect(definition.context == nil)
        #expect(definition.modelOptions.contextSizeRange == nil)
    }

    // MARK: Security negative tests: sizeArgs

    @Test func sizeArgsWithACommandSubstitutionIsRefused() {
        expectRefused(Self.sized(#"["--autocompact", "{size}", "$(x)"]"#), mentioning: "sizeArgs")
    }

    @Test func sizeArgsWithABacktickIsRefused() {
        expectRefused(Self.sized(#"["--autocompact", "{size}", "`x`"]"#), mentioning: "sizeArgs")
    }

    @Test func sizeArgsWithANewlineOrANulIsRefused() {
        expectRefused(Self.sized(#"["--autocompact", "{size}", "a\nb"]"#), mentioning: "sizeArgs")
        expectRefused(
            Self.sized(#"["--autocompact", "{size}", "a\u0000"]"#), mentioning: "sizeArgs")
    }

    @Test func sizeArgsWithAnotherPlaceholderIsRefused() {
        expectRefused(Self.sized(#"["--autocompact", "{size}", "{file}"]"#), mentioning: "sizeArgs")
        expectRefused(Self.sized(#"["--autocompact={file}", "{size}"]"#), mentioning: "sizeArgs")
        expectRefused(Self.sized(#"["--a={size}x"]"#), mentioning: "sizeArgs")
        expectRefused(Self.sized(#"["--a{size}"]"#), mentioning: "sizeArgs")
    }

    @Test func sizeArgsWithShellCharactersIsRefused() {
        for bad in [";", "|", "&", "<", ">", "a b", "'", "\\\"", "*", "?", "~", "#", "!", "\\\\"] {
            expectRefused(
                Self.sized(#"["--autocompact", "{size}", "x\#(bad)"]"#), mentioning: "sizeArgs")
        }
    }

    @Test func sizeArgsLongerThan64BytesIsRefused() {
        let long = "--" + String(repeating: "a", count: 63)
        expectRefused(
            Self.sized(#"["--autocompact", "{size}", "\#(long)"]"#), mentioning: "sizeArgs")
        expectRefused(Self.sized(#"["\#(long)={size}"]"#), mentioning: "sizeArgs")
        let fits = "--" + String(repeating: "a", count: 62)
        #expect(throws: Never.self) {
            _ = try decode(Self.sized(#"["--autocompact", "{size}", "\#(fits)"]"#))
        }
    }

    @Test func sizeArgsMustHoldThePlaceholderExactlyOnce() {
        expectRefused(Self.sized(#"["--autocompact"]"#), mentioning: "sizeArgs")
        expectRefused(Self.sized(#"["{size}", "{size}"]"#), mentioning: "sizeArgs")
        expectRefused(Self.sized(#"[]"#), mentioning: "sizeArgs")
    }

    @Test func sizeArgsAndSizeRangeGoTogether() {
        expectRefused(
            Self.json(context: #"{"sizeArgs": ["--autocompact", "{size}"]}"#),
            mentioning: "go together")
        expectRefused(
            Self.json(context: #"{"sizeRange": [100000, 200000]}"#), mentioning: "go together")
        expectRefused(
            Self.json(context: #"{"sizeArgs": ["{size}"], "sizeRange": [200000, 100000]}"#),
            mentioning: "sizeRange")
        expectRefused(
            Self.json(context: #"{"sizeArgs": ["{size}"], "sizeRange": [1.5, 100000]}"#),
            mentioning: "sizeRange")
        expectRefused(
            Self.json(context: #"{"sizeArgs": ["{size}"], "sizeRange": [true, 100000]}"#),
            mentioning: "sizeRange")
    }

    // MARK: The other keys

    @Test func theCommandsAreSlashAndAPlainName() {
        for bad in [#""compact""#, #""/compact now""#, #""/c;x""#, #""/""#, #""/a\nb""#] {
            expectRefused(
                Self.json(context: #"{"compactCommand": \#(bad)}"#), mentioning: "compactCommand")
            expectRefused(
                Self.json(context: #"{"clearCommand": \#(bad)}"#), mentioning: "clearCommand")
        }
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
        expectRefused(Self.json(context: #"[]"#), mentioning: "\"context\" is not an object")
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

    // MARK: Review L1: only option names besides the placeholder

    @Test func theSizeEntryMayBeAnOptionWithAnEqualsSign() throws {
        let context = try #require(
            try decode(Self.sized(#"["--strict", "--autocompact={size}"]"#)).context)
        #expect(context.sizeArguments(200_000) == ["--strict", "--autocompact=200000"])
    }

    /// Security negative test: an entry that is not an option name is refused, so a
    /// definition cannot end option parsing, pass a value or a file, or add a short option.
    @Test func sizeArgsEntriesOtherThanOptionNamesAreRefused() {
        for args in [
            #"["--", "{size}"]"#, #"["--settings=/x", "{size}"]"#, #"["word", "{size}"]"#,
            #"["-x", "{size}"]"#, #"["--Upper", "{size}"]"#, #"["--1a", "{size}"]"#,
            #"["--mcp-config", "/tmp/m.json", "{size}"]"#, #"["--model", "opus", "{size}"]"#,
            #"["--a_b", "{size}"]"#, #"["-{size}"]"#, #"["--={size}"]"#, #"["x={size}"]"#,
        ] {
            expectRefused(Self.sized(args), mentioning: "sizeArgs")
        }
    }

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

    /// Security negative test: a context built without the parser is checked at launch.
    @Test func sizeArgumentsRefusesAnEntryThatIsNotAnOptionName() {
        for args in [["--", "{size}"], ["--settings=/x", "{size}"], ["-x", "{size}"]] {
            let context = AgentDefinition.Context(sizeArgs: args, sizeRange: 1...1_000_000)
            #expect(context.sizeArguments(200_000) == nil, "\(args)")
        }
    }
}
