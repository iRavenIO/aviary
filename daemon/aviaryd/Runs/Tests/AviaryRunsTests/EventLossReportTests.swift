import AviaryKit
import AviaryStorage
import Foundation
import GRDB
import Synchronization
import Testing

@testable import AviaryRuns

/// A host event that cannot be written reaches the failure path, and no source line
/// drops an event write.
@Suite struct EventLossReportTests {
    final class Seen: Sendable {
        let health = Mutex<[String]>([])
        let losses = Mutex<[(RunID, String)]>([])
    }

    struct Fixture {
        let home: URL
        let database: AviaryDatabase
        let records: StoredRunRecords
        let reporter = EventLossReporter()
        let seen = Seen()
        let run = RunID(generator: ULIDGenerator())

        init() async throws {
            home = FileManager.default.temporaryDirectory
                .appendingPathComponent("aviary-event-loss-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            database = try AviaryDatabase(folder: DataFolder.open(home: home))
            records = StoredRunRecords(database: database, eventLoss: reporter)
            let row = Run(
                id: run, projectId: "p-abc123", agentId: "claude-code", state: .running,
                cwd: "/work/p", profile: "default", filesystemMode: .isolated,
                guestUser: .agent, networkMode: .allowlist, changeApply: .manual, stats: nil)
            try await database.write { db in
                try db.execute(
                    sql: """
                        INSERT INTO projects (id, path, name, configValid, createdAt)
                        VALUES ('p-abc123', '/work/p', 'p', 1, 5)
                        """)
                try db.insertRun(row)
            }
            let seen = self.seen
            reporter.connect(
                health: { text in seen.health.withLock { $0.append(text) } },
                loss: { run, detail in seen.losses.withLock { $0.append((run, detail)) } })
        }

        func remove() async {
            try? await database.close()
            try? FileManager.default.removeItem(at: home)
        }
    }

    /// A mode report is stored with its event, for a restart, and leaves the
    /// other members of `stats`.
    @Test func aModeReportIsStoredForARestart() async throws {
        let f = try await Fixture()
        try await f.records.setFailOpen(f.run)
        for (notice, mode) in [
            (RunHostNotice.permissionMode(.plan), "plan"),
            (.signInEndsSoon, "plan"),
            (.permissionModeUnrecorded, KeptRunLimits.unknownMode),
        ] {
            await f.records.recordHostNotice(f.run, notice)
            #expect(
                try await f.records.storedRun(f.run)?.stats
                    == .object([
                        "failClosed": .bool(false), KeptRunLimits.modeMember: .string(mode),
                    ]))
        }
        try await f.records.setLiveMode(f.run, "default")
        #expect(KeptRunLimits.modePin(try #require(try await f.records.storedRun(f.run))) != nil)
        await f.remove()
    }

    @Test func aStorageFaultOnAHostEventReachesTheHealthAndLeavesALoss() async throws {
        let f = try await Fixture()
        // A read-only connection refuses every write with SQLITE_READONLY, a storage fault.
        try await f.database.write { try $0.execute(sql: "PRAGMA query_only = ON") }
        await f.records.recordHostEvent(f.run, .standby(byHand: false))
        #expect(f.seen.health.withLock { $0.count } == 1)
        let losses = f.seen.losses.withLock { $0 }
        #expect(losses.count == 1)
        #expect(losses.first?.0 == f.run)
        #expect(losses.first?.1.hasPrefix("lifecycle: ") == true)
        await f.remove()
    }

    @Test func aFailureThatIsNotAStorageFaultLeavesALossOnly() async throws {
        let f = try await Fixture()
        try await f.database.write { db in
            try db.execute(
                sql: """
                    CREATE TRIGGER refuse BEFORE INSERT ON events WHEN NEW.kind = 'gap'
                    BEGIN SELECT RAISE(ABORT, 'refused'); END
                    """)
        }
        await f.records.recordBrowserGap(f.run, reason: "the browser closed")
        #expect(f.seen.health.withLock { $0.isEmpty })
        #expect(f.seen.losses.withLock { $0.count } == 1)
        await f.remove()
    }

    @Test func aWrittenEventReportsNothing() async throws {
        let f = try await Fixture()
        await f.records.recordHostEvent(f.run, .standby(byHand: true))
        #expect(f.seen.health.withLock { $0.isEmpty })
        #expect(f.seen.losses.withLock { $0.isEmpty })
        await f.remove()
    }

    // MARK: Source scan

    /// The lines of the statement that starts at `start`: up to the line where its brackets are
    /// closed again (at most 60 lines).
    static func statement(from start: Int, in code: [String]) -> [String] {
        var depth = 0
        var out: [String] = []
        for index in start..<min(code.count, start + 60) {
            out.append(code[index])
            // On the first line only what follows `try?` counts: the brackets before it belong
            // to an enclosing statement, such as a loop.
            var line = Substring(code[index])
            if index == start, let at = code[index].range(of: "try?") {
                line = code[index][at.upperBound...]
            }
            for c in line {
                if c == "{" || c == "(" || c == "[" { depth += 1 }
                if c == "}" || c == ")" || c == "]" { depth -= 1 }
            }
            if depth <= 0 { break }
        }
        return out
    }

