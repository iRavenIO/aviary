import AviaryKit
import Foundation
import Testing

@testable import AviaryImages

// The definition's `credentials` block (wave 14 ruling N1). The block names an environment
// variable, a header and a host command, so a definition is the boundary: every refusal is a
// negative test.

@Suite struct AgentDefinitionSignInTests {
    private static func json(credentials: String?) -> String {
        let block = credentials.map { ", \"credentials\": \($0)" } ?? ""
        return """
            {"id": "a", "name": "A", "command": "a",
             "install": {"script": "install-a ${version}", "version": "1.2.3", "verify": "a --version"}\(block)}
            """
    }

    private static func choice(
        id: String = "api-key", format: String = "{secret}", setup: String = "\"paste\"",
        extra: String = ""
    ) -> String {
        """
        {"id": "\(id)", "title": "T", "env": "A_KEY", "header": "x-api-key",
         "format": "\(format)", "setup": \(setup)\(extra)}
        """
    }

    private static func slot(
        hosts: String = #"["api.example.com"]"#, choices: [String], extra: String = ""
    ) -> String {
        """
        [{"slot": "anthropic", "hosts": \(hosts), "choices": [\(choices.joined(separator: ","))]\(extra)}]
        """
    }

    private func decode(_ json: String) throws -> AgentDefinition {
        try AgentDefinition.decode(Data(json.utf8))
    }

    private func expectRefused(_ credentials: String, mentioning text: String) {
        do {
            _ = try decode(Self.json(credentials: credentials))
            Issue.record("decoded, but it should be refused: \(credentials)")
        } catch let error as AviaryError {
            #expect(error.code == .internal)
            #expect(error.message.contains(text), "message: \(error.message)")
        } catch {
            Issue.record("unexpected error \(error)")
        }
    }

