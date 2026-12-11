import Foundation
import Testing

@testable import AviaryKit

@Suite struct AccessRequestTypesTests {
    private let sample = AccessRequest(
        id: "6F9619FF-8B86-D011-B42D-00C04FC964FF", runId: "run-1", kind: .host,
        target: "example.com", port: 443, reason: "needs the docs", source: .agent,
        raisedAt: 1_700_000_000_000_000)

    @Test func requestRoundTrips() throws {
        let data = try JSONEncoder().encode(sample)
        #expect(try JSONDecoder().decode(AccessRequest.self, from: data) == sample)
        let list = try JSONEncoder().encode([sample])
        #expect(try JSONDecoder().decode([AccessRequest].self, from: list) == [sample])
    }

    @Test func callTypesRoundTrip() throws {
        let a = AccessRequestsRequest(runId: nil)
        let b = AnswerAccessRequestRequest(runId: "run-1", id: sample.id, answer: .session)
        #expect(
            try JSONDecoder().decode(AccessRequestsRequest.self, from: JSONEncoder().encode(a))
                == a)
        #expect(
            try JSONDecoder().decode(
                AnswerAccessRequestRequest.self, from: JSONEncoder().encode(b)) == b)
        let none: AccessRequest? = nil
        let data = try JSONEncoder().encode([none])
        #expect(try JSONDecoder().decode([AccessRequest?].self, from: data) == [nil])
    }

    @Test func cleanReasonCutsLongText() throws {
        let long = String(repeating: "a", count: 900)
        #expect(AccessRequest.cleanReason(long)?.utf8.count == 500)
        // 3-byte characters: 500 is not a multiple of 3, so the cut lands on 498.
        let wide = String(repeating: "\u{20AC}", count: 300)
        let cut = try #require(AccessRequest.cleanReason(wide))
        #expect(cut.utf8.count == 498)
    }

    @Test func cleanReasonReplacesBreaksAndControls() {
        #expect(AccessRequest.cleanReason("one\ntwo\r\nthree") == "one two  three")
        #expect(AccessRequest.cleanReason("a\u{07}b\u{1B}[0mc\u{2028}d") == "a b [0mc d")
        #expect(AccessRequest.cleanReason("  \n\t ") == nil)
        #expect(AccessRequest.cleanReason(nil) == nil)
    }

    @Test func cleanReasonHandlesInvalidUTF8() throws {
        let bytes: [UInt8] = Array("ok ".utf8) + [0xFF, 0xC0, 0x80] + Array(" end".utf8)
        let text = try #require(AccessRequest.cleanReason(utf8: bytes))
        #expect(text.hasPrefix("ok ") && text.hasSuffix(" end"))
        #expect(text.utf8.count <= 500)
        let many = [UInt8](repeating: 0xFF, count: 1000)
        #expect((AccessRequest.cleanReason(utf8: many)?.utf8.count ?? 0) <= 500)
    }

    @Test func eventRoundTrips() throws {
        let record = AccessRequestEvent(
            requestId: sample.id, kind: .host, target: "example.com", source: .gateway,
            step: .answered, answer: .once)
        let run = RunID(ulid: ULID(value: 1))
        let event = record.event(runId: run, at: 5)
        #expect(event.kind == .system)
        #expect(AccessRequestEvent(event: event) == record)
        var forged = event
        forged.source = .guestSensor
        #expect(AccessRequestEvent(event: forged) == nil)
    }
}
