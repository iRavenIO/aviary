import Foundation
import XCTest

@testable import AviaryKit

/// Protocol 11 (E82, E83): the summary says whether a Paused run is on standby.
final class RunStandbyTypesTests: XCTestCase {
    private func summary() -> RunSummary {
        RunSummary(
            id: "run_01ARZ3NDEKTSV4RRFFQ69G5FAV", projectId: "p-abc123", agentId: "claude-code",
            state: .paused, cwd: "/work/p", profile: "default")
    }

    func testTheProtocolIsEleven() {
        XCTAssertEqual(ProtocolVersion.current, 14)
    }

    func testStandbyRoundTrips() throws {
        var paused = summary()
        paused.standby = true
        let data = try XPCEnvelope.encode(paused)
        XCTAssertEqual(try XPCEnvelope.decode(RunSummary.self, from: data), paused)
    }

    /// An older daemon sends no `standby`: the summary still decodes, with nil.
    func testASummaryWithoutStandbyDecodes() throws {
        let plain = summary()
        let data = try XPCEnvelope.encode(plain)
        let json = try XCTUnwrap(String(data: data, encoding: .utf8))
        XCTAssertFalse(json.contains("standby"))
        let decoded = try XPCEnvelope.decode(RunSummary.self, from: data)
        XCTAssertNil(decoded.standby)
        XCTAssertEqual(decoded, plain)
    }
}
