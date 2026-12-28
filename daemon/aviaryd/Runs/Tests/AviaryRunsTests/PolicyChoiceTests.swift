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

    @Test func aNumberIsTheLargestAllowedUpToItsOwnElseTheSmallest() throws {
        let cases: [(allow: String, want: Int?, value: Int?)] = [
            (#"{"max": 2}"#, 4, 2), (#"{"max": 2}"#, 1, 1), ("[8, 1, 2]", 4, 2),
            (#"{"min": 6}"#, 4, 6), ("[8]", 4, 8), ("[4.0]", 8, 4),
            ("[180, 240]", 120, 180), (#"{"min": 180}"#, 120, 180), (#"{"min": 180}"#, nil, nil),
        ]
        for (allow, want, value) in cases {
            let policy = try Self.policy(#""run.vm.cpus": \#(allow)"#)
            #expect(try PolicyChoice.number(policy, Self.cpus, want: want) == value, "\(allow)")
        }
        let none = try Self.policy(#""run.vm.cpus": {"max": 0}"#)
        #expect(throws: AviaryError.self) {
            try PolicyChoice.number(none, Self.cpus, want: 4)
        }
    }

    @Test func aSizeIsTheLargestAllowedUpToItsOwnElseTheSmallest() throws {
        let policy = try Self.policy(#""run.vm.memory": ["24GB", "16GB"]"#)
        let most: UInt64 = 20 << 30
        let read: (String) -> UInt64? = { try? LiveRunConfigResolver.bytes(of: $0, limit: most) }
        #expect(
            try PolicyChoice.size(policy, Self.memory, own: 8 << 30, bytes: read) == 16 << 30)
        #expect(throws: AviaryError.self) {
            try PolicyChoice.size(policy, Self.memory, own: 8 << 30) { _ in nil }
        }
    }
}
