import Foundation
import XCTest

@testable import AviaryKit

/// Protocol 28 (amendment C61): the summary carries the run's network mode now.
final class RunNetworkModeTypesTests: XCTestCase {
    private func summary() -> RunSummary {
        RunSummary(
            id: "run_01ARZ3NDEKTSV4RRFFQ69G5FAV", projectId: "p-abc123", agentId: "claude-code",
            state: .running, cwd: "/work/p", profile: "strict")
    }

    func testTheModeRoundTrips() throws {
        var open = summary()
        open.networkMode = .open
        let data = try XPCEnvelope.encode(open)
        XCTAssertEqual(try XPCEnvelope.decode(RunSummary.self, from: data), open)
    }

    /// An older daemon sends no `networkMode`: the summary still decodes, with nil.
    func testASummaryWithoutTheModeDecodes() throws {
        let plain = summary()
        let data = try XPCEnvelope.encode(plain)
        let json = try XCTUnwrap(String(data: data, encoding: .utf8))
        XCTAssertFalse(json.contains("networkMode"))
        let decoded = try XPCEnvelope.decode(RunSummary.self, from: data)
        XCTAssertNil(decoded.networkMode)
        XCTAssertEqual(decoded, plain)
    }

    /// A mode this version does not know reads as absent; the rest of the summary stays.
    func testAnUnknownModeReadsAsAbsent() throws {
        var open = summary()
        open.networkMode = .open
        let data = try XPCEnvelope.encode(open)
        let text = try XCTUnwrap(String(data: data, encoding: .utf8))
        let changed = text.replacingOccurrences(of: "\"open\"", with: "\"elsewhere\"")
        XCTAssertNotEqual(changed, text)
        let decoded = try XPCEnvelope.decode(RunSummary.self, from: Data(changed.utf8))
        XCTAssertNil(decoded.networkMode)
        XCTAssertEqual(decoded.id, open.id)
    }
}
