import AviaryKit
import AviaryStorage
import CryptoKit
import Foundation
import GRDB
import Synchronization
import Testing

@testable import AviaryGateway

// The `event` and `capture` records through `RecordSink`. Every test runs in a fresh
// temporary home; nothing reads or changes the real `~/.aviary` or the Application Support folder.

/// One capture chunk. A last chunk carries the size and SHA-384 of `whole` (the bytes of every
/// chunk of the part), or of `bytes` alone when the part has one chunk; `sha384` overrides.
private func chunk(
    _ key: UInt64, _ part: String, _ seq: Int, _ bytes: [UInt8], last: Bool = false,
    cut: Bool = false, whole: [UInt8]? = nil, size: UInt64? = nil, sha384: String? = nil
) -> GatewayRecordMessage {
    var c = GatewayCapture(
        exchange: key, part: part, seq: seq, data: bytes, last: last, cut: cut)
    if last {
        let all = whole ?? bytes
        c.size = size ?? UInt64(all.count)
        c.sha384 = sha384 ?? sha384Hex(all)
    }
    return .capture(c)
}

func sha384Hex(_ bytes: [UInt8]) -> String {
    SHA384.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
}

private func event(
    kind: String = "assistant", origin: String = "response", status: String = "ok",
    toolUseId: String = "", summary: String = "hello", attrs: [String: GatewayAttr] = [:],
    text: String = "", textCut: Bool = false
) -> GatewayEvent {
    GatewayEvent(
        ts: 1_700_000_000_000_000, kind: kind, origin: origin, status: status,
        toolUseId: toolUseId, summary: summary, attrs: attrs, text: text, textCut: textCut)
}

private func exchange(
    _ id: UInt64, key: UInt64 = 0, decision: String = "allowed"
) -> GatewayExchange {
    GatewayExchange(
        id: id, connectionId: 1, ts: 1_700_000_000_100_000, method: "POST",
        host: "api.anthropic.com", path: "/v1/messages", status: decision == "allowed" ? 200 : 0,
        bytesUp: 10, bytesDown: 20, durationMs: 5, ruleId: "rule-1", decision: decision,
        reason: decision == "allowed" ? "" : "denied", captureKey: key)
}

@Suite struct EventSinkTests {
    private final class Fixture: Sendable {
        let home: URL
        let database: AviaryDatabase
        let sink: RecordSink
        let blobs: BlobStore

        init() throws {
            home = FileManager.default.temporaryDirectory.appendingPathComponent(
                "aviary-event-sink-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            let folder = try DataFolder.open(home: home)
            database = try AviaryDatabase(folder: folder)
            blobs = BlobStore(folder: folder)
            sink = RecordSink(
                database: database,
                limits: RecordSink.Limits(
                    commitFloor: .milliseconds(5), commitCeiling: .milliseconds(250),
                    maxQueuedRecordsPerVM: 64, maxQueuedAlertsPerVM: 4, maxDropKindsPerVM: 4,
                    overflowLogInterval: .seconds(3600)),
                log: { _ in })
        }

        func remove() async {
            await sink.flush()
            try? await database.close()
            try? FileManager.default.removeItem(at: home)
        }

        func send(_ message: GatewayRecordMessage, helper: GatewayHelper = .proxy) {
            sink.receive(vm: vm, record: GatewayRecord(helper: helper, message: message))
        }

        func events() async throws -> [Event] {
            await sink.flush()
            return try await database.read {
                try Event.fetchAll(
                    $0,
                    sql: "SELECT * FROM events WHERE runId = ? AND kind != 'loss' ORDER BY id",
                    arguments: [run.rawValue])
            }
        }

        /// The `loss` events of the run, kept apart from `events()`.
        func lossEvents() async throws -> [Event] {
            await sink.flush()
            return try await database.read {
                try Event.fetchAll(
                    $0, sql: "SELECT * FROM events WHERE runId = ? AND kind = 'loss' ORDER BY id",
                    arguments: [run.rawValue])
            }
        }

        func hash(_ event: Event, _ name: String) -> String? {
            guard case .object(let members)? = event.blobs, case .string(let h)? = members[name]
            else { return nil }
            return h
        }

        /// The spool files left in the blob store.
        func spools() -> [String] {
            (try? FileManager.default.contentsOfDirectory(atPath: blobs.spoolFolder.path)) ?? []
        }

        func count(_ sql: String) async throws -> Int {
            try await database.read { try Int.fetchOne($0, sql: sql) ?? 0 }
        }
    }

}

private let run = RunID(ulid: ULID(value: 1))
private let vm: VMID = "vm-001"

extension EventSinkTests {
    // MARK: Events

