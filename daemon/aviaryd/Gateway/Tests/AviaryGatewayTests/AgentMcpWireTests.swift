import Foundation
import Testing

@testable import AviaryGateway

/// Amendment C71 (task J5): the MCP rule ids and Mac loopback ports of mode `agent-mcp` on the
/// `start` and `set-mode` frames.
@Suite struct AgentMcpWireTests {
    private static func body(_ message: GatewayControl) throws -> String {
        String(decoding: try GatewayWire.frame(message).bytes.dropFirst(4), as: UTF8.self)
    }

    private static let rules = [
        GatewayRule(id: "agent", host: "api.example.com"),
        GatewayRule(id: "mcp", host: "mcp.example.com"),
    ]

    @Test func theFieldsTravelOnlyWhenSet() throws {
        let mcp = GatewayMcp(ruleIds: ["mcp"], loopbackPorts: [3845, 8080])
        let setMode = try Self.body(.setMode(mode: .agentMcp, agentRules: [], mcp: mcp))
        #expect(
            setMode
                == #"{"version":1,"type":"set-mode","body":{"mode":"agent-mcp","agentRules":[],"#
                + #""mcpRuleIds":["mcp"],"loopbackPorts":[3845,8080]}}"#)
        let start = try Self.body(
            .start(
                GatewayStart(
                    mode: .agentMcp, policy: GatewayPolicy(rules: Self.rules),
                    agentRuleIds: ["agent"], mcp: mcp)))
        #expect(
            start.hasSuffix(
                #""agentRuleIds":["agent"],"mcpRuleIds":["mcp"],"loopbackPorts":[3845,8080]}}"#))
        // Without them the frames are as before.
        #expect(!(try Self.body(.setMode(mode: .blocked, agentRules: []))).contains("mcp"))
        #expect(
            !(try Self.body(
                .start(GatewayStart(mode: .allowlist, policy: GatewayPolicy(rules: Self.rules)))))
                .contains("loopbackPorts"))
    }

    @Test func badFieldsAreRefusedBeforeTheyAreSent() {
        let bad: [String: GatewayControl] = [
            "ports in another mode": .setMode(
                mode: .blocked, agentRules: [], mcp: GatewayMcp(loopbackPorts: [3845])),
            "ids in another mode": .start(
                GatewayStart(
                    mode: .allowlist, policy: GatewayPolicy(rules: Self.rules),
                    mcp: GatewayMcp(ruleIds: ["mcp"]))),
            "an id the policy does not hold": .start(
                GatewayStart(
                    mode: .agentMcp, policy: GatewayPolicy(rules: Self.rules),
                    mcp: GatewayMcp(ruleIds: ["nothing"]))),
            "a duplicate id": .setMode(
                mode: .agentMcp, agentRules: [], mcp: GatewayMcp(ruleIds: ["mcp", "mcp"])),
            "port 0": .setMode(
                mode: .agentMcp, agentRules: [], mcp: GatewayMcp(loopbackPorts: [0])),
            "port 65536": .setMode(
                mode: .agentMcp, agentRules: [], mcp: GatewayMcp(loopbackPorts: [65536])),
            "a duplicate port": .setMode(
                mode: .agentMcp, agentRules: [], mcp: GatewayMcp(loopbackPorts: [80, 80])),
            "too many ports": .setMode(
                mode: .agentMcp, agentRules: [],
                mcp: GatewayMcp(loopbackPorts: Array(1...(GatewayWire.maxLoopbackPorts + 1)))),
        ]
        for (name, message) in bad {
            #expect(throws: GatewayWireError.self, "\(name)") { try GatewayWire.frame(message) }
        }
    }
}