    /// The lines of the daemon's sources (tests excluded) that drop an event write.
    static func droppingLines(in root: URL) throws -> [String] {
        let names = [
            "recordHostEvent", "recordHostNotice", "recordMacCopyChange", "recordBrowserStep",
            "recordBrowserGap", "recordPortForwardState", "appendEvent(",
        ]
        var found: [String] = []
        let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)
        while let url = files?.nextObject() as? URL {
            guard url.pathExtension == "swift", !url.path.contains("/Tests/") else { continue }
            let lines = try String(contentsOf: url, encoding: .utf8).components(separatedBy: "\n")
            let code = lines.map { $0.components(separatedBy: "//").first ?? $0 }
            for index in lines.indices {
                let squeezed = code[index].replacingOccurrences(of: " ", with: "")
                let next = index + 1 < lines.count ? code[index + 1] : ""
                var hit = false
                if code[index].contains("try?") {
                    // The enclosing statement: from this line until its brackets close.
                    hit = statement(from: index, in: code).contains { line in
                        names.contains(where: line.contains)
                    }
                } else if names.contains(where: code[index].contains) {
                    hit =
                        squeezed.contains("catch{}")
                        || next.replacingOccurrences(of: " ", with: "").hasPrefix("}catch{}")
                }
                if hit { found.append("\(url.lastPathComponent):\(index + 1): \(lines[index])") }
            }
        }
        return found
    }

    @Test func noSourceLineDropsAnEventWrite() throws {
        var root = URL(fileURLWithPath: #filePath)
        while root.lastPathComponent != "aviaryd" && root.path != "/" {
            root.deleteLastPathComponent()
        }
        try #require(root.lastPathComponent == "aviaryd")
        let found = try Self.droppingLines(in: root)
        #expect(found.isEmpty, "\(found)")
    }

    @Test func theScanFindsADroppedWrite() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("aviary-scan-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try "try? await records.recordHostEvent(id, event)\n".write(
            to: folder.appendingPathComponent("A.swift"), atomically: true, encoding: .utf8)
        try "_ = try? await database.write { try $0.appendEvent(event) }\n".write(
            to: folder.appendingPathComponent("B.swift"), atomically: true, encoding: .utf8)
        try "do { try db.appendEvent(e) } catch {}\n".write(
            to: folder.appendingPathComponent("C.swift"), atomically: true, encoding: .utf8)
        let multiLine = [
            "_ = try? await database.write { db in",
            "    for run in runs {",
            "        try db.appendEvent(event)",
            "    }",
            "}",
            "",
        ].joined(separator: "\n")
        try multiLine.write(
            to: folder.appendingPathComponent("D.swift"), atomically: true, encoding: .utf8)
        #expect(try Self.droppingLines(in: folder).count == 4)
    }
}

// Heartbeats and markers that fail to write.
extension EventLossReportTests {
    @Test func aStorageFaultInAMoveReachesTheHealthAndStillFailsTheMove() async throws {
        let f = try await Fixture()
        try await f.database.write { try $0.execute(sql: "PRAGMA query_only = ON") }
        await #expect(throws: AviaryError.self) {
            try await f.records.move(f.run, to: .completed, startedAt: 1, endedAt: 2)
        }
        #expect(f.seen.health.withLock { $0.count } >= 1)
        // A move is no event: it leaves no loss.
        #expect(f.seen.losses.withLock { $0.isEmpty })
        await f.remove()
    }

    @Test func everyLiveRunIsNamedWhenTheFirstMarkerFails() async throws {
        let f = try await Fixture()
        let second = RunID(generator: ULIDGenerator())
        try await f.database.write { db in
            try db.insertRun(
                Run(
                    id: second, projectId: "p-abc123", agentId: "claude-code", state: .paused,
                    cwd: "/work/p", profile: "default", filesystemMode: .isolated,
                    guestUser: .agent, networkMode: .allowlist, changeApply: .manual))
            try db.execute(
                sql: """
                    CREATE TRIGGER refuse BEFORE INSERT ON events WHEN NEW.kind = 'lifecycle'
                    BEGIN SELECT RAISE(ABORT, 'refused'); END
                    """)
        }
        await SleepMarkers.write("sleep", ts: 5, database: f.database, eventLoss: f.reporter)
        let named = Set(f.seen.losses.withLock { $0.map(\.0) })
        #expect(named == [f.run, second])
        await f.remove()
    }

    @Test func aStorageFaultWithNoRunListGoesToTheHealthDirectly() async throws {
        let f = try await Fixture()
        // The write cannot even begin, so no live run can be named.
        try await f.database.write { try $0.execute(sql: "PRAGMA query_only = ON") }
        await SleepMarkers.write("wake", ts: 5, database: f.database, eventLoss: f.reporter)
        #expect(f.seen.health.withLock { $0.count } == 1)
        #expect(f.seen.losses.withLock { $0.isEmpty })
        await f.remove()
    }

    @Test func aBeatCancelledByTheRunsEndIsNoLoss() async throws {
        let f = try await Fixture()
        struct Boom: Error {}
        let run = f.run
        let reporter = f.reporter
        RunHeartbeats.beatFailed(CancellationError(), run: run, eventLoss: reporter)
        #expect(f.seen.losses.withLock { $0.isEmpty })
        // Any other failure is a loss, also one that comes while the run ends.
        let ending = Task {
            while !Task.isCancelled { await Task.yield() }
            RunHeartbeats.beatFailed(Boom(), run: run, eventLoss: reporter)
        }
        ending.cancel()
        await ending.value
        #expect(f.seen.losses.withLock { $0.count } == 1)
        await f.remove()
    }
}
