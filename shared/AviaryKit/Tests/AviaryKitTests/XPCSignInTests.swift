import Foundation
import XCTest

@testable import AviaryKit

/// Protocol 21 (wave 14, rulings N6 to N8): `StartRunRequest.signIn` and the key
/// `run.agent.signIn`.
final class XPCSignInTests: XCTestCase {
    func testSignInIsNilInAnOldPayloadAndRoundTrips() throws {
        let old = Data(
            #"{"agentId":"claude-code","projectRoot":"/p","workingFolder":"/p","columns":80,"rows":24,"term":"xterm-256color","environment":{},"arguments":[],"stdin":"tty","stdout":"tty","stderr":"tty"}"#
                .utf8)
        let decoded = try JSONDecoder().decode(StartRunRequest.self, from: old)
        XCTAssertNil(decoded.signIn)
        let request = StartRunRequest(
            agentId: "claude-code", projectRoot: "/p", workingFolder: "/p",
            signIn: "subscription")
        let again = try JSONDecoder().decode(
            StartRunRequest.self, from: try JSONEncoder().encode(request))
        XCTAssertEqual(again.signIn, "subscription")
        let none = try JSONDecoder().decode(
            StartRunRequest.self,
            from: try JSONEncoder().encode(
                StartRunRequest(agentId: "claude-code", projectRoot: "/p", workingFolder: "/p")))
        XCTAssertNil(none.signIn)
    }

    func testTheSignInKeyIsASavableScalarChoice() {
        let key = RunSettingKey.agentSignIn
        XCTAssertEqual(key.rawValue, "run.agent.signIn")
        XCTAssertTrue(key.isSavable)
        XCTAssertFalse(key.isList)
        XCTAssertFalse(key.keepsEmptyList)
        XCTAssertEqual(key.info.title, "Sign-in")
        XCTAssertEqual(key.info.group, .agent)
        XCTAssertEqual(key.info.kind, .choice)
        XCTAssertTrue(RunSettingKey.helpList().contains("run.agent.signIn"))
    }
}
