import AviaryKit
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

/// Review of group 1, points b and d, and task J4.
@Suite struct AgentMcpReservedTests {
    @Test func theLoopbackRulePrefixIsReserved() {
        let reserved = GatewayRule(id: "mac-loopback-3845", host: "api.example.com")
        #expect(throws: GatewayWireError.self) { try GatewayWire.frame(.allowRule(reserved)) }
        #expect(throws: GatewayWireError.self) {
            try GatewayWire.frame(.setMode(mode: .allowlist, agentRules: [reserved]))
        }
        #expect(throws: GatewayWireError.self) {
            try GatewayWire.frame(
                .start(GatewayStart(mode: .allowlist, policy: GatewayPolicy(rules: [reserved]))))
        }
        #expect(throws: AviaryError.self) {
            try AllowRules.gatewayRule(ConfigRule(host: "api.example.com", id: "mac-loopback-1"))
        }
        #expect(throws: Never.self) {
            try GatewayWire.frame(
                .allowRule(GatewayRule(id: "mac-loop", host: "api.example.com")))
        }
    }

    @Test func systemPortsAreRefused() {
        for port in [1, 22, 80, 1023] {
            #expect(throws: GatewayWireError.self, "\(port)") {
                try GatewayWire.frame(
                    .setMode(
                        mode: .agentMcp, agentRules: [], mcp: GatewayMcp(loopbackPorts: [port])))
            }
        }
        #expect(throws: Never.self) {
            try GatewayWire.frame(
                .setMode(mode: .agentMcp, agentRules: [], mcp: GatewayMcp(loopbackPorts: [1024])))
        }
    }

    @Test func theMcpSetTravelsOnlyInAgentMcp() {
        let mcp = GatewayMcp(ruleIds: ["mcp-docs", "gone"], loopbackPorts: [3845])
        let rules = GatewayModeRules(
            allowlist: [GatewayRule(id: "agent", host: "a.example.com")], mcp: mcp)
        #expect(rules.mcp(for: .agentMcp) == mcp)
        for mode in [GatewayMode.allowlist, .open, .blocked] {
            #expect(rules.mcp(for: mode) == GatewayMcp())
        }
        func plan(_ mode: GatewayMode) -> GatewayPlan {
            GatewayPlan(
                runID: "run-1", mode: mode,
                rules: [
                    GatewayRule(id: "agent", host: "a.example.com"),
                    GatewayRule(id: "mcp-docs", host: "docs.example.com"),
                ],
                macAddress: "02:00:00:00:00:01", helpersFolder: URL(fileURLWithPath: "/tmp"),
                sandboxFolder: URL(fileURLWithPath: "/tmp"),
                rulesFolder: URL(fileURLWithPath: "/tmp"),
                modeRules: rules)
        }
        // An id the plan's rules do not hold is left out.
        #expect(
            plan(.agentMcp).start.mcp == GatewayMcp(ruleIds: ["mcp-docs"], loopbackPorts: [3845]))
        #expect(plan(.blocked).start.mcp == GatewayMcp())
        #expect(plan(.allowlist).start.mcp == GatewayMcp())
    }
}
