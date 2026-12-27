import Foundation
import Testing

@testable import AviaryKit

///
@Suite struct KeepRunningTypesTests {
    private static let old = """
        {"id": "r", "projectId": "p", "agentId": "a", "state": "running", "cwd": "/",
         "profile": "x"}
        """

    private static func summary(_ text: String) throws -> RunSummary {
        try JSONDecoder().decode(RunSummary.self, from: Data(text.utf8))
    }

    @Test func anOldReplyDecodes() throws {
        let summary = try Self.summary(Self.old)
        #expect(summary.keepRunning == nil && summary.restartRule == nil)
    }

    @Test func anUnknownRuleReadsAsAbsent() throws {
        let text = String(Self.old.dropLast()) + #", "keepRunning": true, "restartRule": "x"}"#
        let summary = try Self.summary(text)
        #expect(summary.keepRunning == true && summary.restartRule == nil)
        var request = StartRunRequest(
            agentId: "a", projectRoot: "/", workingFolder: "/", restart: .never)
        #expect(request.restartRule == .never)
        request.restart = "x"
        #expect(request.restartRule == nil)
    }
}
