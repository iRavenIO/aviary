import AviaryKit
import AviaryStorage
import Foundation
import GRDB
import Testing

// The version store (E70) and migration 4. Everything is in a temporary home.

@Suite(.serialized) struct FileVersionStoreTests {
    private func store(
        _ f: ServiceFixture, versions: Int = FileVersionStore.maxVersions,
        bytes: Int64 = FileVersionStore.maxStoredBytes
    ) -> FileVersionStore {
        FileVersionStore(
            database: f.database, blobs: BlobStore(folder: f.data), maxVersions: versions,
            maxStoredBytes: bytes)
    }

    private func text(_ s: String) -> (hash: String, size: Int64, data: Data) {
        (ContentHash.sha256Hex(s), Int64(s.utf8.count), Data(s.utf8))
    }

    private func events(_ f: ServiceFixture, kind: String) async throws -> [[String: String]] {
        let run = f.run
        return try await f.database.read { db in
            try Row.fetchAll(
                db, sql: "SELECT * FROM events WHERE runId = ? AND kind = ? ORDER BY id",
                arguments: [run.rawValue, kind]
            ).map { row in
                ["source": row["source"], "trust": row["trust"], "attrs": row["attrs"] ?? ""]
            }
        }
    }

    @Test func createChangeDeleteAreNumberedAndLogged() async throws {
        let f = try await ServiceFixture()
        let s = store(f)
        let one = text("one")
        let two = text("two")
        let a = try await s.record(
            runId: f.run, path: "src/a.txt", ts: 10, hash: one.hash, size: one.size,
            data: one.data, hints: .created)
        let b = try await s.record(
            runId: f.run, path: "src/a.txt", ts: 20, hash: two.hash, size: two.size,
            data: two.data)
        let c = try await s.record(
            runId: f.run, path: "src/a.txt", ts: 30, hash: nil, size: 0, data: nil,
            hints: .removed)
        let d = try await s.record(
            runId: f.run, path: "src/a.txt", ts: 40, hash: one.hash, size: one.size,
            data: one.data)
        guard case .recorded(let v1) = a, case .recorded(let v2) = b, case .recorded(let v3) = c,
            case .recorded(let v4) = d
        else { return failed("not recorded: \(a) \(b) \(c) \(d)") }
        #expect([v1.op, v2.op, v3.op, v4.op] == [.create, .change, .delete, .create])
        let seqs: [Int] = [v1.seq, v2.seq, v3.seq, v4.seq]
        #expect(seqs == [1, 2, 3, 4])
        #expect(v3.hash == nil && v3.size == 0 && !v3.stored)
        let rows = try await s.versions(runId: f.run, path: "src/a.txt")
        #expect(rows.count == 4)
        #expect(try s.content(of: rows[0]) == one.data)
        #expect(try s.content(of: rows[1]) == two.data)
        #expect(try s.content(of: rows[2]) == nil)
        let logged = try await events(f, kind: "file")
        #expect(logged.count == 4)
        #expect(logged[0]["source"] == "host.share")
        #expect(logged[0]["trust"] == "host")
        let attrs =
            try JSONSerialization.jsonObject(
                with: Data((logged[1]["attrs"] ?? "").utf8)) as? [String: String]
        #expect(attrs == ["op": "change", "path": "src/a.txt", "seq": "2"])
    }

    @Test func theBlobGetsAReference() async throws {
        let f = try await ServiceFixture()
        let s = store(f)
        let one = text("kept")
        _ = try await s.record(
            runId: f.run, path: "k.txt", ts: 1, hash: one.hash, size: one.size, data: one.data)
        let refs = BlobRefs(database: f.database, store: BlobStore(folder: f.data))
        #expect(try await refs.referenceCount(one.hash) == 1)
    }

    @Test func sameContentAndSecondDeleteAreNotRecorded() async throws {
        let f = try await ServiceFixture()
        let s = store(f)
        let one = text("one")
        _ = try await s.record(
            runId: f.run, path: "a", ts: 1, hash: one.hash, size: one.size, data: one.data)
        let same = try await s.record(
            runId: f.run, path: "a", ts: 2, hash: one.hash, size: one.size, data: one.data)
        #expect(same == .unchanged)
        _ = try await s.record(
            runId: f.run, path: "a", ts: 3, hash: nil, size: 0, data: nil, hints: .removed)
        let again = try await s.record(
            runId: f.run, path: "a", ts: 4, hash: nil, size: 0, data: nil)
        #expect(again == .unchanged)
        #expect(try await s.versions(runId: f.run).count == 2)
    }