    @Test func aRequestEventIsAgentTrustAndAResponseEventIsHostTrust() async throws {
        let f = try Fixture()
        f.sink.bind(vm: vm, run: run)
        f.send(.event(event(kind: "user", origin: "request", summary: "fix it")))
        f.send(
            .event(
                event(
                    kind: "tool", origin: "response", status: "running", toolUseId: "toolu_1",
                    summary: "Bash ls", attrs: ["tool": .string("Bash"), "turn": .int(2)])))
        let rows = try await f.events()
        #expect(rows.count == 2)
        #expect(rows[0].kind == .user && rows[0].trust == .agent && rows[0].source == .hostGateway)
        #expect(rows[0].attrs == .object(["origin": .string("request")]))
        #expect(rows[1].kind == .tool && rows[1].trust == .host && rows[1].status == .running)
        #expect(rows[1].toolUseId == "toolu_1" && rows[1].id == 2)
        #expect(
            rows[1].attrs
                == .object([
                    "origin": .string("response"), "tool": .string("Bash"), "turn": .int(2),
                ]))
        #expect(f.sink.counters.failedRows == 0)
        await f.remove()
    }

    /// Security negative test: the sender cannot choose the origin that sets the trust by putting
    /// its own `origin` in attrs; the sink's value wins.
    @Test func anAttrsOriginCannotOverrideTheTrust() async throws {
        let f = try Fixture()
        f.sink.bind(vm: vm, run: run)
        f.send(
            .event(event(kind: "user", origin: "request", attrs: ["origin": .string("response")])))
        let rows = try await f.events()
        #expect(rows[0].trust == .agent)
        #expect(rows[0].attrs == .object(["origin": .string("request")]))
        await f.remove()
    }

    @Test func aTextIsABlobNamedTextAndTheFirst8KiBAreSearchable() async throws {
        let f = try Fixture()
        f.sink.bind(vm: vm, run: run)
        let text = String(repeating: "a", count: 8191) + "é" + String(repeating: "z", count: 9000)
        f.send(.event(event(kind: "user", origin: "request", text: text, textCut: true)))
        let rows = try await f.events()
        let sha = try #require(f.hash(rows[0], "text"))
        #expect(try f.blobs.get(hash: sha) == Data(text.utf8))
        #expect(rows[0].attrs == .object(["origin": .string("request"), "textCut": .int(1)]))
        let content = try await f.database.read {
            try String.fetchOne(
                $0, sql: "SELECT content FROM events_fts WHERE runId = ?",
                arguments: [run.rawValue])
        }
        // 8191 one-byte characters, then a two-byte one that would pass the limit: cut before it.
        #expect(content == String(repeating: "a", count: 8191))
        #expect(try await f.count("SELECT COUNT(*) FROM blob_refs") == 1)
        await f.remove()
    }

    @Test func anEventWithoutTextHasNoBlobs() async throws {
        let f = try Fixture()
        f.sink.bind(vm: vm, run: run)
        f.send(.event(event()))
        let rows = try await f.events()
        #expect(rows[0].blobs == nil)
        #expect(try await f.count("SELECT COUNT(*) FROM blob_refs") == 0)
        await f.remove()
    }

