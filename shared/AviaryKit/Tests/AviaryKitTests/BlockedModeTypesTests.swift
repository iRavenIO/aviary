import Foundation
import XCTest

@testable import AviaryKit

/// Protocol 29: network mode `blocked` (amendment C65) and the permission mode the agent
/// started with (amendment C66).
final class BlockedModeTypesTests: XCTestCase {
    private func summary() -> RunSummary {
        RunSummary(
            id: "run_01ARZ3NDEKTSV4RRFFQ69G5FAV", projectId: "p-abc123", agentId: "claude-code",
            state: .running, cwd: "/work/p", profile: "strict")
    }

    func testBlockedIsAMode() throws {
        XCTAssertEqual(NetworkMode(rawValue: "blocked"), .blocked)
        XCTAssertNil(NetworkMode(rawValue: "Blocked"))
        var blocked = summary()
        blocked.networkMode = .blocked
        let data = try XPCEnvelope.encode(blocked)
        XCTAssertEqual(try XPCEnvelope.decode(RunSummary.self, from: data), blocked)
        let request = SetNetworkModeRequest(runId: "r", mode: .blocked)
        XCTAssertEqual(
            try XPCEnvelope.decode(
                SetNetworkModeRequest.self, from: XPCEnvelope.encode(request)), request)
    }

    func testTheStartPermissionModeRoundTrips() throws {
        for mode in AgentPermissionMode.allCases {
            var s = summary()
            s.startPermissionMode = mode
            let data = try XPCEnvelope.encode(s)
            XCTAssertEqual(try XPCEnvelope.decode(RunSummary.self, from: data), s)
        }
    }

    /// An older daemon sends no `startPermissionMode`: the summary decodes with nil.
    func testAnOldReplyDecodes() throws {
        let plain = summary()
        let data = try XPCEnvelope.encode(plain)
        let json = try XCTUnwrap(String(data: data, encoding: .utf8))
        XCTAssertFalse(json.contains("startPermissionMode"))
        XCTAssertNil(try XPCEnvelope.decode(RunSummary.self, from: data).startPermissionMode)
    }

    /// A permission mode or a network mode this version does not know reads as absent.
    func testUnknownValuesReadAsAbsent() throws {
        var s = summary()
        s.startPermissionMode = .skip
        s.networkMode = .blocked
        let text = try XCTUnwrap(String(data: XPCEnvelope.encode(s), encoding: .utf8))
        let changed = text.replacingOccurrences(of: "\"skip\"", with: "\"plan\"")
            .replacingOccurrences(of: "\"blocked\"", with: "\"sealed\"")
        XCTAssertNotEqual(changed, text)
        let decoded = try XPCEnvelope.decode(RunSummary.self, from: Data(changed.utf8))
        XCTAssertNil(decoded.startPermissionMode)
        XCTAssertNil(decoded.networkMode)
        XCTAssertEqual(decoded.id, s.id)
    }

    /// Security negative test: a request to switch to a mode this version does not know is
    /// refused when it is read; it never becomes a mode the daemon acts on.
    func testASwitchToAnUnknownModeIsRefused() throws {
        let request = SetNetworkModeRequest(runId: "r", mode: .blocked)
        let text = try XCTUnwrap(
            String(data: XPCEnvelope.encode(request), encoding: .utf8))
        for mode in ["sealed", "Blocked", ""] {
            let changed = text.replacingOccurrences(of: "\"blocked\"", with: "\"\(mode)\"")
            XCTAssertNotEqual(changed, text)
            XCTAssertThrowsError(
                try XPCEnvelope.decode(SetNetworkModeRequest.self, from: Data(changed.utf8)),
                mode)
        }
    }

    /// A protocol 28 summary (no `startPermissionMode`, mode allowlist or open) still decodes.
    func testAProtocol28SummaryDecodes() throws {
        for mode in [NetworkMode.allowlist, .open] {
            var s = summary()
            s.networkMode = mode
            let decoded = try XPCEnvelope.decode(RunSummary.self, from: XPCEnvelope.encode(s))
            XCTAssertEqual(decoded.networkMode, mode)
            XCTAssertNil(decoded.startPermissionMode)
        }
    }
}
