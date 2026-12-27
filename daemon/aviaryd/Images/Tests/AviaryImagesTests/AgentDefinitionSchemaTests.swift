import Foundation
import Testing

@testable import AviaryImages
@testable import AviaryKit

// The slot's `schema`: the floor of `ModelSchemas` holds for every definition.

@Suite struct AgentDefinitionSchemaTests {
    private static func definition(
        _ replace: String, with text: String
    ) throws -> AgentDefinition {
        let shipped = try String(contentsOf: AgentDefinitionTests.bundledURL, encoding: .utf8)
        #expect(shipped.contains(replace))
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("schema-definition-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(shipped.replacingOccurrences(of: replace, with: text).utf8).write(to: url)
        return try AgentDefinition.load(contentsOf: url)
    }

    private static let shipped = #""slot": "anthropic", "schema": "anthropic-messages", "#

    @Test func theShippedSlotNamesItsSchema() throws {
        let made = try Self.definition(Self.shipped, with: Self.shipped)
        #expect(made.credentials.map(\.schema) == ["anthropic-messages"])
    }

    /// Security negative test: a slot of the fixed list cannot drop, weaken or invent a schema,
    /// and another name for the slot does not free its host.
    @Test func aSlotOfTheFixedListKeepsItsSchema() {
        for given in [
            #""slot": "anthropic", "#,
            #""slot": "anthropic", "schema": "anthropic-count-tokens", "#,
            #""slot": "anthropic", "schema": "openai-responses", "#,
            #""slot": "anthropic", "schema": "no-such-schema", "#,
            #""slot": "mine", "#,
            #""slot": "mine", "schema": "openai-responses", "#,
        ] {
            let error = #expect(throws: AviaryError.self, "\(given)") {
                _ = try Self.definition(Self.shipped, with: given)
            }
            #expect(error?.message.contains("credentials[0].schema") == true, "\(given)")
        }
    }

    /// The name goes into the texts of the MCP sources: at the limit they are valid, over it
    /// the definition is refused.
    @Test func theNameIsNoLongerThanTheMcpTextsCanCarry() throws {
        let shipped = try Self.definition(Self.shipped, with: Self.shipped)
        let old = #""name": "\#(shipped.name)""#
        let euros = McpLimits.maxAgentNameBytes / 3
        let goods = [
            String(repeating: "a", count: 64), String(repeating: "\u{20AC}", count: euros),
        ]
        for good in goods {
            let made = try Self.definition(old, with: #""name": "\#(good)""#)
            for file in McpSourceAllowed.files {
                #expect(McpSourceInfo(file: file, agentName: made.name).isValid)
            }
        }
        for bad in [
            String(repeating: "a", count: 65), String(repeating: "\u{20AC}", count: euros + 1),
        ] {
            let error = #expect(throws: AviaryError.self) {
                _ = try Self.definition(old, with: #""name": "\#(bad)""#)
            }
            #expect(error?.message.contains("name") == true)
        }
    }

    /// A destination is compared with every host of the slot and of the fixed list.
    @Test func aDestinationIsFoundByAnyHost() {
        for hosts in [["example.com", "chatgpt.com"], ["CHATGPT.com", "example.com"]] {
            let fixed = ModelSchemas.fixed(slot: "mine", hosts: hosts)
            #expect(fixed.map(\.slot) == ["openai-chatgpt"])
            #expect(ModelSchemas.floors(slot: "mine", hosts: hosts) == ["openai-chatgpt"])
        }
        let destinations = ModelSchemas.fixedSlots.map(\.hosts)
        #expect(destinations.contains(SignInAllowed.signInFileToken.hosts))
        #expect(destinations.contains(SignInAllowed.keychainToken.hosts))
    }
}
