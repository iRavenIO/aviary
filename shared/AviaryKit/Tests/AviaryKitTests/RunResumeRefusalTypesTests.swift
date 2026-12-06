import Foundation
import XCTest

@testable import AviaryKit

/// Protocol 37 (ruling E81): the summary carries why a resume of the ended run would be refused.
final class RunResumeRefusalTypesTests: XCTestCase {
    private func summary() -> RunSummary {
        RunSummary(
            id: "run_01ARZ3NDEKTSV4RRFFQ69G5FAV", projectId: "p-abc123", agentId: "codex",
            state: .failed, cwd: "/work/p", profile: "strict")
    }

    /// The wire key and value, pinned.
    func testTheRefusalRoundTripsUnderItsKey() throws {
        var refused = summary()
        refused.resumeRefusal = "The run run_01ARZ3NDEKTSV4RRFFQ69G5FAV cannot be resumed: no x."
        let data = try XPCEnvelope.encode(refused)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(object["resumeRefusal"] as? String, refused.resumeRefusal)
        XCTAssertEqual(try XPCEnvelope.decode(RunSummary.self, from: data), refused)
    }

    /// An older daemon sends no `resumeRefusal`: the summary decodes with nil.
    func testASummaryWithoutTheKeyDecodesWithNil() throws {
        let plain = summary()
        let data = try XPCEnvelope.encode(plain)
        let json = try XCTUnwrap(String(data: data, encoding: .utf8))
        XCTAssertFalse(json.contains("resumeRefusal"))
        let decoded = try XPCEnvelope.decode(RunSummary.self, from: data)
        XCTAssertNil(decoded.resumeRefusal)
        XCTAssertEqual(decoded, plain)
    }
}
