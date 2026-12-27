import Foundation
import Testing

@testable import AviaryKit

@Suite struct RunSiftSummaryTests {
    private var run: RunSummary {
        RunSummary(
            id: "r", projectId: "p", agentId: "claude-code", state: .completed, cwd: "/x",
            profile: "default")
    }

    @Test func thePartRoundTripsAndIsLeftOutWhenNil() throws {
        var summary = run
        #expect(
            !String(decoding: try JSONEncoder().encode(summary), as: UTF8.self)
                .contains("\"sift\""))
        summary.sift = RunSiftSummary(level: "cap", calls: 1, bytesIn: 10, bytesOut: 4)
        let decoded = try JSONDecoder().decode(
            RunSummary.self, from: JSONEncoder().encode(summary))
        #expect(decoded.sift == summary.sift)
    }

    /// An older client ignores the key, and a part this build cannot read is left out.
    @Test func anOlderOrNewerReplyStillDecodes() throws {
        var object = try #require(
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(run)) as? [String: Any])
        object["sift"] = ["level": 7]
        object["somethingNewer"] = true
        let data = try JSONSerialization.data(withJSONObject: object)
        let decoded = try JSONDecoder().decode(RunSummary.self, from: data)
        #expect(decoded.sift == nil)
        #expect(decoded.id == "r")
    }

    @Test func nothingIsSaidWhenOffWithNoCalls() {
        #expect(RunSiftSummary(level: "off").text == nil)
        #expect(RunSiftSummary().text == nil)
        #expect(
            RunSiftSummary(level: "smart").text
                == "Output sifting (smart): nothing sifted yet (reported from inside the VM)")
    }

    @Test func oneCallSaysCall() {
        let one = RunSiftSummary(
            level: "cap", calls: 1, bytesIn: 3_000, bytesOut: 1_000,
            topRules: [.init(rule: "pytest", bytesSaved: 2_000)])
        #expect(
            one.text
                == "Output sifting (cap) left out 2.0 KB of 3.0 KB in 1 call, as reported from "
                + "inside the VM.\nSaved most: pytest 2.0 KB")
    }

    @Test func sizesUseDecimalUnits() {
        #expect(RunSiftSummary.size(999) == "999 B")
        #expect(RunSiftSummary.size(1_000) == "1.0 KB")
        #expect(RunSiftSummary.size(999_999) == "1.0 MB")
    }
}
