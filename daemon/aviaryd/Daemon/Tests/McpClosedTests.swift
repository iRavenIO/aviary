import AviaryKit
import Foundation
import Testing

@testable import AviaryConfig
@testable import aviaryd

/// What the app is told about a way and a feature that a policy closes.
@Suite struct McpClosedTests {
    private func policy() throws -> PolicyDocument {
        let text = """
            schema: 1
            kind: Policy
            id: acme
            version: 4
            force:
              features:
                browser: false
              mcp:
                servers:
                  git:
                    way: "off"
            """
        let state = PolicySource.parse(
            Data(text.utf8), path: "/p/policy.yaml", source: .person, notices: [])
        guard case .active(let active) = state else {
            throw AviaryError(.internal, message: "\(state)")
        }
        return active.document
    }

    @Test func aForcedWayNamesThePolicyAndShowsItsValue() throws {
        let row = McpServerRow(name: "git", source: .project, transport: .stdio, way: .copy)
        let closed = DaemonAPI.closed(row, under: try policy())
        #expect(closed.way == .off && closed.policyId == "acme" && closed.policyVersion == 4)
        let other = McpServerRow(name: "web", source: .project, transport: .stdio, way: .copy)
        #expect(DaemonAPI.closed(other, under: try policy()) == other)
        #expect(DaemonAPI.closed(row, under: nil) == row)
    }

    @Test func aFeaturesFactsNameThePolicy() throws {
        let facts = ConfigKeyRows.facts(keys: ["features", "browser"], under: try policy())
        #expect(facts?.locked == true && facts?.policyId == "acme" && facts?.policyVersion == 4)
    }
}
