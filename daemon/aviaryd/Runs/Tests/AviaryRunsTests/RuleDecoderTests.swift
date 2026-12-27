import AviaryGateway
import AviaryImages
import AviaryKit
import Foundation
import Testing

@testable import AviaryRuns

/// The decoder a rule names and the schema a slot names.
@Suite struct RuleDecoderTests {
    private static func rules(_ extra: String) throws -> BuiltInRules {
        let text = """
            {"mine": [{"id": "mine", "host": "api.example.com", "methods": ["POST"],
              "paths": ["/v1/chat"], "credential": "mine"\(extra)}]}
            """
        return try BuiltInRules.parse(Data(text.utf8), file: URL(fileURLWithPath: "/rules.json"))
    }

    @Test func aRuleWithoutADecoderIsNotDecoded() throws {
        let table = try Self.rules("")
        #expect(table.decoders.isEmpty)
        #expect(
            AgentRules.undecodedHosts(ruleIds: ["mine"], from: table) == ["api.example.com"])
        #expect(AgentRules.notDecodedNote(["api.example.com"]).contains("not decoded"))
        #expect(!ModelSchemas.folds(decoder: nil))
    }

    /// Security negative test: an unknown decoder, a decoder without its schema, a schema
    /// without its decoder and an unknown schema are refused.
    @Test func aDecoderThatDoesNotFitIsRefused() {
        for extra in [
            #", "decoder": "chat-completions""#,
            #", "decoder": 1"#,
            #", "decoder": "openai-responses""#,
            #", "schema": "openai-responses""#,
            #", "schema": "openai-responses", "decoder": "anthropic-messages""#,
            #", "schema": "no-such-schema""#,
        ] {
            #expect(throws: AviaryError.self, "\(extra)") { _ = try Self.rules(extra) }
        }
    }

    /// Security negative test: a rule that sends the slot's key with a body has its schema.
    @Test func aRuleOfTheSlotWithoutItsSchemaIsRefused() throws {
        let slot = AgentDefinition.SignInSlot(
            slot: "mine", hosts: ["api.example.com"], choices: [], schema: "openai-responses")
        let table = try Self.rules("")
        #expect(
            AgentRules.slotSchemaProblem(slots: [slot], ruleIds: ["mine"], from: table) != nil)
        let good = try Self.rules(#", "schema": "openai-responses", "decoder": "openai-responses""#)
        #expect(
            AgentRules.slotSchemaProblem(slots: [slot], ruleIds: ["mine"], from: good) == nil)
    }
}