    /// Security negative test: a record whose kind, origin or status is not one the wire allows
    /// (as if the decoder were bypassed) writes no row and does not stop the batch.
    @Test func anUnknownKindOriginOrStatusWritesNoRow() async throws {
        let f = try Fixture()
        f.sink.bind(vm: vm, run: run)
        f.send(.event(event(kind: "alert")))
        f.send(.event(event(kind: "note")))
        f.send(.event(event(origin: "both")))
        f.send(.event(event(status: "blocked")))
        f.send(.event(event(summary: "good one")))
        let rows = try await f.events()
        #expect(rows.map(\.summary) == ["good one"])
        #expect(f.sink.counters.failedRows == 4)
        // The refused rows are one `row` loss event, never a silent count.
        let losses = try await f.lossEvents()
        #expect(losses.count == 1)
        if case .object(let a)? = losses.first?.attrs {
            #expect(a["what"] == .string("row") && a["count"] == .int(4))
        }
        await f.remove()
    }

    /// Security negative test: `event` and `capture` are the proxy's records. From the injector
    /// or the netstack they are refused and nothing is stored.
    @Test func eventAndCaptureRecordsFromOtherHelpersAreRefused() async throws {
        let f = try Fixture()
        f.sink.bind(vm: vm, run: run)
        for helper in [GatewayHelper.netstack, .injector] {
            f.send(.event(event()), helper: helper)
            f.send(chunk(7, "request-body", 0, [1], last: true), helper: helper)
        }
        f.send(.exchange(exchange(1, key: 7)))
        let rows = try await f.events()
        #expect(rows.count == 1 && rows[0].kind == .net && rows[0].blobs == nil)
        #expect(f.sink.counters.refused == 4)
        await f.remove()
    }

    // MARK: The end of a turn

    @Test func aTurnEndsOnAnAnswersContextEventWithEndTurn() async throws {
        let f = try Fixture()
        let calls = Mutex<[Int?]>([])
        f.sink.setTurnEnd { _, turn in calls.withLock { $0.append(turn) } }
        f.sink.bind(vm: vm, run: run)
        let end: [String: GatewayAttr] = ["stopReason": .string("end_turn"), "turn": .int(3)]
        f.send(.event(event(kind: "context", attrs: end)))
        // Not a turn end: a tool stop, a side call, a request, a non-context event.
        f.send(.event(event(kind: "context", attrs: ["stopReason": .string("tool_use")])))
        f.send(.event(event(kind: "context", attrs: end.merging(["side": .int(1)]) { $1 })))
        f.send(.event(event(kind: "context", origin: "request", attrs: end)))
        f.send(.event(event(kind: "assistant", attrs: end)))
        // A turn end with no turn number.
        f.send(.event(event(kind: "context", attrs: ["stopReason": .string("end_turn")])))
        _ = try await f.events()
        #expect(calls.withLock { $0 } == [3, nil])
        await f.remove()
    }

    @Test func aTurnEndOfAnUnboundVMOrFromAnotherHelperCallsNothing() async throws {
        let f = try Fixture()
        let calls = Mutex(0)
        f.sink.setTurnEnd { _, _ in calls.withLock { $0 += 1 } }
        let end: [String: GatewayAttr] = ["stopReason": .string("end_turn")]
        f.send(.event(event(kind: "context", attrs: end)))
        f.sink.bind(vm: vm, run: run)
        f.send(.event(event(kind: "context", attrs: end)), helper: .injector)
        _ = try await f.events()
        #expect(calls.withLock { $0 } == 0)
        await f.remove()
    }

    // MARK: Captures

    /// Security negative test: with `recordBodies` false no byte of a body reaches the disk, not
    /// even as a spool file, and the headers and the metadata stay. A body sent before its
    /// headers, or alone, is no loss. The next run of the VM keeps its bodies again.
    @Test func withoutRecordBodiesNoBodyByteReachesTheStore() async throws {
        let f = try Fixture()
        let marker = Array("SECRET-BODY-MARKER".utf8)
        f.sink.bind(vm: vm, run: run, recordBodies: false)
        f.send(chunk(5, "request-body", 0, marker))
        f.send(chunk(5, "response-body", 0, marker, last: true, cut: true))
        #expect(f.spools().isEmpty)
        f.send(chunk(5, "request-body", 1, marker, last: true, whole: marker + marker))
        f.send(chunk(5, "request-headers", 0, Array("[[\"host\",\"a\"]]".utf8), last: true))
        f.send(chunk(5, "response-headers", 0, Array("[]".utf8), last: true))
        f.send(.exchange(exchange(1, key: 5)))
        f.send(chunk(6, "request-body", 0, marker, last: true))
        f.send(.exchange(exchange(2, key: 6)))
        let rows = try await f.events()
        #expect(rows.count == 2 && rows.allSatisfy { $0.kind == .net })
        for row in rows {
            #expect(f.hash(row, "requestBody") == nil && f.hash(row, "responseBody") == nil)
        }
        #expect(f.hash(rows[0], "requestHeaders") != nil)
        #expect(f.hash(rows[0], "responseHeaders") != nil)
        #expect(try await f.lossEvents().isEmpty)
        #expect(
            try await f.count(
                "SELECT count(*) FROM exchanges WHERE requestBlob IS NOT NULL "
                    + "OR responseBlob IS NOT NULL") == 0)
        #expect(try await f.count("SELECT count(*) FROM exchanges") == 2)
        for bytes in [marker, marker + marker] {
            let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            #expect(throws: (any Error).self) { try f.blobs.get(hash: hash) }
        }

