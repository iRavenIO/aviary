import Foundation
import XCTest

@testable import AviaryKit

/// Protocol 27 (amendment C60): the summary names the run this one resumed.
final class RunResumeOfTypesTests: XCTestCase {
    private func summary() -> RunSummary {
        RunSummary(
            id: "run_01ARZ3NDEKTSV4RRFFQ69G5FAV", projectId: "p-abc123", agentId: "claude-code",
            state: .interrupted, cwd: "/work/p", profile: "default")
    }

    func testResumeOfRoundTrips() throws {
        var resumed = summary()
        resumed.resumeOf = "run_01ARZ3NDEKTSV4RRFFQ69G5FAW"
        let data = try XPCEnvelope.encode(resumed)
        XCTAssertEqual(try XPCEnvelope.decode(RunSummary.self, from: data), resumed)
    }

    /// An older daemon sends no `resumeOf`: the summary still decodes, with nil.
    func testASummaryWithoutResumeOfDecodes() throws {
        let plain = summary()
        let data = try XPCEnvelope.encode(plain)
        let json = try XCTUnwrap(String(data: data, encoding: .utf8))
        XCTAssertFalse(json.contains("resumeOf"))
        let decoded = try XPCEnvelope.decode(RunSummary.self, from: data)
        XCTAssertNil(decoded.resumeOf)
        XCTAssertEqual(decoded, plain)
    }
}
