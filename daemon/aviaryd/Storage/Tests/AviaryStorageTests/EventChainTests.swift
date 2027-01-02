import AviaryKit
import CryptoKit
import Foundation
import GRDB
import Testing

@testable import AviaryStorage

/// The chain in the one append, the device id,
/// and the blob digests.
@Suite struct EventChainTests {
    /// Text that a program in the VM can choose must not turn an honest run into
    /// one that cannot be sealed: a U+FEFF at the start of a summary, and a summary whose cut
    /// falls between a letter and its accent. An attribute whose name is not ASCII moves to a
    /// blob, so its event is written.
    @Test func hostileTextLeavesTheChainWholeAndTheRunSealed() async throws {
        let f = try Fixture()
        defer { Task { await f.remove() } }
        let run = try await f.run()
        let keys = try await SealKeys.prepare(store: InMemorySealKeyStore(), database: f.database)
        let long = String(repeating: "a", count: 64) + "\u{301}" + String(repeating: "b", count: 99)
        let big: RecordJSON = .object(["t": .string(String(repeating: "x", count: 40_000))])
        try await f.database.write { db in
            for (summary, attrs, tool) in [
                ("\u{FEFF}hidden", RecordJSON.object(["k": .int(1)]), "t"),
                ("name", .object(["\u{E9}": .int(1)]), "t"),
                (long, big, String(repeating: "y", count: 40_000)),
            ] {
                try db.appendEvent(
                    Event(
                        runId: run, id: 0, ts: 100, kind: .net, source: .hostGateway, trust: .host,
                        toolUseId: tool, summary: summary, status: .ok, attrs: attrs))
            }
        }
        #expect(try await f.canonical(run, 1).contains("\"summary\":\"\u{FEFF}hidden\""))
        #expect(try await f.canonical(run, 2).contains(#""attrs_form":"raw""#))
        #expect(try await f.canonical(run, 3).contains(#""summary_cut":true"#))
        #expect(try await f.verify(run) == nil)
        let seal = try await f.database.write {
            try Seals.sealRun(run.rawValue, keys: keys, ts: 200, in: $0)
        }
        #expect(seal?.seq == 3)
    }

    /// The depth limit holds for the columns too. A changed `attrs` or `blobs` column is
    /// a damaged row; without the limit it ends the program on a small stack.
    @Test(arguments: ["attrs", "blobs"])
    func aDeepColumnIsADamagedRow(column: String) async throws {
        let f = try Fixture()
        defer { Task { await f.remove() } }
        let run = try await f.run()
        try await f.add(run, 1)
        try await f.dropChainTriggers()
        for (levels, reads) in [(64, true), (65, false), (100_000, false)] {
            let deep = String(repeating: "[", count: levels) + String(repeating: "]", count: levels)
            try await f.database.write {
                try $0.execute(sql: "UPDATE events SET \(column) = ?", arguments: [deep])
            }
            let row = try await f.database.read { db in
                try Row.fetchOne(db, sql: "SELECT * FROM events").map { try? Event(row: $0) }
            }
            #expect((row.flatMap { $0 } != nil) == reads, "\(column) \(levels)")
        }
        #expect(try await f.verify(run) == .changed(seq: 1))
    }

