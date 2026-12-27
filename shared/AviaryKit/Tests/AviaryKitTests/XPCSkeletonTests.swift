import Foundation
import XCTest

@testable import AviaryKit

final class XPCSkeletonTests: XCTestCase {
    func testInterfaceBuilds() {
        let interface = XPCInterface.daemon()
        XCTAssertEqual(NSStringFromProtocol(interface.protocol), "AviaryDaemonProtocol")
        XCTAssertEqual(machServiceName, "com.iraven.aviary.daemon")
    }

    func testEnvelopeRoundTrip() throws {
        let info = DaemonInfo(protocolVersion: ProtocolVersion.current, daemonVersion: "0.1.0")
        let data = try XPCEnvelope.encode(info)
        XCTAssertEqual(try XPCEnvelope.decode(DaemonInfo.self, from: data), info)
    }

    func testReplyRoundTrip() throws {
        let info = DaemonInfo(protocolVersion: 1, daemonVersion: "0.1.0")
        let ok = XPCEnvelope.reply(Result<DaemonInfo, AviaryError>.success(info))
        XCTAssertNil(ok.error)
        XCTAssertEqual(
            try XPCEnvelope.decodeReply(DaemonInfo.self, payload: ok.payload, error: ok.error),
            info)

        let failure = AviaryError(.notFound, message: "No such project")
        let bad = XPCEnvelope.reply(Result<DaemonInfo, AviaryError>.failure(failure))
        XCTAssertNil(bad.payload)
        XCTAssertThrowsError(
            try XPCEnvelope.decodeReply(DaemonInfo.self, payload: bad.payload, error: bad.error)
        ) { XCTAssertEqual($0 as? AviaryError, failure) }
    }

    func testMalformedAndEmptyReplies() {
        XCTAssertThrowsError(try XPCEnvelope.decode(DaemonInfo.self, from: Data("{".utf8))) {
            XCTAssertEqual(($0 as? AviaryError)?.code, .internal)
        }
        XCTAssertThrowsError(
            try XPCEnvelope.decodeReply(DaemonInfo.self, payload: nil, error: nil)
        ) { XCTAssertEqual(($0 as? AviaryError)?.code, .internal) }
    }

    func testVersionMismatchText() {
        XCTAssertNoThrow(try ProtocolVersion.check(client: 1, daemon: 1))
        XCTAssertThrowsError(try ProtocolVersion.check(client: 1, daemon: 2)) {
            let error = $0 as? AviaryError
            XCTAssertEqual(error?.message, "Restart Aviary to finish updating")
            XCTAssertEqual(error?.code, .invalidState)
        }
    }
}
