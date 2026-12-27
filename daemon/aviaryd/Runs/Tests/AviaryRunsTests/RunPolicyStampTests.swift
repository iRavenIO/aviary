import AviaryConfig
import AviaryKit
import AviaryStorage
import Foundation
import GRDB
import Testing

@testable import AviaryRuns

// The start marker carries the policy stamp or `none`, and the
// installation log gets an entry only when the policy's digest changes. Temporary folders only.

@Suite struct RunPolicyStampTests {
    private func stamp(_ digest: String, version: Int = 3) throws -> PolicyStamp {
        let json = """
            {"id":"acme","version":\(version),"source":"system","sha384":"\(digest)"}
            """
        return try JSONDecoder().decode(PolicyStamp.self, from: Data(json.utf8))
    }

    /// Starts one run per stamp in one database; returns each start marker's attrs and the log.
    private func start(_ stamps: [PolicyStamp?]) async throws -> ([RecordJSON], [InstallLogEntry]) {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("aviary-policy-stamp-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let database = try AviaryDatabase(folder: DataFolder.open(home: home))
        let records = StoredRunRecords(database: database, now: { 1 })
        try await database.write { db in
            try db.execute(
                sql: """
                    INSERT INTO projects (id, path, name, configValid, createdAt)
                    VALUES ('p-abc123', '/work/p', 'p', 1, 5)
                    """)
        }
        var markers: [RecordJSON] = []
        for item in stamps {
            let id = RunID(generator: ULIDGenerator())
            try await database.write {
                try $0.insertRun(
                    Run(
                        id: id, projectId: "p-abc123", agentId: "claude-code", state: .queued,
                        cwd: "/work/p", profile: "default", filesystemMode: .isolated,
                        guestUser: .agent, networkMode: .allowlist, changeApply: .manual))
            }
            try await records.move(id, to: .starting, startedAt: nil, endedAt: nil)
            try await records.setPolicy(id, item)
            try await records.move(id, to: .running, startedAt: 10, endedAt: nil)
            let events = try await database.read {
                try Event.fetchAll(
                    $0, sql: "SELECT * FROM events WHERE runId = ? ORDER BY id",
                    arguments: [id.rawValue])
            }
            if let attrs = events.first?.attrs { markers.append(attrs) }
        }
        let log = try await database.read { try InstallLog.entries(in: $0) }
        try await database.close()
        return (markers, log)
    }

    @Test func theStartMarkerCarriesTheStampOrNone() async throws {
        let digest = String(repeating: "ab", count: 48)
        let (markers, _) = try await start([try stamp(digest), nil])
        guard case .object(let first) = markers[0], case .object(let second) = markers[1] else {
            Issue.record("no attrs")
            return
        }
        #expect(
            first["policy"]
                == .object([
                    "id": .string("acme"), "version": .int(3), "source": .string("system"),
                    "sha384": .string(digest),
                ]))
        #expect(second["policy"] == .string("none"))
        #expect(first["marker"] == .string("start"))
    }

    @Test func theLogGetsAnEntryOnlyWhenTheDigestChanges() async throws {
        let a = String(repeating: "aa", count: 48)
        let b = String(repeating: "bb", count: 48)
        // None first: nothing to say. Then a, a again, b, then gone, then gone again.
        let (_, log) = try await start([
            nil, try stamp(a), try stamp(a), try stamp(b, version: 4), nil, nil,
        ])
        let entries = log.filter { $0.kind == .policy }
        #expect(entries.count == 3)
        let bodies = entries.map { String(decoding: $0.body, as: UTF8.self) }
        #expect(bodies[0].contains(a) && bodies[1].contains(b))
        #expect(bodies[2].contains("\"policy\":\"none\""))
        for body in bodies { #expect(!body.contains("null")) }
    }
}

/// ADR 0015: the record names each document that took part.
@Suite struct RunPolicyLayerStampTests {
    private func stamp(system: String) throws -> PolicyStamp {
        let json = """
            {"id":"acme","version":3,"source":"server","sha384":"s1","fetchedAt":7,"layers":[
             {"id":"acme","version":3,"source":"server","sha384":"s1","fetchedAt":7},
             {"id":"admin","version":1,"source":"system","sha384":"\(system)"}]}
            """
        return try JSONDecoder().decode(PolicyStamp.self, from: Data(json.utf8))
    }

    @Test func theMarkerNamesEveryDocument() throws {
        let record = StoredRunRecords.policyRecord(try stamp(system: "m1"))
        #expect(
            record
                == .object([
                    "id": .string("acme"), "version": .int(3), "source": .string("server"),
                    "sha384": .string("s1"), "fetchedAt": .int(7),
                    "layers": .array([
                        .object([
                            "id": .string("acme"), "version": .int(3), "source": .string("server"),
                            "sha384": .string("s1"), "fetchedAt": .int(7),
                        ]),
                        .object([
                            "id": .string("admin"), "version": .int(1), "source": .string("system"),
                            "sha384": .string("m1"),
                        ]),
                    ]),
                ]))
    }

    @Test func aChangeOfTheSecondDocumentIsAChange() throws {
        let first = PolicyLogStamp(try stamp(system: "m1"))
        let second = PolicyLogStamp(try stamp(system: "m2"))
        #expect(first.sha384 == second.sha384)
        #expect(first.digest != second.digest)
    }
}
