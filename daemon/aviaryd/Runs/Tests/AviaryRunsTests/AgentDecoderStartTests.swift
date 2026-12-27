import AviaryImages
import AviaryKit
import Foundation
import Testing

@testable import AviaryRuns

/// The run start refuses a definition whose `decoder` does not match its schema
/// rules. The coordinator asks the catalog for the launch before any VM work, so the refusal
/// comes before a VM exists.
@Suite struct AgentDecoderStartTests {
    private static let install = AgentDefinition.Install(
        script: "x ${version}", version: "1.2.3", verify: "v")

    private static func definition(rules: [String], decoder: String?) -> AgentDefinition {
        AgentDefinition(
            id: "a", name: "A", command: "a", install: install, rules: rules, decoder: decoder)
    }

    private static func launch(_ definition: AgentDefinition) throws(AviaryError)
        -> RunAgentLaunch
    {
        try DefinitionAgentCatalog(load: { _ in definition }, rules: { BuiltInRulesTests.shipped })
            .launch(agentId: "a")
    }

    @Test func aMatchingDecoderStarts() throws {
        let codex = Self.definition(rules: ["openai-responses"], decoder: "openai-responses")
        #expect(try Self.launch(codex).rules.map(\.id) == ["openai-responses"])
        let claude = Self.definition(rules: ["anthropic-messages"], decoder: "anthropic-messages")
        #expect(try Self.launch(claude).rules.count == 4)
    }

    @Test func aDefinitionWithTheWrongDecoderIsRefused() {
        let wrong = Self.definition(rules: ["openai-responses"], decoder: "anthropic-messages")
        #expect(throws: AviaryError.self) { try Self.launch(wrong) }
        let swapped = Self.definition(rules: ["anthropic-messages"], decoder: "openai-responses")
        #expect(throws: AviaryError.self) { try Self.launch(swapped) }
    }

    @Test func aDefinitionWithNoDecoderForASchemaRuleIsRefused() {
        let none = Self.definition(rules: ["openai-responses"], decoder: nil)
        #expect(throws: AviaryError.self) { try Self.launch(none) }
    }

    /// The launch carries the definition's `sessions` to the finder.
    @Test func theLaunchCarriesTheSessions() throws {
        let codex = AgentDefinition(
            id: "a", name: "A", command: "a", install: Self.install,
            launch: .init(argv: ["codex"]), sessions: .codexRollouts)
        #expect(try Self.launch(codex).sessions == .codexRollouts)
        let plain = Self.definition(rules: [], decoder: nil)
        #expect(try Self.launch(plain).sessions == nil)
    }

    @Test func aDefinitionWithNoSchemaRuleNeedsNoDecoder() throws {
        let plain = Self.definition(rules: [], decoder: nil)
        #expect(try Self.launch(plain).rules.isEmpty)
    }
}
