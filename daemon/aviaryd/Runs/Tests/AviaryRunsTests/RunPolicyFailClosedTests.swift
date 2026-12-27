import AviaryConfig
import AviaryKit
import Foundation
import Testing

@testable import AviaryRuns

/// A run's `failClosed` follows the policy, not only the Project file.
@Suite struct RunPolicyFailClosedTests {
    static func policy(_ sections: String) throws -> PolicyDocument {
        let text =
            #"{"schema": 1, "kind": "Policy", "id": "acme", "version": 7, "# + sections + "}"
        // JSON is YAML, so the YAML pass reads it.
        guard
            case .document(let document) = YAMLPass.run(
                Data(text.utf8), fileURL: URL(fileURLWithPath: "/test/policy.yaml"))
        else {
            Issue.record("the policy text is not YAML")
            throw CancellationError()
        }
        let parsed = PolicyDocument.parse(document)
        #expect(parsed.diagnostics.isEmpty)
        return try #require(parsed.document)
    }

    static let projectOff = ConfigNode(
        .bool(false), mark: SourceMark(file: "/p", line: 1, column: 1))

    @Test func aForcedFailClosedBeatsTheProjectFile() throws {
        let policy = try Self.policy(#""force": {"failClosed": true}"#)
        #expect(LiveRunConfigResolver.failClosed(project: Self.projectOff, policy: policy))
    }

    @Test func aProjectValueOutsideTheAllowedSetGivesWay() throws {
        let policy = try Self.policy(#""allow": {"failClosed": [true]}"#)
        #expect(LiveRunConfigResolver.failClosed(project: Self.projectOff, policy: policy))
    }

    @Test func withoutAProjectValueThePolicyDefaultApplies() throws {
        let policy = try Self.policy(#""defaults": {"failClosed": false}"#)
        #expect(!LiveRunConfigResolver.failClosed(project: nil, policy: policy))
    }

    @Test func withoutAPolicyTheProjectFileDecides() {
        #expect(!LiveRunConfigResolver.failClosed(project: Self.projectOff, policy: nil))
        #expect(LiveRunConfigResolver.failClosed(project: nil, policy: nil))
    }
}