    @Test func bundledClaudeCodeHasThreeWays() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("apps/Aviary/Resources/agents/claude-code.json")
        let definition = try AgentDefinition.load(contentsOf: url)
        #expect(definition.credentials.count == 1)
        let slot = try #require(definition.credentials.first)
        #expect(slot.slot == "anthropic")
        #expect(slot.hosts == ["api.anthropic.com"])
        #expect(slot.choices.map(\.id) == ["api-key", "subscription", "claude-code-mac"])
        #expect(slot.choices[0].env == "ANTHROPIC_API_KEY")
        #expect(slot.choices[0].format == "{secret}")
        #expect(slot.choices[0].setup == .paste)
        #expect(slot.choices[1].env == "CLAUDE_CODE_OAUTH_TOKEN")
        #expect(slot.choices[1].header == "authorization")
        #expect(slot.choices[1].format == "Bearer {secret}")
        #expect(
            slot.choices[1].setup
                == .hostCommand(argv: ["claude", "setup-token"], tokenPrefix: "sk-ant-oat01-"))
        #expect(slot.choices.allSatisfy { $0.hint != nil })
        // Premium plan ruling G5: the link way, with the subscription's header and format.
        #expect(slot.choices[2].env == "CLAUDE_CODE_OAUTH_TOKEN")
        #expect(slot.choices[2].header == "authorization")
        #expect(slot.choices[2].format == "Bearer {secret}")
        #expect(
            slot.choices[2].setup
                == .hostKeychain(
                    AgentDefinition.allowedHostKeychainItems[0], tokenPrefix: "sk-ant-oat01-"))
    }

    // MARK: Ruling G5: a link to a Keychain item of this Mac

    private static func link(
        service: String = "Claude Code-credentials",
        token: String = "claudeAiOauth.accessToken",
        expiresAt: String = "claudeAiOauth.expiresAt", extra: String = ""
    ) -> String {
        """
        {"hostKeychain": "\(service)", "tokenPath": "\(token)", "expiresAtPath": "\(expiresAt)",
         "tokenPrefix": "sk-ant-oat01-"\(extra)}
        """
    }

    @Test func theAllowedLinkDecodes() throws {
        let definition = try decode(
            Self.json(credentials: Self.slot(choices: [Self.choice(setup: Self.link())])))
        #expect(
            definition.credentials[0].choices[0].setup
                == .hostKeychain(
                    AgentDefinition.HostKeychainItem(
                        service: "Claude Code-credentials",
                        tokenPath: ["claudeAiOauth", "accessToken"],
                        expiresAtPath: ["claudeAiOauth", "expiresAt"]),
                    tokenPrefix: "sk-ant-oat01-"))
    }

    /// Security: a definition may not link to another program's Keychain item. The error does
    /// not quote the service.
    @Test func refusesAnotherService() {
        for service in [
            "Chrome Safe Storage", "claude code-credentials", "Claude Code-credentials ",
        ] {
            expectRefused(
                Self.slot(choices: [Self.choice(setup: Self.link(service: service))]),
                mentioning: "does not read")
            do {
                _ = try decode(
                    Self.json(
                        credentials: Self.slot(
                            choices: [Self.choice(setup: Self.link(service: service))])))
            } catch let error as AviaryError {
                #expect(!error.message.contains(service))
            } catch {}
        }
    }

    /// Security: a definition may not point the token or the expiry at another field, above all
    /// the refresh token.
    @Test func refusesAnotherField() {
        for setup in [
            Self.link(token: "claudeAiOauth.refreshToken"),
            Self.link(expiresAt: "claudeAiOauth.refreshToken"),
            Self.link(token: "claudeAiOauth"),
            Self.link(token: "claudeAiOauth.accessToken.x"),
        ] {
            expectRefused(
                Self.slot(choices: [Self.choice(setup: setup)]), mentioning: "does not read")
        }
        expectRefused(
            Self.slot(choices: [Self.choice(setup: Self.link(extra: #", "argv": ["x"]"#))]),
            mentioning: "argv")
        expectRefused(
            Self.slot(
                choices: [
                    Self.choice(
                        setup:
                            #"{"hostKeychain": "Claude Code-credentials", "tokenPrefix": "sk-ant-oat01-"}"#
                    )
                ]),
            mentioning: "tokenPath")
    }

    // MARK: Stage F: a link to a sign-in file of this Mac

    private static func file(
        path: String = "~/.codex/auth.json", token: String = "tokens.access_token",
        account: String? = "tokens.account_id", extra: String = ""
    ) -> String {
        let accountKey = account.map { #", "accountPath": "\#($0)""# } ?? ""
        return """
            {"hostFile": "\(path)", "tokenPath": "\(token)"\(accountKey), "tokenPrefix": "eyJ"\(extra)}
            """
    }

    @Test func theAllowedFileDecodes() throws {
        let definition = try decode(
            Self.json(credentials: Self.slot(choices: [Self.choice(setup: Self.file())])))
        #expect(
            definition.credentials[0].choices[0].setup
                == .hostFile(
                    AgentDefinition.HostFileItem(
                        path: "~/.codex/auth.json", tokenPath: ["tokens", "access_token"],
                        accountPath: ["tokens", "account_id"]),
                    tokenPrefix: "eyJ"))
        #expect(AgentDefinition.allowedHostFiles.count == 1)
    }

    /// Security: a definition may not name any other file of the Mac. The error does not quote
    /// the path.
    @Test func refusesAnotherFile() {
        for path in [
            "~/.ssh/id_ed25519", "~/.codex/auth.json ", "~/.codex/../.ssh/id_rsa",
            "/Users/x/.codex/auth.json", "~/.codex/config.toml", ".codex/auth.json",
            "~/.CODEX/auth.json",
        ] {
            let block = Self.slot(choices: [Self.choice(setup: Self.file(path: path))])
            expectRefused(block, mentioning: "does not read")
            do {
                _ = try decode(Self.json(credentials: block))
            } catch let error as AviaryError {
                #expect(!error.message.contains(path))
            } catch {}
        }
    }

    /// Security: the token and the account may not point at another field, above all the
    /// refresh token, and the account path may not be left out or changed.
    @Test func refusesAnotherFileField() {
        for setup in [
            Self.file(token: "tokens.refresh_token"),
            Self.file(token: "tokens.id_token"),
            Self.file(token: "tokens"),
            Self.file(account: "tokens.refresh_token"),
            Self.file(account: nil),
            Self.file(token: "tokens.access_token.x"),
        ] {
            expectRefused(
                Self.slot(choices: [Self.choice(setup: setup)]), mentioning: "does not read")
        }
        expectRefused(
            Self.slot(
                choices: [Self.choice(setup: Self.file(extra: #", "expiresAtPath": "x.y""#))]),
            mentioning: "expiresAtPath")
        expectRefused(
            Self.slot(choices: [Self.choice(setup: #"{"hostFile": "~/.codex/auth.json"}"#)]),
            mentioning: "tokenPath")
        expectRefused(
            Self.slot(
                choices: [
                    Self.choice(
                        setup:
                            #"{"hostFile": "~/.codex/auth.json", "tokenPath": "tokens.access_token", "accountPath": "tokens.account_id", "tokenPrefix": "e"}"#
                    )
                ]),
            mentioning: "tokenPrefix")
    }

    @Test func noBlockGivesAnEmptyList() throws {
        #expect(try decode(Self.json(credentials: nil)).credentials.isEmpty)
    }

    @Test func aHostCommandDecodes() throws {
        let setup = #"{"hostCommand": ["tool", "login"], "tokenPrefix": "tok-1-"}"#
        let definition = try decode(
            Self.json(credentials: Self.slot(choices: [Self.choice(setup: setup)])))
        #expect(
            definition.credentials[0].choices[0].setup
                == .hostCommand(argv: ["tool", "login"], tokenPrefix: "tok-1-"))
    }

    @Test func refusesABadId() {
        expectRefused(
            Self.slot(choices: [Self.choice(id: "Api_Key")]),
            mentioning: "credentials[0].choices[0].id")
        expectRefused(
            Self.slot(choices: [Self.choice(id: String(repeating: "a", count: 33))]),
            mentioning: ".id")
    }

    @Test func refusesADuplicateId() {
        expectRefused(Self.slot(choices: [Self.choice(), Self.choice()]), mentioning: "twice")
    }

    @Test func refusesAFormatWithoutTheSecret() {
        expectRefused(Self.slot(choices: [Self.choice(format: "Bearer")]), mentioning: ".format")
        expectRefused(
            Self.slot(choices: [Self.choice(format: "{secret}{secret}")]), mentioning: ".format")
    }

    @Test func refusesAProgramWithASlash() {
        let setup = #"{"hostCommand": ["/bin/tool"], "tokenPrefix": "tok-1-"}"#
        expectRefused(Self.slot(choices: [Self.choice(setup: setup)]), mentioning: "bare program")
    }

    @Test func refusesABadTokenPrefixAndArgv() {
        let short = #"{"hostCommand": ["tool"], "tokenPrefix": "ab"}"#
        expectRefused(Self.slot(choices: [Self.choice(setup: short)]), mentioning: "tokenPrefix")
        let empty = #"{"hostCommand": [], "tokenPrefix": "tok-1-"}"#
        expectRefused(Self.slot(choices: [Self.choice(setup: empty)]), mentioning: "hostCommand")
        let control = #"{"hostCommand": ["tool\n"], "tokenPrefix": "tok-1-"}"#
        expectRefused(Self.slot(choices: [Self.choice(setup: control)]), mentioning: "hostCommand")
    }

    // MARK: launchArgs (next version plan, F4)

    @Test func launchArgsDecodeAndDefaultToNone() throws {
        let extra = #", "launchArgs": ["-c", "model_provider=\"x\""]"#
        let definition = try decode(
            Self.json(
                credentials: Self.slot(choices: [
                    Self.choice(extra: extra), Self.choice(id: "other"),
                ])))
        let choices = definition.credentials[0].choices
        #expect(choices[0].launchArgs == ["-c", "model_provider=\"x\""])
        #expect(choices[1].launchArgs.isEmpty)
    }

    @Test func refusesBadLaunchArgs() {
        for bad in [
            #""-c""#, #"[1]"#, #"[""]"#, #"["a\u0007"]"#,
            "[" + Array(repeating: #""a""#, count: 17).joined(separator: ",") + "]",
            #"[""# + String(repeating: "a", count: 1025) + #""]"#,
        ] {
            expectRefused(
                Self.slot(choices: [Self.choice(extra: #", "launchArgs": "# + bad)]),
                mentioning: "launchArgs")
        }
    }

    @Test func refusesAnUnknownKey() {
        expectRefused(
            Self.slot(choices: [Self.choice(extra: #", "color": "red""#)]), mentioning: "color")
        expectRefused(
            Self.slot(choices: [Self.choice()], extra: #", "mode": 1"#), mentioning: "mode")
    }

    @Test func refusesMoreThanEightChoices() {
        let many = (0..<9).map { Self.choice(id: "way-\($0)") }
        expectRefused(Self.slot(choices: many), mentioning: "choices")
        #expect(throws: Never.self) {
            _ = try self.decode(
                Self.json(
                    credentials: Self.slot(choices: (0..<8).map { Self.choice(id: "way-\($0)") })))
        }
    }

    @Test func refusesEmptyHostsAndNoChoices() {
        expectRefused(Self.slot(hosts: "[]", choices: [Self.choice()]), mentioning: "hosts")
        expectRefused(Self.slot(choices: []), mentioning: "choices")
    }

    @Test func refusesABadEnvAndHeader() {
        let env =
            #"{"id": "a", "title": "T", "env": "1BAD", "header": "x", "format": "{secret}", "setup": "paste"}"#
        expectRefused(Self.slot(choices: [env]), mentioning: ".env")
        let header =
            #"{"id": "a", "title": "T", "env": "OK", "header": "x y", "format": "{secret}", "setup": "paste"}"#
        expectRefused(Self.slot(choices: [header]), mentioning: ".header")
    }
}
