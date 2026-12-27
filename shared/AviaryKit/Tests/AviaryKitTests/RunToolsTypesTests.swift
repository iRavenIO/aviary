import XCTest

@testable import AviaryKit

// `runTools` (protocol 48): the request's checks and the call on
// the fake daemon.

extension FakeDaemon {
    func runTools(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let made = XPCEnvelope.reply(
            Result<RunToolsReply, AviaryError>.success(RunToolsReply(disabledMcp: ["github"])))
        reply(made.payload, made.error)
    }
}

final class RunToolsTypesTests: XCTestCase {
    private let run = "run_01ARZ3NDEKTSV4RRFFQ69G5FAV"

    func testAReadAndASaveAreValid() throws {
        try RunToolsRequest(runId: run).validate()
        try RunToolsRequest(runId: run, disabledMcp: []).validate()
        try RunToolsRequest(runId: run, disabledMcp: ["github", "my_server-2"]).validate()
    }

    func testBadNamesAndRunsAreRefused() {
        XCTAssertThrowsError(try RunToolsRequest(runId: "nope").validate())
        for names in [["bad name"], ["a", "a"], ["../x"], [""], ["a;b"]] {
            XCTAssertThrowsError(try RunToolsRequest(runId: run, disabledMcp: names).validate())
        }
        let many = (0..<(RunToolsLimits.maxNames + 1)).map { "s\($0)" }
        XCTAssertThrowsError(try RunToolsRequest(runId: run, disabledMcp: many).validate())
    }
}
