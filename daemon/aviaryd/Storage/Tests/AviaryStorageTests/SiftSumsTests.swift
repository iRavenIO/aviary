import AviaryKit
import Foundation
import GRDB
import Testing

@testable import AviaryStorage

/// The sums per run and rule (migration 19).
@Suite struct SiftSumsTests {
    private func run(_ database: AviaryDatabase) async throws -> RunID {
        let id = RunID(generator: ULIDGenerator())
        let run = Run(
            id: id, projectId: "p-abc123", agentId: "claude-code", state: .completed,
            cwd: "/work/p", profile: "default", filesystemMode: .isolated,
            guestUser: .agent, networkMode: .allowlist, changeApply: .manual)
        try await database.write { try $0.insertRun(run) }
        return id
    }

    private func sum(_ rule: String, _ calls: Int, _ bytesIn: Int, _ bytesOut: Int, _ lines: Int)
        -> SiftRuleSum
    {
        SiftRuleSum(
            rule: rule, calls: calls, bytesIn: bytesIn, bytesOut: bytesOut, linesLeftOut: lines)
    }

    @Test func sumsAddUpSurviveARestartAndGoWithTheirRun() async throws {
        let home = try makeTemporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let folder = try DataFolder.open(home: home)
        var database = try AviaryDatabase(folder: folder)
        let id = try await run(database)
        let other = try await run(database)
        try await database.write { db in
            try db.addSiftSums(runId: id, [sum("go-test", 1, 100, 10, 5), sum("ls", 2, 50, 50, 0)])
        }
        try await database.write { db in
            try db.addSiftSums(runId: id, [sum("go-test", 2, 200, 20, 1)])
            try db.addSiftSums(runId: other, [sum("tsc", 1, 9, 1, 1)])
        }
        try await database.close()
        database = try AviaryDatabase(folder: folder)
        let sums = try await database.read { try $0.siftSums(runId: id) }
        #expect(sums == [sum("go-test", 3, 300, 30, 6), sum("ls", 2, 50, 50, 0)])

        try await RunDelete(database: database, store: BlobStore(folder: folder), data: folder)
            .delete(id, authorisedBy: DeleteRunRequest.adminRight)
        let left = try await database.read { db in
            try Int.fetchOne(
                db, sql: "SELECT COUNT(*) FROM sift_sums WHERE runId = ?", arguments: [id.rawValue])
        }
        #expect(left == 0)
        #expect(try await database.read { try $0.siftSums(runId: other) }.count == 1)
        try await database.close()
    }

    /// Negative: a rule off the list, a negative number and bytes out above bytes in are not
    /// stored; sums saturate at the cap instead of overflowing.
    @Test func badSumsAreSkippedAndSumsSaturate() async throws {
        let home = try makeTemporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let database = try AviaryDatabase(folder: try DataFolder.open(home: home))
        let id = try await run(database)
        let cap = SiftRuleSum.cap
        try await database.write { db in
            try db.addSiftSums(
                runId: id,
                [
                    sum("rm -rf /", 1, 1, 0, 0), sum("<script>", 1, 1, 0, 0),
                    sum("go-test", -1, 1, 0, 0), sum("go-test", 1, 5, 6, 0),
                    sum("go-test", 1, 1, 0, -1), sum("go-test", Int.max, 1, 0, 0),
                ])
            try db.addSiftSums(runId: id, [sum("pytest", cap - 1, cap - 1, cap - 1, cap - 1)])
            try db.addSiftSums(runId: id, [sum("pytest", 5, 5, 5, 5)])
        }
        let sums = try await database.read { try $0.siftSums(runId: id) }
        #expect(sums == [sum("pytest", cap, cap, cap, cap)])
        #expect(
            sum("a", cap, 1, 1, 1).adding(sum("a", cap, cap, cap, 1)) == sum("a", cap, cap, cap, 2))
        #expect(
            SiftRuleSum(
                report: GuestSiftReport(
                    rule: "ls", calls: 1, bytesIn: 1, bytesOut: 2, linesLeftOut: 0))
                == nil)
        try await database.close()
    }
}
