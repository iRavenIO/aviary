import Foundation
import Testing

@testable import AviaryKit

/// `siftReport` (guest protocol 15).
@Suite struct SiftReportTests {
    static let repositoryRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()

    /// The daemon's list is the guest's fixture, which a guest test compares with its rules.
    @Test func ruleListEqualsTheGuestFixture() throws {
        let url = Self.repositoryRoot.appending(path: "guest/linux/internal/proto/siftrules.json")
        let names = try JSONDecoder().decode([String].self, from: Data(contentsOf: url))
        #expect(names == SiftRuleList.names)
    }

    @Test func roundTrip() throws {
        let message = GuestControlMessage.siftReport(
            GuestSiftReport(rule: "go-test", calls: 2, bytesIn: 300, bytesOut: 30, linesLeftOut: 9))
        #expect(try GuestControlMessage.decode(payload: message.payload()) == message)
    }

    /// Negative: an unknown rule, zero or too many calls, negative and huge numbers, bytes out
    /// above bytes in, too many lines, a missing or extra key and a string number are refused.
    @Test func refusesBadReports() {
        let bad = [
            #"{"type":"siftReport","rule":"rm -rf","calls":1,"bytesIn":1,"bytesOut":0,"linesLeftOut":0}"#,
            #"{"type":"siftReport","rule":"","calls":1,"bytesIn":1,"bytesOut":0,"linesLeftOut":0}"#,
            #"{"type":"siftReport","rule":"ls","calls":0,"bytesIn":0,"bytesOut":0,"linesLeftOut":0}"#,
            #"{"type":"siftReport","rule":"ls","calls":1000001,"bytesIn":1,"bytesOut":0,"linesLeftOut":0}"#,
            #"{"type":"siftReport","rule":"ls","calls":1,"bytesIn":-1,"bytesOut":0,"linesLeftOut":0}"#,
            #"{"type":"siftReport","rule":"ls","calls":1,"bytesIn":16777217,"bytesOut":0,"linesLeftOut":0}"#,
            #"{"type":"siftReport","rule":"ls","calls":1,"bytesIn":9007199254740993,"bytesOut":0,"linesLeftOut":0}"#,
            #"{"type":"siftReport","rule":"ls","calls":1,"bytesIn":5,"bytesOut":6,"linesLeftOut":0}"#,
            #"{"type":"siftReport","rule":"ls","calls":1,"bytesIn":5,"bytesOut":-1,"linesLeftOut":0}"#,
            #"{"type":"siftReport","rule":"ls","calls":1,"bytesIn":5,"bytesOut":1,"linesLeftOut":16777217}"#,
            #"{"type":"siftReport","rule":"ls","calls":1,"bytesIn":5,"bytesOut":1}"#,
            #"{"type":"siftReport","rule":"ls","calls":1,"bytesIn":5,"bytesOut":1,"linesLeftOut":0,"x":1}"#,
            #"{"type":"siftReport","rule":"ls","calls":"1","bytesIn":5,"bytesOut":1,"linesLeftOut":0}"#,
        ]
        for json in bad {
            #expect(throws: AviaryError.self, "\(json)") {
                try GuestControlMessage.decode(payload: Array(json.utf8))
            }
        }
    }
}
