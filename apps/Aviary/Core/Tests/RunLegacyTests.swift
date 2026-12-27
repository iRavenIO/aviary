import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

@Suite struct RunLegacyTests {
    private func summary(_ state: RunState, head: String?) -> RunSummary {
        RunSummary(
            id: "run_1", projectId: "p", agentId: "claude-code", state: state, cwd: "/w",
            profile: "default", chainHead: head)
    }

    @Test func anEndedRunWithNoChainHeadIsLegacy() {
        for state in [RunState.completed, .failed, .interrupted] {
            #expect(RunLegacy.isLegacy(summary(state, head: nil)))
        }
    }

    @Test func aChainedRunIsNotLegacy() {
        for state in RunState.allCases {
            #expect(!RunLegacy.isLegacy(summary(state, head: "sha384:ab")))
        }
    }

    @Test func aRunThatHasNotEndedIsNotLegacy() {
        for state in [RunState.queued, .starting, .running, .paused] {
            #expect(!RunLegacy.isLegacy(summary(state, head: nil)))
        }
    }

    @Test func theChainHeadTravelsInTheSummaryAndAnOldReplyHasNone() throws {
        let with = summary(.completed, head: "sha384:ab")
        let decoded = try JSONDecoder().decode(RunSummary.self, from: JSONEncoder().encode(with))
        #expect(decoded.chainHead == "sha384:ab")
        var object = try #require(
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(with)) as? [String: Any])
        object["chainHead"] = nil
        let old = try JSONDecoder().decode(
            RunSummary.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(old.chainHead == nil)
        #expect(RunLegacy.isLegacy(old))
    }
}
