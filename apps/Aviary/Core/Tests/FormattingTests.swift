import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

@Suite struct FormattingTests {
    @Test func durations() {
        #expect(Formatting.duration(-3) == "0 s")
        #expect(Formatting.duration(42.9) == "42 s")
        #expect(Formatting.duration(312) == "5 min 12 s")
        #expect(Formatting.duration(3900) == "1 h 05 min")
        #expect(Formatting.duration(7320) == "2 h 02 min")
    }

    @Test func runDurationUsesEndOrNow() {
        let now = Date(timeIntervalSince1970: 100)
        var r = RunSummary(
            id: "a", projectId: "p", agentId: "x", state: .running, startedAt: 40_000_000,
            cwd: "/", profile: "d")
        #expect(Formatting.runDuration(r, now: now) == "1 min 0 s")
        r.endedAt = 50_000_000
        #expect(Formatting.runDuration(r, now: now) == "10 s")
        r.startedAt = nil
        #expect(Formatting.runDuration(r, now: now) == nil)
    }

    @Test func byteSizes() {
        #expect(Formatting.byteSize(0) == "0 B")
        #expect(Formatting.byteSize(1023) == "1023 B")
        #expect(Formatting.byteSize(1536) == "1.5 KiB")
        #expect(Formatting.byteSize(12 * 1024 * 1024) == "12 MiB")
        #expect(Formatting.byteSize(Int64(3.5 * 1024 * 1024 * 1024)) == "3.5 GiB")
    }

    @Test func digests() {
        #expect(Formatting.shortDigest("sha256:0123456789abcdef0123") == "0123456789ab")
        #expect(Formatting.shortDigest("abc") == "abc")
    }

    @Test func tildePaths() {
        let home = URL(fileURLWithPath: "/Users/x")
        #expect(Formatting.tildePath("/Users/x/.aviary-preview", home: home) == "~/.aviary-preview")
        #expect(Formatting.tildePath("/Users/x", home: home) == "~")
        #expect(Formatting.tildePath("/Users/xy/a", home: home) == "/Users/xy/a")
    }

    @Test func timestampIsFixedFormat() {
        let utc = TimeZone(identifier: "UTC")!
        #expect(Formatting.timestamp(0, timeZone: utc) == "1970-01-01 00:00")
    }

    @Test func queuedRunsSortFirst() {
        let runs = [
            RunSummary(
                id: "a", projectId: "p", agentId: "x", state: .completed, startedAt: 9, cwd: "/",
                profile: "d"),
            RunSummary(
                id: "b", projectId: "p", agentId: "x", state: .queued, cwd: "/", profile: "d"),
        ]
        #expect(Formatting.visibleRuns(runs, filter: .all, search: "").map(\.id) == ["b", "a"])
    }
}