    @Test func aPathNeverSeenThatIsGoneIsADeleteOnlyForAPlainRemoval() async throws {
        let f = try await ServiceFixture()
        let s = store(f)
        // Created and removed inside one debounce window: nothing to record.
        let both = try await s.record(
            runId: f.run, path: "tmp", ts: 1, hash: nil, size: 0, data: nil,
            hints: [.created, .removed])
        #expect(both == .unchanged)
        let plain = try await s.record(
            runId: f.run, path: "x", ts: 1, hash: nil, size: 0, data: nil)
        #expect(plain == .unchanged)
        let r = try await s.record(
            runId: f.run, path: "old", ts: 1, hash: nil, size: 0, data: nil, hints: .removed)
        guard case .recorded(let v) = r else { return failed("no delete") }
        #expect(v.op == .delete)
    }

    @Test func binaryAndLargeKeepTheHashOnly() async throws {
        let f = try await ServiceFixture()
        let s = store(f)
        let hash = ContentHash.sha256Hex("binary")
        let r = try await s.record(
            runId: f.run, path: "x.bin", ts: 1, hash: hash, size: 9_999_999, data: nil)
        guard case .recorded(let v) = r else { return failed("not recorded") }
        #expect(!v.stored && v.hash == hash && v.size == 9_999_999)
        #expect(try s.content(of: v) == nil)
        let refs = BlobRefs(database: f.database, store: BlobStore(folder: f.data))
        #expect(try await refs.referenceCount(hash) == 0)
    }

    @Test func theVersionLimitStopsRecordingAndWritesOneGap() async throws {
        let f = try await ServiceFixture()
        let s = store(f, versions: 3)
        for index in 0..<3 {
            let t = text("v\(index)")
            _ = try await s.record(
                runId: f.run, path: "a", ts: Int64(index), hash: t.hash, size: t.size, data: t.data)
        }
        for index in 3..<8 {
            let t = text("v\(index)")
            let r = try await s.record(
                runId: f.run, path: "b\(index)", ts: Int64(index), hash: t.hash, size: t.size,
                data: t.data)
            #expect(r == .limitReached)
        }
        #expect(try await s.versions(runId: f.run).count == 3)
        #expect(try await events(f, kind: "gap").count == 1)
        #expect(try await events(f, kind: "file").count == 3)
    }

    @Test func theByteLimitStopsRecording() async throws {
        let f = try await ServiceFixture()
        let s = store(f, bytes: 10)
        let a = text("123456")
        let b = text("abcdef")
        let first = try await s.record(
            runId: f.run, path: "a", ts: 1, hash: a.hash, size: a.size, data: a.data)
        let second = try await s.record(
            runId: f.run, path: "b", ts: 2, hash: b.hash, size: b.size, data: b.data)
        guard case .recorded = first else { return failed("first not recorded") }
        #expect(second == .limitReached)
        #expect(try await events(f, kind: "gap").count == 1)
        // The blob of the refused version was not written.
        #expect(try BlobStore(folder: f.data).contains(hash: b.hash) == false)
    }

    // M3: after the gap event nothing more is recorded, and the check touches no table.
    @Test func afterTheGapNothingIsRecordedAndNoQueryIsMade() async throws {
        let f = try await ServiceFixture()
        let s = store(f, bytes: 10)
        let a = text("123456")
        let b = text("abcdef")
        _ = try await s.record(
            runId: f.run, path: "a", ts: 1, hash: a.hash, size: a.size, data: a.data)
        let over = try await s.record(
            runId: f.run, path: "b", ts: 2, hash: b.hash, size: b.size, data: b.data)
        #expect(over == .limitReached)
        // A small text, a binary and a delete all pass the byte test, yet none is recorded.
        let small = text("x")
        let later = [
            try await s.record(
                runId: f.run, path: "c", ts: 3, hash: small.hash, size: small.size,
                data: small.data),
            try await s.record(
                runId: f.run, path: "d", ts: 4, hash: ContentHash.sha256Hex("bin"), size: 3,
                data: nil),
            try await s.record(
                runId: f.run, path: "a", ts: 5, hash: nil, size: 0, data: nil, hints: .removed),
        ]
        #expect(later == [.limitReached, .limitReached, .limitReached])
        #expect(try await s.versions(runId: f.run).count == 1)
        #expect(try await events(f, kind: "gap").count == 1)
        // M2: with the table gone, a change of a stopped run still answers without a query.
        try await f.database.write { try $0.execute(sql: "DROP TABLE file_versions") }
        let again = try await s.record(
            runId: f.run, path: "e", ts: 6, hash: small.hash, size: small.size, data: small.data)
        #expect(again == .limitReached)
    }

