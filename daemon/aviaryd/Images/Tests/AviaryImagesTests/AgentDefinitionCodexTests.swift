import AviaryKit
import Foundation
import Testing

@testable import AviaryImages

// Codex as a second agent. The definition is the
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
                == "/usr/local/libexec/aviary-install-codex \(definition.install.version)")
        #expect(definition.rules == ["openai-responses", "openai-chatgpt"])
        #expect(definition.decoder == "openai-responses")
        #expect(definition.persist == ["~/.codex/sessions", "~/.aviary/task"])
        #expect(definition.context?.sift == .wrap)
        #expect(definition.context?.managedSettings == nil)
        let launch = try #require(definition.launch)
        #expect(launch.argv.first == "codex")
        #expect(definition.sessions == .codexRollouts)
        #expect(launch.skipPermissionsArgs == ["--ask-for-approval", "never"])
        #expect(launch.resumeArgs == ["resume", "{session}"])
        #expect(launch.continueArgs == ["resume", "--last"])
        #expect(launch.modelList == nil)
        #expect(
            definition.modelOptions.effortArguments("high")
                == ["-c", "model_reasoning_effort=high"])
        #expect(definition.modelOptions.modelArguments("gpt-x") == ["--model", "gpt-x"])
    }

    /// Security: Codex signs in with a pasted API key, or with the Mac's Codex
    /// sign-in file read for its access token only. It never names a Keychain item, a host
    /// command or the refresh token.
    @Test func codexWaysArePasteOrTheSignInFile() throws {
        let definition = try AgentDefinition.load(contentsOf: Self.codexURL)
        #expect(definition.credentials.map(\.slot) == ["openai", "openai-chatgpt"])
        let slot = definition.credentials[0]
        #expect(slot.hosts == ["api.openai.com"])
        #expect(slot.choices.map(\.id) == ["api-key", "gateway-key"])
        #expect(slot.choices[1].modelGateway == .init())
        #expect(slot.choices[1].launchArgs.joined().contains("{gateway}/v1"))
        let choice = slot.choices[0]
        #expect(choice.setup == .paste)
        #expect(choice.env == "OPENAI_API_KEY")
        #expect(choice.header == "Authorization")
        #expect(choice.format == "Bearer {secret}")
        // The API-key way alone sets the provider of api.openai.com.
        #expect(choice.launchArgs.contains("model_provider=\"aviary\""))
        let chatgpt = definition.credentials[1]
        #expect(chatgpt.hosts == ["chatgpt.com"])
        let file = try #require(chatgpt.choices.first)
        #expect(chatgpt.choices.count == 1)
        #expect(file.id == "chatgpt-mac")
        #expect(file.title == "Codex on this Mac (ChatGPT subscription)")
        #expect(
            file.hint
                == "Use the Codex sign-in of this Mac; Aviary reads it at each run start and "
                + "keeps no copy.")
        #expect(
            file.setup
                == .hostFile(AgentDefinition.allowedHostFiles[0], tokenPrefix: "eyJ"))
        // The gateway cannot check a compressed request body, so Codex sends it plain.
        #expect(file.launchArgs == ["-c", "features.enable_request_compression=false"])
        let raw = try String(contentsOf: Self.codexURL, encoding: .utf8)
        for word in ["hostKeychain", "hostCommand", "importFromHost", "refresh"] {
            #expect(!raw.contains(word), "codex.json names \(word)")
        }
    }

    /// The ChatGPT way must use Codex's own ChatGPT sign-in, so the launch arguments every
    /// way gets name no model provider; the other options stay, WebSockets off among them.
    @Test func theSharedLaunchArgumentsNameNoProvider() throws {
        let definition = try AgentDefinition.load(contentsOf: Self.codexURL)
        let argv = try #require(definition.launch).argv
        #expect(!argv.contains { $0.contains("model_provider") })
        #expect(!argv.contains { $0.contains("api.openai.com") })
        #expect(argv.contains("features.responses_websockets=false"))
        #expect(argv.contains("features.responses_websockets_v2=false"))
        #expect(argv.contains("analytics.enabled=false"))
        // The gateway refuses the server-side web_search tool, which Codex offers by default.
        #expect(argv.contains("web_search=\"disabled\""))
        let headless = try #require(definition.launch?.headless).argv
        #expect(headless.contains("web_search=\"disabled\""))
    }

    /// Security: the Keychain allowlist holds the Claude Code item only.
    @Test func theKeychainAllowlistHasExactlyOneItem() {
        #expect(
            AgentDefinition.allowedHostKeychainItems == [
                AgentDefinition.HostKeychainItem(
                    service: "Claude Code-credentials",
                    tokenPath: ["claudeAiOauth", "accessToken"],
                    expiresAtPath: ["claudeAiOauth", "expiresAt"])
            ])
    }

    /// Security: a definition that links to a Codex sign-in or its refresh token is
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

    // MARK: Prefixed effort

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

    /// `{model}` keeps the whole-element rule.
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
            mentioning: "launch.effortLevels[")
        let options = AgentModelOptions(
            effortArgs: ["-c", "k={effort}"], effortLevels: ["high --yolo", "high"])
        #expect(options.effortArguments("high --yolo") == nil)
        #expect(options.effortArguments("--yolo") == nil)
        #expect(options.effortArguments("high") == ["-c", "k=high"])
    }

    // MARK: sessions and decoder

    @Test func aDefinitionWithoutSessionsHasNone() throws {
        #expect(try decode(Self.json(launch: #"{"argv": ["a"]}"#)).sessions == nil)
    }

    @Test func badSessionsAreRefused() {
        for value in [
            #""x""#, "{}", #"{"root": "~/.a/s"}"#, #"{"root": "/a/s", "pattern": "{session}"}"#,
            #"{"root": "~/../s", "pattern": "{session}"}"#,
            #"{"root": "~/.a/s", "pattern": "{folder}"}"#,
            #"{"root": "~/.a/s", "pattern": "{session}", "extra": 1}"#,
        ] {
            expectInvalid(
                Self.json(launch: #"{"argv": ["a"]}, "sessions": \#(value)"#),
                mentioning: "sessions")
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
