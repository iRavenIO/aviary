import AviaryKit
import Foundation
import Testing

@testable import AviaryImages

// Codex as a second agent (amendment C59, premium plan task F2a). The definition is the
// boundary: the prefixed effort form, the session layout and the sign-in ways are each checked
// with negative tests.

@Suite struct AgentDefinitionCodexTests {
    static let codexURL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // AviaryImagesTests
        .deletingLastPathComponent()  // Tests
        .deletingLastPathComponent()  // Images
        .deletingLastPathComponent()  // aviaryd
        .deletingLastPathComponent()  // daemon
        .deletingLastPathComponent()  // repository root
        .appendingPathComponent("apps/Aviary/Resources/agents/codex.json")

    private static func json(launch: String) -> String {
        """
        {"id": "a", "name": "A", "command": "a",
         "install": {"script": "install-a ${version}", "version": "1.2.3", "verify": "a --version"},
         "launch": \(launch)}
        """
    }

    private static func effortLaunch(_ args: String, levels: String = #"["low", "high"]"#)
        -> String
    {
        #"{"argv": ["a"], "effortArgs": \#(args), "effortLevels": \#(levels)}"#
    }

    private func decode(_ json: String) throws -> AgentDefinition {
        try AgentDefinition.decode(Data(json.utf8))
    }

    private func expectInvalid(_ json: String, mentioning text: String) {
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

    // MARK: codex.json

    @Test func bundledCodexDecodes() throws {
        let definition = try AgentDefinition.load(contentsOf: Self.codexURL)
        #expect(definition.id == "codex")
        #expect(definition.name == "Codex")
        #expect(definition.command == "codex")
        #expect(definition.install.isPinned)
        #expect(
            try definition.install.resolvedScript()
                == "/usr/local/libexec/aviary-install-codex 0.174.0")
        #expect(definition.rules == ["openai-responses"])
        #expect(definition.decoder == "openai-responses")
        #expect(definition.persist == ["~/.codex/sessions"])
        #expect(definition.context == nil)
        let launch = try #require(definition.launch)
        #expect(launch.argv.first == "codex")
        #expect(launch.sessionLayout == .codexRollouts)
        #expect(launch.skipPermissionsArgs == ["--ask-for-approval", "never"])
        #expect(launch.resumeArgs == ["resume", "{session}"])
        #expect(launch.continueArgs == ["resume", "--last"])
        #expect(launch.modelList == nil)
        #expect(
            definition.modelOptions.effortArguments("high")
                == ["-c", "model_reasoning_effort=high"])
        #expect(definition.modelOptions.modelArguments("gpt-x") == ["--model", "gpt-x"])
    }

    /// Security (C59): Codex signs in with a pasted API key only, so Aviary never reads a
    /// ChatGPT sign-in and its refresh token.
    @Test func everyCodexWayIsPaste() throws {
        let definition = try AgentDefinition.load(contentsOf: Self.codexURL)
        #expect(definition.credentials.count == 1)
        let slot = try #require(definition.credentials.first)
        #expect(slot.slot == "openai")
        #expect(slot.hosts == ["api.openai.com"])
        #expect(!slot.choices.isEmpty)
        #expect(slot.choices.allSatisfy { $0.setup == .paste })
        let choice = try #require(slot.choices.first)
        #expect(choice.id == "api-key")
        #expect(choice.env == "OPENAI_API_KEY")
        #expect(choice.header == "Authorization")
        #expect(choice.format == "Bearer {secret}")
        let raw = try String(contentsOf: Self.codexURL, encoding: .utf8)
        for word in ["hostKeychain", "hostCommand", "importFromHost", "refresh"] {
            #expect(!raw.contains(word), "codex.json names \(word)")
        }
    }

