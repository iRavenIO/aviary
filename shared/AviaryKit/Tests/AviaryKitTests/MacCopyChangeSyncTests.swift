import Foundation
import Testing

@testable import AviaryKit

// The notice's sync fields (next version plan, E4): `synced` and at most 50 `conflicts`.
@Suite struct MacCopyChangeSyncTests {
    static let run = "run_01JD0000000000000000000000"

    @Test func syncFieldsRoundTripThroughTheEvent() throws {
        let notice = MacCopyChange(
            runId: Self.run, count: 1, paths: [.init(folder: "/p", path: "a.txt")], synced: 3,
            conflicts: ["/p/a.txt"])
        #expect(notice.violation == nil)
        let event = try #require(notice.event(at: 1))
        #expect(MacCopyChange(event: event) == notice)
        let data = try JSONEncoder().encode(notice)
        #expect(try JSONDecoder().decode(MacCopyChange.self, from: data) == notice)
    }

    @Test func aNoticeOfAnOlderDaemonReadsAsNoSync() throws {
        let old = #"{"runId":"\#(Self.run)","count":0,"paths":[]}"#
        let notice = try JSONDecoder().decode(MacCopyChange.self, from: Data(old.utf8))
        #expect(notice.synced == 0 && notice.conflicts.isEmpty)
        let plain = MacCopyChange(runId: Self.run, count: 0, paths: [])
        guard case .object(let attrs) = plain.attrs else {
            Issue.record("attrs is not an object")
            return
        }
        #expect(attrs["synced"] == nil && attrs["conflicts"] == nil)
    }

    @Test func moreThanFiftyConflictsAreRefused() throws {
        let fifty = (0..<50).map { "/p/f\($0)" }
        #expect(
            MacCopyChange(runId: Self.run, count: 50, paths: [], conflicts: fifty).violation == nil)
        let many = MacCopyChange(runId: Self.run, count: 51, paths: [], conflicts: fifty + ["/p/x"])
        #expect(many.violation != nil)
        #expect(many.event(at: 1) == nil)
    }

    @Test func aBadConflictPathOrSyncedCountIsRefused() {
        for path in ["relative", "/p/\u{7}bell", "/" + String(repeating: "a", count: 3000)] {
            let notice = MacCopyChange(runId: Self.run, count: 0, paths: [], conflicts: [path])
            #expect(notice.violation != nil, "\(path.prefix(20))")
        }
        #expect(MacCopyChange(runId: Self.run, count: 0, paths: [], synced: -1).violation != nil)
    }
}