        await f.sink.unbind(vm: vm)
        f.sink.bind(vm: vm, run: run)
        f.send(chunk(7, "request-body", 0, marker, last: true))
        f.send(.exchange(exchange(3, key: 7)))
        let last = try #require(try await f.events().last)
        let hash = try #require(f.hash(last, "requestBody"))
        #expect(try f.blobs.get(hash: hash) == Data(marker))
        await f.remove()
    }

    @Test func capturedPartsBecomeBlobsOfTheNetEventAndTheExchangeRow() async throws {
        let f = try Fixture()
        f.sink.bind(vm: vm, run: run)
        // The request body comes in three chunks, in order.
        f.send(chunk(5, "request-headers", 0, Array("[[\"host\",\"a\"]]".utf8), last: true))
        f.send(chunk(5, "request-body", 0, [1, 2]))
        f.send(chunk(5, "request-body", 1, [3]))
        f.send(chunk(5, "request-body", 2, [4, 5], last: true, whole: [1, 2, 3, 4, 5]))
        f.send(chunk(5, "response-headers", 0, Array("[]".utf8), last: true))
        f.send(chunk(5, "response-body", 0, [9, 9, 9], last: true, cut: true))
        f.send(.exchange(exchange(1, key: 5)))
        let all = try await f.events() + f.lossEvents()
        // The cut response body is stored and gets its loss event.
        #expect(all.count == 2 && all[1].kind == .loss)
        let rows = all.filter { $0.kind == .net }
        #expect(rows.count == 1 && rows[0].kind == .net)
        let names = ["requestHeaders", "requestBody", "responseHeaders", "responseBody"]
        for name in names { #expect(f.hash(rows[0], name) != nil, "\(name)") }
        let body = try #require(f.hash(rows[0], "requestBody"))
        #expect(try f.blobs.get(hash: body) == Data([1, 2, 3, 4, 5]))
        let response = try #require(f.hash(rows[0], "responseBody"))
        #expect(try f.blobs.get(hash: response) == Data([9, 9, 9]))
        guard case .object(let attrs)? = rows[0].attrs else {
            Issue.record("no attrs")
            return
        }
        #expect(attrs["responseBodyCut"] == .int(1))
        #expect(attrs["requestBodyCut"] == nil)
        let columns = try await f.database.read { db -> [String?] in
            let row = try Row.fetchOne(db, sql: "SELECT requestBlob, responseBlob FROM exchanges")
            return [row?["requestBlob"], row?["responseBlob"]]
        }
        #expect(columns == [body, response])
        #expect(
            try await f.count("SELECT COUNT(*) FROM blob_refs WHERE runId = '\(run.rawValue)'") == 4
        )
        // Nothing is stored outside the test's own home.
        for name in names {
            let sha = try #require(f.hash(rows[0], name))
            #expect(try f.blobs.path(forHash: sha).path.hasPrefix(f.home.path))
        }
        #expect(f.sink.counters.failedRows == 0 && f.sink.counters.blobFailures == 0)
        await f.remove()
    }

    // MARK: Full bodies

    /// A 300 MiB part in 64 KiB chunks is stored whole, its digest checked, and the daemon's
    /// resident memory stays flat: no `Data` of the whole part is ever made.
    @Test func a300MiBPartIsStoredWholeWithFlatMemory() async throws {
        let f = try Fixture()
        f.sink.bind(vm: vm, run: run)
        let chunkBytes = GatewayWire.maxCaptureChunkBytes
        let chunks = (300 << 20) / chunkBytes
        var sha256 = SHA256()
        var sha384 = SHA384()
        var piece = [UInt8](repeating: 0, count: chunkBytes)
        let start = residentBytes()
        var peak = start
        for seq in 0..<chunks {
            for i in stride(from: 0, to: chunkBytes, by: 512) {
                piece[i] = UInt8(truncatingIfNeeded: seq &+ i)
            }
            sha256.update(data: piece)
            sha384.update(data: piece)
            let last = seq == chunks - 1
            var c = GatewayCapture(
                exchange: 8, part: "response-body", seq: seq, data: piece, last: last, cut: false)
            if last {
                c.size = UInt64(chunks * chunkBytes)
                c.sha384 = sha384.finalize().map { String(format: "%02x", $0) }.joined()
            }
            f.send(.capture(c))
            if seq % 256 == 0 { peak = max(peak, residentBytes()) }
        }
        f.send(.exchange(exchange(1, key: 8)))
        let rows = try await f.events()
        peak = max(peak, residentBytes())
        #expect(rows.count == 1 && rows[0].kind == .net, "\(rows.map(\.kind))")
        let want = sha256.finalize().map { String(format: "%02x", $0) }.joined()
        #expect(f.hash(rows[0], "responseBody") == want)
        #expect(try f.blobs.contains(hash: want))
        #expect(peak < start + (96 << 20), "resident memory rose \((peak - start) >> 20) MiB")
        #expect(f.spools().isEmpty, "spool files left: \(f.spools())")
        await f.remove()
    }

    /// Security negative: a part whose bytes do not match the size or SHA-384 of its last chunk
    /// is stored as it came and gets a `loss` event; it is never passed off as whole.
    @Test func aDigestMismatchGivesALossEvent() async throws {
        let f = try Fixture()
        f.sink.bind(vm: vm, run: run)
        f.send(chunk(4, "request-body", 0, [1, 2]))
        f.send(chunk(4, "request-body", 1, [3], last: true, whole: [1, 2, 9]))
        f.send(chunk(4, "response-body", 0, [5], last: true, size: 2))
        f.send(.exchange(exchange(1, key: 4)))
        let rows = try await f.events() + f.lossEvents()
        #expect(rows.map(\.kind) == [.net, .loss, .loss])
        for row in rows.dropFirst() {
            guard case .object(let a)? = row.attrs else {
                Issue.record("no attrs")
                continue
            }
            #expect(a["what"] == .string("capture") && a["reason"] == .string("digest mismatch"))
            #expect(a["count"] == .int(1))
        }
        let body = try #require(f.hash(rows[0], "requestBody"))
        #expect(try f.blobs.get(hash: body) == Data([1, 2, 3]))
        #expect(f.spools().isEmpty)
        await f.remove()
    }

    /// A run that stops removes the spool files of its open parts.
    @Test func aStoppedRunRemovesItsSpoolFiles() async throws {
        let f = try Fixture()
        f.sink.bind(vm: vm, run: run)
        f.send(chunk(6, "request-body", 0, [1, 2, 3]))
        f.send(chunk(7, "response-body", 0, [4]))
        #expect(f.spools().count == 2)
        await f.sink.unbind(vm: vm)
        #expect(f.spools().isEmpty, "spool files left: \(f.spools())")
        await f.remove()
    }

    @Test func aBlockedExchangeKeepsItsCapturedRequest() async throws {
        let f = try Fixture()
        f.sink.bind(vm: vm, run: run)
        f.send(chunk(3, "request-body", 0, [1], last: true))
        f.send(.exchange(exchange(1, key: 3, decision: "blocked")))
        let rows = try await f.events()
        #expect(rows[0].kind == .blocked && f.hash(rows[0], "requestBody") != nil)
        await f.remove()
    }

    /// An exchange whose `captureKey` has no capture gets no blobs and is no failure.
    @Test func anExchangeWithACaptureKeyButNoCaptureHasNoBlobs() async throws {
        let f = try Fixture()
        f.sink.bind(vm: vm, run: run)
        f.send(.exchange(exchange(1, key: 99)))
        f.send(.exchange(exchange(2, key: 0)))
        let rows = try await f.events()
        #expect(rows.count == 2 && rows.allSatisfy { $0.blobs == nil })
        let columns = try await f.database.read { db -> [String?] in
            let row = try Row.fetchOne(
                db, sql: "SELECT requestBlob, responseBlob FROM exchanges WHERE id = ?",
                arguments: [RecordSink.storedID(.proxy, 1)])
            return [row?["requestBlob"], row?["responseBlob"]]
        }
        #expect(columns == [nil, nil])
        #expect(f.sink.counters.failedRows == 0 && f.sink.counters.blobFailures == 0)
        #expect(try await f.count("SELECT COUNT(*) FROM blob_refs") == 0)
        await f.remove()
    }

    /// Security negative test: chunks that break the rules never reach a blob.
    @Test func badChunksDropTheirPartAndNothingElse() async throws {
        let f = try Fixture()
        f.sink.bind(vm: vm, run: run)
        // Out of order: seq 1 first.
        f.send(chunk(1, "request-body", 1, [1], last: true))
        // A duplicate chunk.
        f.send(chunk(2, "request-body", 0, [1]))
        f.send(chunk(2, "request-body", 0, [1], last: true))
        // A chunk after the last.
        f.send(chunk(3, "request-body", 0, [1], last: true))
        f.send(chunk(3, "request-body", 1, [2], last: true))
        // A part that never ends.
        f.send(chunk(4, "request-body", 0, [1]))
        // A good part of exchange 3 stays.
        f.send(chunk(3, "response-body", 0, [7], last: true))
        for key in 1...4 { f.send(.exchange(exchange(UInt64(key), key: UInt64(key)))) }
        // The dropped parts are `capture` loss events, kept apart here.
        let rows = try await f.events()
        #expect(rows.count == 4)
        for row in rows.prefix(2) { #expect(row.blobs == nil) }
        #expect(f.hash(rows[2], "requestBody") == nil && f.hash(rows[2], "responseBody") != nil)
        #expect(rows[3].blobs == nil)
        #expect(f.sink.counters.captureDrops >= 3)
        await f.remove()
    }

    @Test func aRunThatEndsDropsItsOpenCaptures() async throws {
        let f = try Fixture()
        f.sink.bind(vm: vm, run: run)
        f.send(chunk(5, "request-body", 0, [1], last: true))
        await f.sink.unbind(vm: vm)
        f.sink.bind(vm: vm, run: run)
        f.send(.exchange(exchange(1, key: 5)))
        let rows = try await f.events()
        #expect(rows.count == 1 && rows[0].blobs == nil)
        await f.remove()
    }

    @Test func aCaptureOfAnUnboundVMIsNotKept() async throws {
        let f = try Fixture()
        f.send(chunk(5, "request-body", 0, [1], last: true))
        f.sink.bind(vm: vm, run: run)
        f.send(.exchange(exchange(1, key: 5)))
        let rows = try await f.events()
        #expect(rows.count == 1 && rows[0].blobs == nil)
        await f.remove()
    }

    @Test func theBlobsGoWhenTheRunsReferencesGo() async throws {
        let f = try Fixture()
        f.sink.bind(vm: vm, run: run)
        f.send(chunk(5, "request-body", 0, [1, 2, 3], last: true))
        f.send(.exchange(exchange(1, key: 5)))
        f.send(.event(event(kind: "user", origin: "request", text: "long text")))
        let rows = try await f.events()
        let shas = [
            try #require(f.hash(rows[1], "text")), try #require(f.hash(rows[0], "requestBody")),
        ]
        for sha in shas { #expect(try f.blobs.contains(hash: sha)) }
        let refs = BlobRefs(database: f.database, store: f.blobs)
        let deleted = try await refs.removeAll(for: run)
        #expect(deleted == Set(shas))
        for sha in shas { #expect(try !f.blobs.contains(hash: sha)) }
        #expect(try await f.count("SELECT COUNT(*) FROM blob_refs") == 0)
        await f.remove()
    }

    @Test func aBlobOfTwoRunsStaysUntilTheLastRunGoes() async throws {
        let f = try Fixture()
        let other = RunID(ulid: ULID(value: 2))
        f.sink.bind(vm: vm, run: run)
        f.sink.bind(vm: "vm-002", run: other)
        for machine in [vm, "vm-002"] as [VMID] {
            f.sink.receive(
                vm: machine,
                record: GatewayRecord(
                    helper: .proxy, message: chunk(5, "request-body", 0, [4, 4], last: true)))
            f.sink.receive(
                vm: machine,
                record: GatewayRecord(helper: .proxy, message: .exchange(exchange(1, key: 5))))
        }
        let rows = try await f.events()
        let sha = try #require(f.hash(rows[0], "requestBody"))
        let refs = BlobRefs(database: f.database, store: f.blobs)
        #expect(try await refs.removeAll(for: run).isEmpty)
        #expect(try f.blobs.contains(hash: sha))
        #expect(try await refs.removeAll(for: other) == [sha])
        await f.remove()
    }

    /// The cache keys reach the stored attrs; an event without them
    /// is unchanged.
    @Test func theCacheKeysAreStored() async throws {
        let f = try Fixture()
        f.sink.bind(vm: vm, run: run)
        f.send(
            .event(
                event(
                    kind: "context", summary: "m",
                    attrs: [
                        "cacheWrite5mTokens": .int(1), "cacheWrite1hTokens": .int(2),
                        "sinceLastMs": .int(3), "cacheExpectedTokens": .int(4),
                        "cacheState": .string("miss"),
                    ])))
        f.send(
            .event(event(kind: "context", summary: "plain", attrs: ["cacheReadTokens": .int(9)])))
        let rows = try await f.events()
        #expect(rows.count == 2)
        guard case .object(let a)? = rows[0].attrs, case .object(let b)? = rows[1].attrs else {
            Issue.record("no attrs")
            return
        }
        #expect(a["cacheWrite5mTokens"] == .int(1) && a["cacheWrite1hTokens"] == .int(2))
        #expect(a["sinceLastMs"] == .int(3) && a["cacheExpectedTokens"] == .int(4))
        #expect(a["cacheState"] == .string("miss"))
        #expect(
            b["cacheState"] == nil && b["sinceLastMs"] == nil && b["cacheReadTokens"] == .int(9))
    }

    /// The class and the MCP groups of a `context` record reach the stored
    /// event, where `Event.requestClass` and `Event.mcpServers` read them. Security negative
    /// test: an attr named `mcpServers` from the sender never stands in for the checked list.
    @Test func theContextKeysAreStored() async throws {
        let f = try Fixture()
        f.sink.bind(vm: vm, run: run)
        var e = event(
            kind: "context", summary: "m",
            attrs: [
                "requestClass": .string("subagent"), "mcpToolDefsBytes": .int(30),
                "contextWindow": .int(200_000),
            ])
        e.mcpServers = [
            MCPServerUse(server: "github", tools: 2, bytes: 20),
            MCPServerUse(server: "other", tools: 1, bytes: 10),
        ]
        f.send(.event(e))
        f.send(
            .event(
                event(
                    kind: "context", summary: "old",
                    attrs: ["mcpServers": .string("forged"), "mcpToolDefsBytes": .int(0)])))
        let rows = try await f.events()
        #expect(rows.count == 2)
        #expect(rows[0].requestClass == .subagent)
        #expect(rows[0].mcpServers == e.mcpServers)
        #expect(rows[1].requestClass == nil && rows[1].mcpServers.isEmpty)
        if case .object(let attrs)? = rows[1].attrs {
            #expect(attrs["mcpServers"] == nil)
        } else {
            Issue.record("no attrs")
        }
        await f.remove()
    }
}

/// The resident memory of this process, in bytes.
func residentBytes() -> UInt64 {
    var info = mach_task_basic_info()
    var count = mach_msg_type_number_t(
        MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
        }
    }
    return result == KERN_SUCCESS ? info.resident_size : 0
}
