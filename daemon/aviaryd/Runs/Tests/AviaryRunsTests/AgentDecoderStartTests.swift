import AviaryImages
import AviaryKit
import Foundation
import Testing

@testable import AviaryRuns

/// Amendment C59: the run start refuses a definition whose `decoder` does not match its schema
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
        try DefinitionAgentCatalog(load: { _ in definition }).launch(agentId: "a")
    }

    @Test func aMatchingDecoderStarts() throws {
        let codex = Self.definition(rules: ["openai-responses"], decoder: "openai-responses")
        #expect(try Self.launch(codex).rules.map(\.id) == ["openai-responses"])
        let claude = Self.definition(rules: ["anthropic-messages"], decoder: "anthropic-messages")
        #expect(try Self.launch(claude).rules.count == 2)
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

    /// F2c: the launch carries the definition's session layout to the finder.
    @Test func theLaunchCarriesTheSessionLayout() throws {
        let codex = AgentDefinition(
            id: "a", name: "A", command: "a", install: Self.install,
            launch: .init(argv: ["codex"], sessionLayout: .codexRollouts))
        #expect(try Self.launch(codex).sessionLayout == .codexRollouts)
        let plain = Self.definition(rules: [], decoder: nil)
        #expect(try Self.launch(plain).sessionLayout == .claudeProjects)
        for layout in AgentDefinition.Launch.SessionLayout.allCases {
            #expect(DefinitionAgentCatalog.finderLayout(layout).rawValue == layout.rawValue)
        }
    }

    @Test func aDefinitionWithNoSchemaRuleNeedsNoDecoder() throws {
        let plain = Self.definition(rules: [], decoder: nil)
        #expect(try Self.launch(plain).rules.isEmpty)
    }
}
