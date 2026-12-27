import AviaryKit
import Darwin
import Foundation
import GRDB
import Testing

@testable import AviaryStorage

/// The time of a chained commit. A measurement, not a test of behaviour: it runs only with
/// `AVIARY_MEASURE=1` and prints a table. It uses a real database in a temporary folder with the
/// production pragmas (`synchronous=FULL`, `fullfsync=ON`), and the production path
/// (`appendEvent`, which chains every event). Run it with
/// `AVIARY_MEASURE=1 swift test -c release --filter ChainedCommitMeasureTests`.
@Suite(
    .enabled(if: ProcessInfo.processInfo.environment["AVIARY_MEASURE"] == "1"),
    .serialized)
struct ChainedCommitMeasureTests {
    private static func percentile(_ sorted: [Double], _ p: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        let index = Int((p * Double(sorted.count - 1)).rounded(.up))
        return sorted[min(index, sorted.count - 1)]
    }

    @Test func measureChainedCommits() async throws {
        let home = try makeTemporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let database = try AviaryDatabase(folder: DataFolder.open(home: home))
        let id = RunID(generator: ULIDGenerator())
        let run = Run(
            id: id, projectId: "p-abc123", agentId: "claude-code", state: .running,
            cwd: "/work/p", profile: "default", filesystemMode: .isolated,
            guestUser: .agent, networkMode: .allowlist, changeApply: .manual)
        try await database.write { try $0.insertRun(run) }
        let payload = String(repeating: "x", count: 1000)
        var loads = [Double](repeating: 0, count: 3)
        getloadavg(&loads, 3)
        print("MEASURE load average before: \(loads.map { String(format: "%.1f", $0) })")
        #if DEBUG
            let build = "debug"
        #else
            let build = "release"
        #endif
        print("MEASURE build: \(build)")
        print("MEASURE | events per commit | commits | median | p95 | worst |")
        var worstOverall = 0.0
        for (size, commits) in [(1, 30), (64, 30), (1000, 10)] {
            var times: [Double] = []
            for commit in 0..<commits {
                let started = ContinuousClock.now
                try await database.write { db in
                    for index in 0..<size {
                        try db.appendEvent(
                            Event(
                                runId: id, id: 0, ts: Int64(commit * size + index + 1),
                                kind: .tool, source: .hostVM, trust: .host, summary: "e",
                                status: .ok, attrs: .object(["text": .string(payload)])))
                    }
                }
                let took = started.duration(to: .now)
                times.append(
                    Double(took.components.seconds) * 1000
                        + Double(took.components.attoseconds) / 1e15)
            }
            times.sort()
            let worst = times.last ?? 0
            worstOverall = max(worstOverall, worst)
            print(
                "MEASURE | \(size) | \(commits) | "
                    + String(
                        format: "%.2f ms | %.2f ms | %.2f ms |",
                        Self.percentile(times, 0.5), Self.percentile(times, 0.95), worst))
        }
        getloadavg(&loads, 3)
        print("MEASURE load average after: \(loads.map { String(format: "%.1f", $0) })")
        print("MEASURE worst overall: \(String(format: "%.2f", worstOverall)) ms")
        try await database.close()
    }
}
