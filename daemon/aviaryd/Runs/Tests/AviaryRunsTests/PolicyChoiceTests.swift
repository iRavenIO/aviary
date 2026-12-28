import AviaryConfig
import AviaryKit
import Testing

@testable import AviaryRuns

/// What the Mac puts in for a limited key without a value lies inside the limit.
@Suite struct PolicyChoiceTests {
    private static func policy(_ allow: String) throws -> PolicyDocument {
        try RunPolicyFailClosedTests.policy(#""allow": {\#(allow)}"#)
    }

    private static let mode = KeyPath(keys: "run", "network", "mode")
    private static let cpus = KeyPath(keys: "run", "vm", "cpus")
    private static let memory = KeyPath(keys: "run", "vm", "memory")

    @Test func aWordOutsideTheLimitGivesWayToTheFirstAllowedOne() throws {
        let policy = try Self.policy(#""run.network.mode": ["agent-mcp", "blocked"]"#)
        #expect(try PolicyChoice.word(policy, Self.mode, own: "allowlist") == "agent-mcp")
        #expect(try PolicyChoice.word(policy, Self.mode, own: "blocked") == "blocked")
        #expect(try PolicyChoice.word(nil, Self.mode, own: "allowlist") == "allowlist")
    }

    @Test func aNumberGoesDownToTheLimitOrTheRunIsRefused() throws {
        let most = try Self.policy(#""run.vm.cpus": {"max": 2}"#)
        #expect(try PolicyChoice.number(most, Self.cpus, want: 4) == 2)
        #expect(try PolicyChoice.number(most, Self.cpus, want: 1) == 1)
        let listed = try Self.policy(#""run.vm.cpus": [8, 1, 2]"#)
        #expect(try PolicyChoice.number(listed, Self.cpus, want: 4) == 2)
        let least = try Self.policy(#""run.vm.cpus": {"min": 6}"#)
        #expect(throws: AviaryError.self) {
            try PolicyChoice.number(least, Self.cpus, want: 4)
        }
    }

    @Test func aSizeGoesDownToTheLimitOrTheRunIsRefused() throws {
        let policy = try Self.policy(#""run.vm.memory": ["16GB", "4GB"]"#)
        let read: (String) -> UInt64? = { try? LiveRunConfigResolver.bytes(of: $0, limit: .max) }
        #expect(
            try PolicyChoice.size(policy, Self.memory, own: 8 << 30, bytes: read) == 4 << 30)
        #expect(throws: AviaryError.self) {
            try PolicyChoice.size(policy, Self.memory, own: 2 << 30, bytes: read)
        }
    }
}
