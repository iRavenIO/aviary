import AviaryKit
import Foundation
import Testing

@testable import aviaryd

/// The checks of the browser requests before anything reaches the coordinator. A
/// refusal names no value it was given.
@Suite struct BrowserRequestsTests {
    /// Negative: a request over `BrowserCallLimits.requestBytes` is refused before decoding.
    @Test func anOversizedRequestIsRefused() throws {
        let request = BrowserFramesRequest(runId: "r", afterSeq: 0)
        var data = try XPCEnvelope.encode(request)
        data.append(Data(repeating: 0x20, count: BrowserCallLimits.requestBytes))
        #expect(throws: AviaryError(.invalidState, message: "The request is too large.")) {
            _ = try BrowserRequests.decode(BrowserFramesRequest.self, data)
        }
    }

    /// Negative: a picture number below 0 is refused.
    @Test func aNegativeAfterSeqIsRefused() throws {
        #expect(throws: AviaryError(.invalidState, message: "The request is not valid.")) {
            try BrowserRequests.checkAfterSeq(-1)
        }
        try BrowserRequests.checkAfterSeq(0)
    }

    /// Negative: an action kind the protocol does not know is refused, and the refusal does
    /// not echo it.
    @Test func anUnknownActionIsRefusedWithoutEcho() {
        let data = Data(
            #"{"runId":"r","kind":"evalScript","target":"","url":"","downloadId":""}"#.utf8)
        do {
            _ = try BrowserRequests.decode(BrowserActionRequest.self, data)
            Issue.record("decoded")
        } catch {
            #expect(!error.message.contains("evalScript"))
        }
    }
}
