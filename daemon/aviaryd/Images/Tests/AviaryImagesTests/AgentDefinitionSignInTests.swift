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

    @Test func bundledClaudeCodeHasTwoWays() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("apps/Aviary/Resources/agents/claude-code.json")
        let definition = try AgentDefinition.load(contentsOf: url)
        #expect(definition.credentials.count == 1)
        let slot = try #require(definition.credentials.first)
        #expect(slot.slot == "anthropic")
        #expect(slot.hosts == ["api.anthropic.com"])
        #expect(slot.choices.map(\.id) == ["api-key", "subscription"])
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
