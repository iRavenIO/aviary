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

    /// Stage R re-review, R-S1: `fullRoot` round trips, is left out when nil (an older reply
    /// decodes as nil) and counts only for root.
    @Test func fullRootRoundTripsAndCountsOnlyForRoot() throws {
        var root = sample
        root.kind = .root
        root.target = AccessRequest.rootTarget
        root.port = nil
        #expect(!root.givesFullRoot)
        #expect(
            !String(decoding: try JSONEncoder().encode(root), as: UTF8.self).contains("fullRoot"))
        root.fullRoot = true
        #expect(root.givesFullRoot)
        #expect(
            try JSONDecoder().decode(AccessRequest.self, from: JSONEncoder().encode(root)) == root)
        root.fullRoot = false
        #expect(!root.givesFullRoot)
        var host = sample
        host.fullRoot = true
        #expect(!host.givesFullRoot)
    }

    /// Stage R: a root request round trips; an older request without the kind still decodes;
    /// root offers no project answer.
    @Test func rootRoundTripsAndOffersNoProject() throws {
        var root = sample
        root.kind = .root
        root.target = AccessRequest.rootTarget
        root.port = nil
        let data = try JSONEncoder().encode(root)
        #expect(String(decoding: data, as: UTF8.self).contains("\"kind\":\"root\""))
        #expect(try JSONDecoder().decode(AccessRequest.self, from: data) == root)
        let older = Data(
            #"{"id":"a","runId":"r","kind":"folder","target":"/x","source":"agent","raisedAt":1}"#
                .utf8)
        #expect(try JSONDecoder().decode(AccessRequest.self, from: older).kind == .folder)
        #expect(AccessRequestKind.root.answers == [.deny, .once, .session])
        for kind in [AccessRequestKind.host, .port, .folder] {
            #expect(kind.answers == [.deny, .once, .session, .project])
        }
    }

    /// Stage S: an ssh request round trips and offers no project answer.
    @Test func sshRoundTripsAndOffersNoProject() throws {
        var ssh = sample
        ssh.kind = .ssh
        ssh.target = "work key"
        ssh.port = nil
        ssh.reason = "github.com"
        let data = try JSONEncoder().encode(ssh)
        #expect(String(decoding: data, as: UTF8.self).contains("\"kind\":\"ssh\""))
        #expect(try JSONDecoder().decode(AccessRequest.self, from: data) == ssh)
        #expect(AccessRequestKind.ssh.answers == [.deny, .once, .session])
        #expect(ssh.answers == [.deny, .once, .session])
        #expect(AccessRequestKind.allCases.contains(.ssh))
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

    /// Stage R review, S2: a cut text says so, and a whole text at the bound does not.
    @Test func cleanReasonMarksACut() throws {
        let whole = String(repeating: "a", count: 500)
        #expect(AccessRequest.cleanReason(whole) == whole)
        let cut = try #require(AccessRequest.cleanReason(whole + "b"))
        #expect(cut.utf8.count == 500)
        #expect(cut.hasSuffix(AccessRequest.cutMark))
        // The guest's cut text, cleaned again on the Mac, keeps its mark and is not cut twice.
        #expect(AccessRequest.cleanReason(cut) == cut)
    }

    /// Stage R review, S2: bidi controls and zero-width characters become visible escapes, so
    /// the text cannot be shown in another order than it was sent.
    @Test func cleanReasonEscapesFormatCharacters() {
        #expect(
            AccessRequest.cleanReason("rm \u{202E}fdp.exe\u{200B}x\u{2066}y\u{FEFF}")
                == #"rm \u{202E}fdp.exe\u{200B}x\u{2066}y\u{FEFF}"#)
        // An escape is never split by the cut.
        let text =
            String(repeating: "a", count: 491) + "\u{202E}" + String(repeating: "a", count: 20)
        let cut = AccessRequest.cleanReason(text) ?? ""
        #expect(!cut.contains("\\u"))
        #expect(cut.hasSuffix(AccessRequest.cutMark))
    }

    /// Stage R review, S2: a cut root command cannot be allowed once; other kinds keep once.
    @Test func cutRootCommandOffersNoOnce() {
        var root = sample
        root.kind = .root
        root.target = AccessRequest.rootTarget
        root.reason = "/usr/bin/apt-get install -y jq"
        #expect(!root.reasonIsCut)
        #expect(root.answers == [.deny, .once, .session])
        root.reason = AccessRequest.cleanReason(String(repeating: "a", count: 600))
        #expect(root.reasonIsCut)
        #expect(root.answers == [.deny, .session])
        var host = sample
        host.reason = root.reason
        #expect(host.answers == [.deny, .once, .session, .project])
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