    /// The writer stores no value that a reader refuses.
    @Test func aValueTooDeepToReadIsNotStored() async throws {
        func nested(_ levels: Int) -> RecordJSON {
            (1..<levels).reduce(.array([])) { value, _ in .array([value]) }
        }
        let f = try Fixture()
        defer { Task { await f.remove() } }
        let run = try await f.run()
        try await f.add(run, 1, attrs: .object(["k": nested(63)]))
        #expect(try await f.canonical(run, 1).contains(#""attrs_form":"raw""#))
        await #expect(throws: (any Error).self) {
            try await f.add(run, 2, attrs: .object(["k": nested(64)]))
        }
        #expect(try await f.verify(run) == nil)
    }

    private struct Fixture {
        let home: URL
        let database: AviaryDatabase
        let folder: DataFolder

        init(migrations: [Migration] = Migrations.all) throws {
            home = try makeTemporaryHome()
            folder = try DataFolder.open(home: home)
            database = try AviaryDatabase(folder: folder, migrations: migrations)
        }

        func remove() async {
            try? await database.close()
            try? FileManager.default.removeItem(at: home)
        }

        func run() async throws -> RunID {
            let id = RunID(generator: ULIDGenerator())
            try await database.write { db in
                try db.execute(
                    sql: """
                        INSERT INTO projects (id, path, name, configValid, createdAt)
                        VALUES ('p-abc123', '/work/p', 'p', 1, 5) ON CONFLICT (id) DO NOTHING
                        """)
                try db.insertRunOfOldSchema(
                    Run(
                        id: id, projectId: "p-abc123", agentId: "claude-code", state: .running,
                        cwd: "/work/p", profile: "default", filesystemMode: .isolated,
                        guestUser: .agent, networkMode: .allowlist, changeApply: .manual))
            }
            return id
        }

        @discardableResult
        func add(
            _ run: RunID, _ n: Int, attrs: RecordJSON? = nil, blobs: RecordJSON? = nil
        ) async throws -> Event {
            try await database.write { db in
                try db.appendEvent(
                    Event(
                        runId: run, id: 0, ts: Int64(100 + n), kind: .net, source: .hostGateway,
                        trust: .host, summary: "e\(n)", status: .ok, attrs: attrs, blobs: blobs))
            }
        }

        /// What someone with write access to the file does first: remove the update trigger.
        func dropChainTriggers() async throws {
            try await database.write { db in
                try db.execute(sql: "DROP TRIGGER IF EXISTS events_chain_update")
                try db.execute(sql: "DROP TRIGGER IF EXISTS events_chain_insert")
            }
        }

        func canonical(_ run: RunID, _ id: Int) async throws -> String {
            let bytes = try await database.read {
                try Data.fetchOne(
                    $0, sql: "SELECT canonical FROM events WHERE runId = ? AND id = ?",
                    arguments: [run.rawValue, id])
            }
            return String(decoding: try #require(bytes), as: UTF8.self)
        }

        func verify(_ run: RunID) async throws -> EventChainFault? {
            try await database.read { try $0.verifyEventChain(runId: run) }
        }
    }

    @Test func migrationFifteenMakesTheTablesAndAStableDeviceId() async throws {
        let f = try Fixture()
        defer { Task { await f.remove() } }
        #expect(Migration0015.version == 15 && Migrations.all[14].version == 15)
        let device = try await f.database.read {
            try String.fetchOne($0, sql: "SELECT deviceId FROM installation")
        }
        let text = try #require(device)
        #expect(text.count == 36 && text == text.lowercased())
        #expect(Array(text)[14] == "4")
        let rows = try await f.database.read {
            try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM installation")
        }
        #expect(rows == 1)
        try await f.database.close()
        let again = try AviaryDatabase(folder: f.folder)
        let second = try await again.read {
            try String.fetchOne($0, sql: "SELECT deviceId FROM installation")
        }
        #expect(second == text)
        try await again.close()
    }

    @Test func eventsChainWithinARunAndTwoRunsChainApart() async throws {
        let f = try Fixture()
        defer { Task { await f.remove() } }
        let a = try await f.run()
        let b = try await f.run()
        let a1 = try await f.add(a, 1)
        let b1 = try await f.add(b, 1)
        let a2 = try await f.add(a, 2)
        #expect(a1.prevHash == nil && b1.prevHash == nil)
        #expect(a2.prevHash == a1.hash)
        #expect(a1.hash != b1.hash)
        #expect(a1.hash?.hasPrefix("sha384:") == true)
        let head = try await f.database.read {
            try String.fetchOne(
                $0, sql: "SELECT chainHead FROM runs WHERE id = ?", arguments: [a.rawValue])
        }
        #expect(head == a2.hash)
        #expect(try await f.verify(a) == nil)
        #expect(try await f.verify(b) == nil)
        // The stored bytes hash to the stored hash.
        let bytes = try await f.database.read {
            try Data.fetchOne(
                $0, sql: "SELECT canonical FROM events WHERE runId = ? AND id = 2",
                arguments: [a.rawValue])
        }
        #expect(CanonicalEvent.hash(try #require(bytes)) == a2.hash)
    }

    @Test func aChangedByteBreaksTheCheckAtThatEvent() async throws {
        let f = try Fixture()
        defer { Task { await f.remove() } }
        let a = try await f.run()
        for n in 1...4 { try await f.add(a, n) }
        try await f.dropChainTriggers()
        try await f.database.write {
            try $0.execute(
                sql: """
                    UPDATE events SET canonical =
                    replace(canonical, '"summary":"e3"', '"summary":"x3"') WHERE id = 3
                    """)
        }
        // The summary is inside the bytes; the record still has the same length.
        #expect(try await f.verify(a) == .changed(seq: 3))
    }

    @Test func aRemovedEventAndAChangedColumnAreFound() async throws {
        let f = try Fixture()
        defer { Task { await f.remove() } }
        let a = try await f.run()
        for n in 1...4 { try await f.add(a, n) }
        try await f.database.write {
            try $0.execute(sql: "UPDATE events SET kind = 'dns' WHERE id = 2")
        }
        #expect(try await f.verify(a) == .changed(seq: 2))
        try await f.database.write {
            try $0.execute(sql: "UPDATE events SET kind = 'net' WHERE id = 2")
            try $0.execute(sql: "DELETE FROM events WHERE id = 2")
        }
        #expect(try await f.verify(a) == .missing(seq: 2))
    }

    @Test func aLegacyRunStaysUnchained() async throws {
        let f = try Fixture()
        defer { Task { await f.remove() } }
        let a = try await f.run()
        // An event with no canonical bytes, as an older version left it, in a run that migration
        // 15 marked legacy.
        try await f.database.write { db in
            try db.execute(sql: "UPDATE runs SET chained = 0 WHERE id = ?", arguments: [a.rawValue])
            try db.execute(
                sql: """
                    INSERT INTO events (runId, id, ts, kind, source, trust, summary, status)
                    VALUES (?, 1, 1, 'net', 'host.gateway', 'host', 'old', 'ok')
                    """, arguments: [a.rawValue])
        }
        let next = try await f.add(a, 2)
        #expect(next.hash == nil && next.prevHash == nil)
        let count = try await f.database.read {
            try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM events WHERE canonical IS NOT NULL")
        }
        #expect(count == 0)
        #expect(try await f.verify(a) == nil)
    }

    @Test func aLargeRecordMovesAttrsToABlob() async throws {
        let f = try Fixture()
        defer { Task { await f.remove() } }
        let a = try await f.run()
        let text = String(repeating: "x", count: 40_000)
        let stored = try await f.add(a, 1, attrs: .object(["text": .string(text)]))
        let bytes = try #require(
            try await f.database.read {
                try Data.fetchOne(
                    $0, sql: "SELECT canonical FROM events WHERE runId = ? AND id = 1",
                    arguments: [a.rawValue])
            })
        let record = String(decoding: bytes, as: UTF8.self)
        #expect(bytes.count < CanonicalEvent.maxBytes && record.contains("attrs_blob"))
        #expect(stored.hash == CanonicalEvent.hash(bytes))
        let data = Data(#"{"text":"\#(text)"}"#.utf8)
        let sha256 = ContentHash.sha256Hex(data)
        #expect(record.contains(sha256) && record.contains(BlobDigests.sha384Hex(data)))
        #expect(try BlobStore(folder: f.folder).get(hash: sha256) == data)
        #expect(try await f.verify(a) == nil)
    }

    @Test func aBlobNamedByAnEventCarriesBothDigests() async throws {
        let f = try Fixture()
        defer { Task { await f.remove() } }
        let a = try await f.run()
        let refs = BlobRefs(database: f.database, store: BlobStore(folder: f.folder))
        let data = Data("hello body".utf8)
        let sha256 = try await refs.store(data, for: a)
        try await f.add(a, 1, blobs: .object(["requestBody": .string(sha256)]))
        let bytes = try #require(
            try await f.database.read {
                try Data.fetchOne(
                    $0, sql: "SELECT canonical FROM events WHERE runId = ? AND id = 1",
                    arguments: [a.rawValue])
            })
        let record = String(decoding: bytes, as: UTF8.self)
        #expect(
            record.contains(
                #""requestBody":{"sha256":"\#(sha256)","sha384":"\#(BlobDigests.sha384Hex(data))"}"#
            ))
        // A name with no stored blob is kept as given, with no SHA-384; the event is not lost.
        let unknown = String(repeating: "c", count: 64)
        try await f.add(a, 2, blobs: .object(["x": .string(unknown)]))
        let second = try #require(
            try await f.database.read {
                try Data.fetchOne(
                    $0, sql: "SELECT canonical FROM events WHERE runId = ? AND id = 2",
                    arguments: [a.rawValue])
            })
        #expect(
            String(decoding: second, as: UTF8.self).contains(
                #""x":{"fault":"missing","sha256":"\#(unknown)"}"#))
        // A blob another writer stored gets its SHA-384 from the file.
        let other = try BlobStore(folder: f.folder).put(Data("by another writer".utf8))
        try await f.add(a, 3, blobs: .object(["y": .string(other)]))
        let third = try await f.database.read { try $0.blobDigest(sha256: other) }
        #expect(third == BlobDigests.sha384Hex(Data("by another writer".utf8)))
    }

    @Test func everyBlobWritePathRecordsItsSHA384() async throws {
        let f = try Fixture()
        defer { Task { await f.remove() } }
        let a = try await f.run()
        let store = BlobStore(folder: f.folder)
        let refs = BlobRefs(database: f.database, store: store)
        let one = Data("one".utf8)
        let two = Data(repeating: 7, count: 200_000)
        let three = Data(repeating: 9, count: 300_000)
        let h1 = try await refs.store(one, for: a)
        // Written by another writer, then referenced.
        let h2 = try store.put(two)
        try await refs.add(h2, for: a)
        // The streaming writer, in chunks.
        let spool = store.openSpool()
        for start in stride(from: 0, to: three.count, by: 64 * 1024) {
            spool.append(Array(three[start..<min(start + 64 * 1024, three.count)]))
        }
        let finished = spool.finish()
        let h3 = try await f.database.write { db in
            try refs.store(spool: finished, for: a, in: db)
        }
        store.removeSpool(finished)
        for (hash, data) in [(h1, one), (h2, two), (h3, three)] {
            let digest = try await f.database.read { try $0.blobDigest(sha256: hash) }
            #expect(digest == BlobDigests.sha384Hex(data))
            #expect(digest == BlobDigests.sha384Hex(try store.get(hash: hash)))
        }
    }

    @Test func aSchemaOlderThan15IsLeftUnchained() async throws {
        let f = try Fixture(migrations: Array(Migrations.all.prefix(14)))
        defer { Task { await f.remove() } }
        let a = try await f.run()
        let event = try await f.add(a, 1)
        #expect(event.hash == nil)
    }

    @Test func rewritingAMiddleEventWithAFixedUpLinkIsFound() async throws {
        let f = try Fixture()
        defer { Task { await f.remove() } }
        let a = try await f.run()
        for n in 1...4 { try await f.add(a, n) }
        try await f.dropChainTriggers()
        // New bytes for event 2, its hash made again, and the link of event 3 made to
        // match. Event 3's own bytes hold the old `prev_hash`, so the walk stops at 3.
        let old = try await f.canonical(a, 2)
        // Only the summary changes ("e2" also occurs in random hex, so the key is part of the match).
        let new = Data(
            old.replacingOccurrences(of: #""summary":"e2""#, with: #""summary":"x2""#).utf8)
        #expect(new != Data(old.utf8))
        try await f.database.write { db in
            try db.execute(
                sql: "UPDATE events SET canonical = ?, hash = ?, summary = 'x2' WHERE id = 2",
                arguments: [new, CanonicalEvent.hash(new)])
            try db.execute(
                sql: "UPDATE events SET prevHash = ? WHERE id = 3",
                arguments: [CanonicalEvent.hash(new)])
        }
        #expect(try await f.verify(a) == .changed(seq: 3))
        #expect(try await f.canonical(a, 3).contains(#""prev_hash":"sha384:"#))
    }

    @Test func anEventNeverFailsToWriteAndItsAttrsMoveToABlob() async throws {
        let f = try Fixture()
        defer { Task { await f.remove() } }
        let a = try await f.run()
        // An integer beyond 2^53, a null in an array, a record over 32 KB.
        let big = try await f.add(a, 1, attrs: .object(["ns": .int(Int64.max)]))
        let nulls = try await f.add(a, 2, attrs: .object(["list": .array([.int(1), .null])]))
        let text = String(repeating: "y", count: 40_000)
        let large = try await f.add(a, 3, attrs: .object(["text": .string(text)]))
        #expect(big.hash != nil && nulls.hash != nil && large.hash != nil)
        let raw1 = try await f.canonical(a, 1)
        #expect(raw1.contains(#""attrs_form":"raw""#) && raw1.contains("attrs_blob"))
        #expect(try await f.canonical(a, 2).contains(#""attrs_form":"raw""#))
        let record3 = try await f.canonical(a, 3)
        #expect(record3.contains("attrs_blob") && !record3.contains("attrs_form"))
        // The raw bytes keep every digit.
        let sha = try #require(
            try await f.database.read {
                try String.fetchOne($0, sql: "SELECT sha FROM blob_refs ORDER BY rowid LIMIT 1")
            })
        let body = String(decoding: try BlobStore(folder: f.folder).get(hash: sha), as: UTF8.self)
        #expect(body.contains("9223372036854775807"))
        #expect(try await f.verify(a) == nil)
    }

    @Test func aHugeBlobsMapOrToolUseIdMovesOrIsCutAndTheEventIsKept() async throws {
        let f = try Fixture()
        defer { Task { await f.remove() } }
        let a = try await f.run()
        var names: [String: RecordJSON] = [:]
        for index in 0..<400 { names["n\(index)"] = .string(String(repeating: "c", count: 64)) }
        _ = try await f.add(a, 1, blobs: .object(names))
        #expect(try await f.canonical(a, 1).contains("blobs_blob"))
        let cut = try await f.database.write { db in
            try db.appendEvent(
                Event(
                    runId: a, id: 0, ts: 500, kind: .tool, source: .hostGateway, trust: .host,
                    toolUseId: String(repeating: "t", count: 40_000), summary: "s", status: .ok))
        }
        #expect(cut.hash != nil)
        #expect(try await f.canonical(a, 2).contains(#""tool_use_id_cut":true"#))
        #expect(try await f.verify(a) == nil)
    }

    @Test func theVerifierComparesEveryColumnTheRecordRepeats() async throws {
        let f = try Fixture()
        defer { Task { await f.remove() } }
        let a = try await f.run()
        for n in 1...3 {
            try await f.add(a, n, attrs: .object(["k": .string("v")]))
        }
        let changes = [
            "summary = 'other'", "status = 'error'", "source = 'host.vm'", "trust = 'agent'",
            "parentId = 1", "toolUseId = 'z'", "endTs = 5", "attrs = '{\"k\":\"w\"}'",
            "blobs = '{\"x\":\"y\"}'",
        ]
        for change in changes {
            try await f.database.write {
                try $0.execute(sql: "UPDATE events SET \(change) WHERE id = 2")
            }
            #expect(try await f.verify(a) == .changed(seq: 2), "\(change)")
            try await f.database.write { db in
                // Put the row back.
                try db.execute(
                    sql: """
                        UPDATE events SET summary = 'e2', status = 'ok', source = 'host.gateway',
                        trust = 'host', parentId = NULL, toolUseId = NULL, endTs = NULL,
                        attrs = '{"k":"v"}', blobs = NULL WHERE id = 2
                        """)
            }
            #expect(try await f.verify(a) == nil, "restored after \(change)")
        }
    }

    @Test func aChainedRunCannotBecomeLegacyByEmptyingItsColumns() async throws {
        let f = try Fixture()
        defer { Task { await f.remove() } }
        let a = try await f.run()
        for n in 1...3 { try await f.add(a, n) }
        // Bytes, hashes and chain head all set to NULL.
        try await f.dropChainTriggers()
        try await f.database.write { db in
            try db.execute(sql: "UPDATE events SET canonical = NULL, hash = NULL, prevHash = NULL")
            try db.execute(sql: "UPDATE runs SET chainHead = NULL")
        }
        #expect(try await f.verify(a) == .changed(seq: 1))
        // A head set with no events at all is also a removed chain.
        let b = try await f.run()
        try await f.database.write {
            try $0.execute(
                sql: "UPDATE runs SET chainHead = 'sha384:x' WHERE id = ?", arguments: [b.rawValue])
        }
        #expect(try await f.verify(b) == .chainRemoved)
    }

    @Test func theStoreRefusesWaysRoundTheChain() async throws {
        let f = try Fixture()
        defer { Task { await f.remove() } }
        let a = try await f.run()
        for n in 1...2 { try await f.add(a, n) }
        // A plain GRDB insert leaves no bytes; the trigger refuses it.
        await #expect(throws: (any Error).self) {
            try await f.database.write { db in
                try Event(
                    runId: a, id: 3, ts: 1, kind: .net, source: .hostGateway, trust: .host,
                    summary: "bypass", status: .ok
                ).insert(db)
            }
        }
        // So does a rewrite of the bytes, the hash or the link.
        for column in ["canonical = x'7b7d'", "hash = 'sha384:x'", "prevHash = 'sha384:x'"] {
            await #expect(throws: (any Error).self) {
                try await f.database.write {
                    try $0.execute(sql: "UPDATE events SET \(column) WHERE id = 2")
                }
            }
        }
        #expect(try await f.verify(a) == nil)
    }

    @Test func aBlobWhoseFileDoesNotMatchItsNameGetsAFaultNotADigest() async throws {
        let f = try Fixture()
        defer { Task { await f.remove() } }
        let a = try await f.run()
        let store = BlobStore(folder: f.folder)
        let sha = try store.put(Data("the real bytes".utf8))
        // The file is changed on disk behind the store.
        try Data("not what the name says".utf8).write(to: try store.path(forHash: sha))
        let refs = BlobRefs(database: f.database, store: store)
        try await refs.add(sha, for: a)
        #expect(try await f.database.read { try $0.blobDigest(sha256: sha) } == nil)
        try await f.add(a, 1, blobs: .object(["b": .string(sha)]))
        let record = try await f.canonical(a, 1)
        #expect(record.contains(#""fault":"#) && !record.contains("sha384"))
        #expect(try await f.verify(a) == nil)
    }

    @Test func aBlobMadeInARolledBackTransactionIsRemoved() async throws {
        let f = try Fixture()
        defer { Task { await f.remove() } }
        let a = try await f.run()
        struct Boom: Error {}
        let text = String(repeating: "z", count: 40_000)
        let data = Data(#"{"text":"\#(text)"}"#.utf8)
        let sha = ContentHash.sha256Hex(data)
        await #expect(throws: Boom.self) {
            try await f.database.write { db in
                try db.appendEvent(
                    Event(
                        runId: a, id: 0, ts: 1, kind: .net, source: .hostGateway, trust: .host,
                        summary: "x", status: .ok, attrs: .object(["text": .string(text)])))
                throw Boom()
            }
        }
        #expect(try BlobStore(folder: f.folder).contains(hash: sha) == false)
    }

    @Test func noOneInsertsIntoEventsOutsideInsertEvent() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let fm = FileManager.default
        let walker = try #require(fm.enumerator(at: root, includingPropertiesForKeys: nil))
        var offenders: [String] = []
        for case let url as URL in walker where url.pathExtension == "swift" {
            let path = url.path
            if path.contains("/Tests/") || path.hasSuffix("Tests.swift")
                || path.contains("/.build/")
            {
                continue
            }
            if path.contains("/Schema/") || path.hasSuffix("/Storage/EventChain.swift") { continue }
            // The copy of a cluster's log, in a database of its own. It takes a record only when that goes on from
            // the last, and chains nothing itself.
            if path.hasSuffix("/Storage/PlaceRecords.swift") { continue }
            let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
            if text.range(
                of: #"(?i)(INSERT|REPLACE)\s+(OR\s+\w+\s+)?INTO\s+["`\[]?(main\.)?["`\[]?events\b"#,
                options: .regularExpression)
                != nil
            {
                offenders.append(path)
            }
        }
        #expect(offenders.isEmpty, "\(offenders)")
    }
}
