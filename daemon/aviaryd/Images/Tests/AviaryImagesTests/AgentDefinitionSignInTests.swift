import AviaryKit
import Foundation
import Testing

@testable import AviaryImages

// The definition's `credentials` block. The block names an environment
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
        id: String = "api-key", format: String = "{secret}", setup: String = #"{"paste": true}"#,
        extra: String = "", header: String = "x-api-key"
    ) -> String {
        """
        {"id": "\(id)", "title": "T", "env": "A_KEY", "header": "\(header)",
         "format": "\(format)", "setup": \(setup)\(extra)}
        """
    }

    private static func slot(
        hosts: String = #"["api.example.com"]"#, choices: [String], extra: String = ""
    ) -> String {
        """
        [{"slot": "anthropic",
            "schema": "\(hosts.contains("chatgpt.com") ? "openai-chatgpt" : "anthropic-messages")",
            "hosts": \(hosts), "choices": [\(choices.joined(separator: ","))]\(extra)}]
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

    @Test func bundledClaudeCodeHasItsWays() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("apps/Aviary/Resources/agents/claude-code.json")
        let definition = try AgentDefinition.load(contentsOf: url)
        #expect(definition.credentials.count == 1)
        let slot = try #require(definition.credentials.first)
        #expect(slot.slot == "anthropic")
        #expect(slot.hosts == ["api.anthropic.com"])
        #expect(
            slot.choices.map(\.id)
                == ["api-key", "subscription", "claude-code-mac", "gateway-key"])
        let gateway = slot.choices[3]
        #expect(gateway.env == "ANTHROPIC_AUTH_TOKEN" && gateway.setup == .paste)
        #expect(gateway.modelGateway == .init(variable: "ANTHROPIC_BASE_URL"))
        #expect(slot.choices.prefix(3).allSatisfy { $0.modelGateway == nil })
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
        // The link way, with the subscription's header and format.
        #expect(slot.choices[2].env == "CLAUDE_CODE_OAUTH_TOKEN")
        #expect(slot.choices[2].header == "authorization")
        #expect(slot.choices[2].format == "Bearer {secret}")
        #expect(
            slot.choices[2].setup
                == .hostKeychain(
                    AgentDefinition.allowedHostKeychainItems[0], tokenPrefix: "sk-ant-oat01-"))
    }

    // MARK: A link to a Keychain item of this Mac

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
        let definition = try decode(Self.json(credentials: Self.keychainSlot(Self.link())))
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

    // MARK: A.7: where the token of a link may go

    /// A slot with the one destination the Keychain item allows, unless a value is changed.
    private static func keychainSlot(
        _ setup: String, hosts: String = #"["api.anthropic.com"]"#,
        header: String = "authorization", format: String = "Bearer {secret}"
    ) -> String {
        slot(hosts: hosts, choices: [choice(format: format, setup: setup, header: header)])
    }

    private static func fileSlot(
        _ setup: String, hosts: String = #"["chatgpt.com"]"#,
        header: String = "Authorization", format: String = "Bearer {secret}"
    ) -> String {
        slot(hosts: hosts, choices: [choice(format: format, setup: setup, header: header)])
    }

    @Test func theHeaderOfALinkIsComparedWithoutCase() throws {
        _ = try decode(
            Self.json(credentials: Self.keychainSlot(Self.link(), header: "AUTHORIZATION")))
        _ = try decode(Self.json(credentials: Self.fileSlot(Self.file(), header: "authorization")))
    }

    /// Security: the Keychain token may go to its own host, header and format only.
    @Test func refusesTheKeychainItemForAnotherDestination() {
        let message = "may only be sent to api.anthropic.com in the header authorization"
        for hosts in [
            #"["evil.example.com"]"#, #"["api.anthropic.com", "evil.example.com"]"#,
            #"["x.api.anthropic.com"]"#, #"["API.anthropic.com"]"#, #"["chatgpt.com"]"#,
        ] {
            expectRefused(Self.keychainSlot(Self.link(), hosts: hosts), mentioning: message)
        }
        expectRefused(Self.keychainSlot(Self.link(), header: "x-api-key"), mentioning: message)
        expectRefused(Self.keychainSlot(Self.link(), format: "{secret}"), mentioning: message)
        expectRefused(
            Self.keychainSlot(Self.link(), format: "bearer {secret}"), mentioning: message)
    }

    /// Security: the token of the sign-in file may go to its own host, header and format only.
    @Test func refusesTheSignInFileForAnotherDestination() {
        let message = "may only be sent to chatgpt.com in the header Authorization"
        for hosts in [
            #"["evil.example.com"]"#, #"["chatgpt.com", "evil.example.com"]"#,
            #"["x.chatgpt.com"]"#, #"["api.anthropic.com"]"#,
        ] {
            expectRefused(Self.fileSlot(Self.file(), hosts: hosts), mentioning: message)
        }
        expectRefused(Self.fileSlot(Self.file(), header: "x-api-key"), mentioning: message)
        expectRefused(Self.fileSlot(Self.file(), format: "{secret}"), mentioning: message)
    }

    // MARK: A.7: the sign-in file of the VM as a form of a choice

    private static func signInFile(
        path: String = ".codex/auth.json", form: String = "openai-chatgpt-auth"
    ) -> String {
        #", "signInFile": {"path": "\#(path)", "form": "\#(form)"}"#
    }

    private static func withSignInFile(_ setup: String, _ extra: String) -> String {
        slot(
            hosts: #"["chatgpt.com"]"#,
            choices: [
                choice(
                    format: "Bearer {secret}", setup: setup, extra: extra,
                    header: "Authorization")
            ])
    }

    @Test func aSignInFileDecodes() throws {
        let definition = try decode(
            Self.json(credentials: Self.withSignInFile(Self.file(), Self.signInFile())))
        let file = try #require(definition.credentials[0].choices[0].signInFile)
        #expect(file.path == ".codex/auth.json")
    }

    /// Security: the file goes only with a way that reads a sign-in file of the Mac.
    @Test func refusesASignInFileWithoutAHostFile() {
        expectRefused(
            Self.withSignInFile(#"{"paste": true}"#, Self.signInFile()),
            mentioning: "goes only with \"setup.hostFile\"")
    }

    /// Security: the file stays below the agent's home.
    @Test func refusesASignInFileOutsideTheHome() {
        for path in [
            "../auth.json", ".codex/../../etc/passwd", "/etc/passwd", "~/.codex/auth.json", "",
            ".codex/",
        ] {
            expectRefused(
                Self.withSignInFile(Self.file(), Self.signInFile(path: path)),
                mentioning: "signInFile")
        }
    }

    @Test func refusesAnUnknownSignInFileForm() {
        expectRefused(
            Self.withSignInFile(Self.file(), Self.signInFile(form: "another-form")),
            mentioning: "signInFile")
    }

    /// Security: the token a command prints may go to its own host, header and format only.
    @Test func refusesTheHostCommandForAnotherDestination() {
        let setup = #"{"hostCommand": ["claude", "setup-token"], "tokenPrefix": "tok-1-"}"#
        let message = "may only be sent to api.anthropic.com in the header authorization"
        for hosts in [
            #"["evil.example.com"]"#, #"["api.anthropic.com", "evil.example.com"]"#,
        ] {
            expectRefused(Self.keychainSlot(setup, hosts: hosts), mentioning: message)
        }
        expectRefused(Self.keychainSlot(setup, header: "x-api-key"), mentioning: message)
        expectRefused(Self.keychainSlot(setup, format: "{secret}"), mentioning: message)
    }

    // MARK: A link to a sign-in file of this Mac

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
        let definition = try decode(Self.json(credentials: Self.fileSlot(Self.file())))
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
        let setup = #"{"hostCommand": ["claude", "setup-token"], "tokenPrefix": "tok-1-"}"#
        let definition = try decode(Self.json(credentials: Self.keychainSlot(setup)))
        #expect(
            definition.credentials[0].choices[0].setup
                == .hostCommand(argv: ["claude", "setup-token"], tokenPrefix: "tok-1-"))
    }

    /// Security: one way at a time, so a definition cannot say one and mean another.
    @Test func aSetupNamesExactlyOneWay() {
        for setup in [
            "{}", #"{"paste": false}"#, #"{"paste": true, "tokenPrefix": "tok-"}"#,
            #"{"paste": true, "hostCommand": ["tool"], "tokenPrefix": "tok-"}"#,
            #"{"paste": true, "hostKeychain": "x"}"#, #"{"paste": true, "tokenPath": "a"}"#,
            #"{"hostFile": "~/x", "hostCommand": ["tool"], "tokenPath": "a"}"#,
            #"{"hostCommand": ["tool"], "tokenPrefix": "tok-", "tokenPath": "a"}"#, #""paste""#,
        ] {
            expectRefused(
                Self.slot(choices: [Self.choice(setup: setup)]),
                mentioning: "credentials[0].choices[0].setup")
        }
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
        expectRefused(Self.slot(choices: [Self.choice(setup: setup)]), mentioning: "does not run")
    }

    @Test func refusesABadTokenPrefixAndArgv() {
        let short = #"{"hostCommand": ["claude", "setup-token"], "tokenPrefix": "ab"}"#
        expectRefused(Self.slot(choices: [Self.choice(setup: short)]), mentioning: "tokenPrefix")
        let empty = #"{"hostCommand": [], "tokenPrefix": "tok-1-"}"#
        expectRefused(Self.slot(choices: [Self.choice(setup: empty)]), mentioning: "hostCommand")
        let control = #"{"hostCommand": ["tool\n"], "tokenPrefix": "tok-1-"}"#
        expectRefused(Self.slot(choices: [Self.choice(setup: control)]), mentioning: "hostCommand")
    }

    /// Security: one command of a fixed list, never a free one.
    @Test func refusesAnyOtherHostCommand() {
        for argv in [
            #"["sh", "-c", "claude setup-token"]"#, #"["claude"]"#,
            #"["claude", "setup-token", "extra"]"#, #"["/usr/bin/claude", "setup-token"]"#,
            #"["Claude", "setup-token"]"#, "[]",
        ] {
            let setup = #"{"hostCommand": \#(argv), "tokenPrefix": "tok-1-"}"#
            expectRefused(
                Self.slot(choices: [Self.choice(setup: setup)]),
                mentioning: "names a command Aviary does not run")
        }
    }

    // MARK: launchArgs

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

    @Test func refusesABlankTitle() {
        let blank =
            #"{"id": "a", "title": "  ", "env": "OK", "header": "x", "format": "{secret}", "setup": {"paste": true}}"#
        expectRefused(Self.slot(choices: [blank]), mentioning: ".title")
    }

    @Test func refusesABadEnvAndHeader() {
        let env =
            #"{"id": "a", "title": "T", "env": "1BAD", "header": "x", "format": "{secret}", "setup": {"paste": true}}"#
        expectRefused(Self.slot(choices: [env]), mentioning: ".env")
        let header =
            #"{"id": "a", "title": "T", "env": "OK", "header": "x y", "format": "{secret}", "setup": {"paste": true}}"#
        expectRefused(Self.slot(choices: [header]), mentioning: ".header")
    }
}