    /// Security (G5, C59): the Keychain allowlist holds the Claude Code item only.
    @Test func theKeychainAllowlistHasExactlyOneItem() {
        #expect(
            AgentDefinition.allowedHostKeychainItems == [
                AgentDefinition.HostKeychainItem(
                    service: "Claude Code-credentials",
                    tokenPath: ["claudeAiOauth", "accessToken"],
                    expiresAtPath: ["claudeAiOauth", "expiresAt"])
            ])
    }

    /// Security (C59): a definition that links to a Codex sign-in or its refresh token is
    /// refused.
    @Test func aCodexKeychainLinkOrRefreshTokenIsRefused() {
        let links = [
            ("Codex Auth", "tokens.access_token", "tokens.expires_at"),
            ("Codex Auth", "tokens.refresh_token", "tokens.expires_at"),
            ("Claude Code-credentials", "tokens.refresh_token", "claudeAiOauth.expiresAt"),
            ("Claude Code-credentials", "claudeAiOauth.accessToken", "tokens.refresh_token"),
        ]
        for (service, token, expiresAt) in links {
            let json = """
                {"id": "a", "name": "A", "command": "a",
                 "install": {"script": "install-a ${version}", "version": "1.2.3", "verify": "a --version"},
                 "credentials": [{"slot": "openai", "hosts": ["api.openai.com"], "choices": [
                   {"id": "chatgpt", "title": "T", "env": "OPENAI_API_KEY", "header": "Authorization",
                    "format": "Bearer {secret}", "setup": {"hostKeychain": "\(service)",
                    "tokenPath": "\(token)", "expiresAtPath": "\(expiresAt)", "tokenPrefix": "eyJh"}}]}]}
                """
            expectInvalid(json, mentioning: "does not read")
        }
    }

    // MARK: Prefixed effort (C59)

    @Test func thePrefixedEffortFormDecodes() throws {
        let definition = try decode(
            Self.json(launch: Self.effortLaunch(#"["-c", "model_reasoning_effort={effort}"]"#)))
        #expect(
            definition.modelOptions.effortArguments("low") == ["-c", "model_reasoning_effort=low"])
        #expect(AgentDefinition.Launch.effortKey(of: "a.b_9={effort}") == "a.b_9")
    }

    /// Security: the effort value can never become an argument of its own or join another one.
    @Test func badPrefixedEffortFormsAreRefused() {
        for args in [
            #"["-c", "x {effort}"]"#,
            #"["-c", "a b={effort}"]"#,
            #"["-c", "={effort}"]"#,
            #"["-c", "k={effort}", "{effort}"]"#,
            #"["-c", "k={effort}", "j={effort}"]"#,
            #"["-c", "k={effort}{effort}"]"#,
            #"["-c", "{effort}={effort}"]"#,
            #"["-c", "K={effort}"]"#,
            #"["-c", "9k={effort}"]"#,
            #"["-c", "-k={effort}"]"#,
            #"["-c", "k=v={effort}"]"#,
            #"["-c", "k={effort}x"]"#,
            #"["-c", "k=\"{effort}\""]"#,
        ] {
            expectInvalid(Self.json(launch: Self.effortLaunch(args)), mentioning: "exactly once")
        }
    }

    /// `{model}` keeps the whole-element rule (C59).
    @Test func thePrefixedFormIsRefusedForModel() {
        expectInvalid(
            Self.json(launch: #"{"argv": ["a"], "modelArgs": ["-c", "model={model}"]}"#),
            mentioning: "exactly once")
    }

    /// Security: an effort value with a space or an option is refused at decode and at launch.
    @Test func anEffortValueWithAnOptionIsRefused() throws {
        expectInvalid(
            Self.json(
                launch: Self.effortLaunch(
                    #"["-c", "k={effort}"]"#, levels: #"["high --yolo"]"#)),
            mentioning: "not a valid level")
        let options = AgentModelOptions(
            effortArgs: ["-c", "k={effort}"], effortLevels: ["high --yolo", "high"])
        #expect(options.effortArguments("high --yolo") == nil)
        #expect(options.effortArguments("--yolo") == nil)
        #expect(options.effortArguments("high") == ["-c", "k=high"])
    }

    // MARK: sessionLayout and decoder

    @Test func sessionLayoutDefaultsToClaudeProjects() throws {
        let definition = try decode(Self.json(launch: #"{"argv": ["a"]}"#))
        #expect(definition.launch?.sessionLayout == .claudeProjects)
    }

    @Test func anUnknownSessionLayoutIsRefused() {
        for value in [#""other""#, #""Codex-Rollouts""#, #""""#, "1", "null"] {
            expectInvalid(
                Self.json(launch: #"{"argv": ["a"], "sessionLayout": \#(value)}"#),
                mentioning: "sessionLayout")
        }
    }

    @Test func aBadDecoderIsRefused() {
        for value in [#""""#, #""Anthropic""#, #""a b""#, #""-x""#, "1", "[]"] {
            expectInvalid(
                """
                {"id": "a", "name": "A", "command": "a", "decoder": \(value),
                 "install": {"script": "install-a ${version}", "version": "1.2.3", "verify": "a --version"}}
                """, mentioning: "\"decoder\"")
        }
    }
}
