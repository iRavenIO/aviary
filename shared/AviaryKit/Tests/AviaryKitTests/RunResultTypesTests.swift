import Foundation
import Testing

@testable import AviaryKit

///
@Suite struct RunResultTypesTests {
    private static let request = StartRunRequest(
        agentId: "a", projectRoot: "/", workingFolder: "/", prompt: RunPrompt("t"),
        interaction: .nobody, life: .task)

    private static func text(_ request: StartRunRequest) throws -> String {
        String(decoding: try JSONEncoder().encode(request), as: UTF8.self)
    }

    @Test func theWordsAreThoseOfThePlan() throws {
        #expect(RunInteraction.allCases.map(\.rawValue) == ["terminal", "none"])
        #expect(RunLife.allCases.map(\.rawValue) == ["session", "task"])
        let text = try Self.text(Self.request)
        #expect(text.contains(#""interaction":"none""#) && text.contains(#""life":"task""#))
        let read = try JSONDecoder().decode(StartRunRequest.self, from: Data(text.utf8))
        #expect(read == Self.request)
        #expect(read.interaction == .nobody)
    }

    @Test func aRequestOfAnOlderClientHasNeither() throws {
        let old = StartRunRequest(agentId: "a", projectRoot: "/", workingFolder: "/")
        let text = try Self.text(old)
        #expect(!text.contains("interaction") && !text.contains("life"))
        let read = try JSONDecoder().decode(StartRunRequest.self, from: Data(text.utf8))
        #expect(read.interaction == nil && read.life == nil)
        #expect(read == old)
    }

    /// Negative: a word this version does not know never starts a run with a terminal instead.
    @Test(arguments: [
        (#""interaction":"none""#, #""interaction":"dialog""#),
        (#""life":"task""#, #""life":"service""#),
    ])
    func anUnknownWordIsRefused(known: String, unknown: String) throws {
        let text = try Self.text(Self.request).replacingOccurrences(of: known, with: unknown)
        #expect(text.contains(unknown))
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(StartRunRequest.self, from: Data(text.utf8))
        }
    }

    /// Protocol 56: what a run is and why it is paused. An older or newer daemon breaks nothing.
    @Test func aRunSaysThatItIsATask() throws {
        var run = RunSummary(
            id: "run_1", projectId: "p", agentId: "codex", state: .paused, cwd: "/p",
            profile: "default", interaction: .nobody, life: .task, pauseReason: .lowDisk,
            endReason: .timeLimit)
        let data = try JSONEncoder().encode(run)
        #expect(try JSONDecoder().decode(RunSummary.self, from: data) == run)
        var words = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(words["interaction"] as? String == "none")
        #expect(words["pauseReason"] as? String == "low-disk")
        #expect(words["endReason"] as? String == "time-limit")
        for key in ["interaction", "life", "pauseReason", "endReason"] { words[key] = "later" }
        let unknown = try JSONSerialization.data(withJSONObject: words)
        (run.interaction, run.life, run.pauseReason, run.endReason) = (nil, nil, nil, nil)
        #expect(try JSONDecoder().decode(RunSummary.self, from: unknown) == run)
        for key in ["interaction", "life", "pauseReason", "endReason"] { words[key] = nil }
        let older = try JSONSerialization.data(withJSONObject: words)
        #expect(try JSONDecoder().decode(RunSummary.self, from: older) == run)
    }

    @Test func theNewMembersOfAResultMayBeMissing() throws {
        let reply = RunResultReply(
            runId: "run_1", state: .failed,
            result: RunResult(endReason: .failed, messageCut: true, isUnknown: true),
            failureReason: "no room")
        let data = try JSONEncoder().encode(reply)
        #expect(try JSONDecoder().decode(RunResultReply.self, from: data) == reply)
        var words = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var result = try #require(words["result"] as? [String: Any])
        result["messageCut"] = nil
        result["isUnknown"] = nil
        words["result"] = result
        words["failureReason"] = nil
        let older = try JSONDecoder().decode(
            RunResultReply.self, from: JSONSerialization.data(withJSONObject: words))
        #expect(
            older
                == RunResultReply(
                    runId: "run_1", state: .failed, result: RunResult(endReason: .failed)))
    }
}