    @Test func stopWritesOneGapAndStopsRecording() async throws {
        let f = try await ServiceFixture()
        let s = store(f)
        try await s.stop(runId: f.run, ts: 1, reason: "test")
        try await s.stop(runId: f.run, ts: 2, reason: "test")
        let t = text("x")
        let r = try await s.record(
            runId: f.run, path: "a", ts: 3, hash: t.hash, size: t.size, data: t.data)
        #expect(r == .limitReached)
        #expect(try await events(f, kind: "gap").count == 1)
    }

    // M4: the versions and the blobs of a removed run go.
    @Test func removeRunDeletesVersionsAndTheirBlobs() async throws {
        let f = try await ServiceFixture()
        let s = store(f)
        let t = text("keep me")
        _ = try await s.record(
            runId: f.run, path: "a", ts: 1, hash: t.hash, size: t.size, data: t.data)
        #expect(try BlobStore(folder: f.data).contains(hash: t.hash))
        try await s.removeRun(f.run)
        #expect(try await s.versions(runId: f.run).isEmpty)
        #expect(try BlobStore(folder: f.data).contains(hash: t.hash) == false)
        try await s.removeRun(f.run)
    }

    // H1: a slash hidden in one Character is still a separator.
    @Test func aHiddenSlashIsStillASeparator() {
        #expect(FileVersionStore.isValid(path: "a\u{600}/b"))
        #expect(!FileVersionStore.isValid(path: "a\u{600}/../b"))
        #expect(!FileVersionStore.isValid(path: "a/\u{301}/../b"))
        #expect(!FileVersionStore.isValid(path: "a/\u{301}/"))
    }

    // L6: control and bidi characters of a guest path do not reach the summary.
    @Test func aPathWithControlCharactersIsMadePrintableInTheSummary() async throws {
        let f = try await ServiceFixture()
        let s = store(f)
        let t = text("x")
        _ = try await s.record(
            runId: f.run, path: "a\nforged\u{202E}txt", ts: 1, hash: t.hash, size: t.size,
            data: t.data)
        let summaries = try await f.database.read { db in
            try String.fetchAll(db, sql: "SELECT summary FROM events WHERE kind = 'file'")
        }
        #expect(summaries == ["change a?forged?txt"])
    }

    @Test func hostilePathsAndMismatchedContentAreRefused() async throws {
        let f = try await ServiceFixture()
        let s = store(f)
        let one = text("one")
        for bad in [
            "../x", "/etc/x", "", "a//b", "a/./b", "a\u{0}b", String(repeating: "a", count: 5000),
        ] {
            await #expect(throws: AviaryError.self) {
                _ = try await s.record(
                    runId: f.run, path: bad, ts: 1, hash: one.hash, size: one.size,
                    data: one.data)
            }
        }
        await #expect(throws: AviaryError.self) {
            _ = try await s.record(
                runId: f.run, path: "a", ts: 1, hash: ContentHash.sha256Hex("other"),
                size: one.size, data: one.data)
        }
        await #expect(throws: AviaryError.self) {
            _ = try await s.record(
                runId: f.run, path: "a", ts: 1, hash: "../../etc", size: 1, data: nil)
        }
        #expect(try await s.versions(runId: f.run).isEmpty)
    }

    @Test func contentAboveTheStoredLimitIsRefused() async throws {
        let f = try await ServiceFixture()
        let s = store(f)
        let big = Data(repeating: 0x61, count: FileVersionStore.maxStoredFileBytes + 1)
        await #expect(throws: AviaryError.self) {
            _ = try await s.record(
                runId: f.run, path: "big", ts: 1, hash: ContentHash.sha256Hex(big),
                size: Int64(big.count), data: big)
        }
    }

    @Test func migrationFromThreeAddsTheTableAndKeepsData() async throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("m4-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let folder = try DataFolder.open(home: tmp)
        let upToThree = Migrations.all.filter { $0.version <= 3 }
        let first = try AviaryDatabase(folder: folder, migrations: upToThree)
        let missing = try await first.read { db in
            try db.tableExists("file_versions")
        }
        #expect(!missing)
        try await first.close()
        let second = try AviaryDatabase(folder: folder)
        #expect(
            second.migration.fromVersion == 3 && second.migration.toVersion == SchemaVersion.current
        )
        let (exists, indexes) = try await second.read { db in
            (
                try db.tableExists("file_versions"),
                try String.fetchAll(db, sql: "SELECT name FROM pragma_index_list('file_versions')")
            )
        }
        #expect(exists)
        #expect(indexes.contains("idx_file_versions_run_ts"))
        try await second.close()
    }
}
