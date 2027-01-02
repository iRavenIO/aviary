import AviaryKit
import Foundation
import Testing

@testable import AviaryStorage

@Suite struct PlaceRecordsTests {
    private let run = RunID(rawValue: "run_01HZ0000000000000000000000")!

    private func record(_ seq: Int, _ prev: String?, _ more: [String: RecordJSON] = [:]) throws
        -> Data
    {
        var members: [String: RecordJSON] = [
            "schema": .string("aviary-event/v1"), "run_id": .string(run.rawValue),
            "device_id": .string("0192f0c4-7b3a-7c1e-8a52-3f1d9e4b6a10"),
            "event_id": .string("0192f0c4-7b3a-7c1e-8a52-3f1d9e4b6a11"), "seq": .int(Int64(seq)),
            "ts": .int(1_766_000_000_000_000), "kind": .string("net"),
            "origin": .string("host.gateway"),
            "trust": .string("host"), "outcome": .string("blocked"),
            "summary": .string("evil.example"),
        ]
        if let prev { members["prev_hash"] = .string(prev) }
        members.merge(more) { $1 }
        return try CanonicalJSON.encode(RecordJSON.object(members))
    }

    private func open() async throws -> (AviaryDatabase, URL) {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let database = try AviaryDatabase(folder: try DataFolder.open(home: home))
        let run = Run(
            id: run, projectId: "p", agentId: "codex", state: .running, cwd: "/p",
            profile: "default",
            filesystemMode: .isolated, guestUser: .agent, networkMode: .allowlist)
        try await database.write { try $0.savePlaceRun(run) }
        return (database, home)
    }

    @Test func aRecordIsKeptAsItCame() async throws {
        let (database, home) = try await open()
        defer { try? FileManager.default.removeItem(at: home) }
        let first = try record(
            1, nil,
            [
                "attrs": .object(["host": .string("evil.example")]),
                "blobs": .object([
                    "body": .object(["sha256": .string("aa"), "sha384": .string("bb")])
                ]),
            ])
        let second = try record(
            2, CanonicalEvent.hash(first),
            [
                "kind": .string("new"), "origin": .string("runtime"), "trust": .string("host"),
                "outcome": .string("odd"), "parent_seq": .int(1),
            ])
        let run = run
        try await database.write { db in
            try db.appendPlaceRecord(run: run, number: 1, record: first)
            try db.appendPlaceRecord(run: run, number: 2, record: second)
        }
        let (events, head) = try await database.read { db in
            (try Event.fetchAll(db), try db.placeHead(run: run))
        }
        #expect(head.number == 2 && head.head == CanonicalEvent.hash(second))
        #expect(events[0].kind == .net && events[0].status == .blocked && events[0].trust == .host)
        #expect(CanonicalEvent.mismatch(of: events[0], in: first) == nil)
        #expect(
            events[1].kind == .system && events[1].source == .agentHook && events[1].parentId == 1)
        #expect(events[1].trust == .agent, "a part that is not known is believed the least")
        #expect(try await database.read { try $0.searchEvents("evil", runId: run) }.count == 2)
        try await database.write { try $0.deletePlaceRun(run) }
        #expect(try await database.read { try $0.placeRuns() }.isEmpty)
        #expect(try await database.read { try Event.fetchCount($0) } == 0)
    }

    @Test func aRecordThatDoesNotGoOnIsRefused() async throws {
        let (database, home) = try await open()
        defer { try? FileManager.default.removeItem(at: home) }
        let run = run
        let first = try record(1, nil)
        try await database.write { try $0.appendPlaceRecord(run: run, number: 1, record: first) }
        let head = CanonicalEvent.hash(first)
        let wrong: [(Int, Data)] = [
            (1, first), (3, try record(3, head)), (2, try record(3, head)), (2, try record(2, nil)),
            (2, try record(2, CanonicalEvent.hash(Data()))), (2, Data("[]".utf8)),
            (2, try record(2, head, ["run_id": .string("run_01HZ0000000000000000000001")])),
        ]
        for (number, bytes) in wrong {
            await #expect(throws: (any Error).self) {
                try await database.write {
                    try $0.appendPlaceRecord(run: run, number: number, record: bytes)
                }
            }
        }
        #expect(try await database.read { try Event.fetchCount($0) } == 1)
    }
}
