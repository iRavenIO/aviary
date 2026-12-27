import Foundation
import GRDB

@testable import AviaryKit
@testable import AviaryStorage
@testable import aviary

/// What an export file is made of. The parts can be changed one by one before the file is made.
struct VectorLog {
    var records: [Data]
    var keys: [LogKey]
    /// The run's seals, oldest first, then those of the installation log.
    var seals: [Data]
    var entries: [LogVerifier.InstallEntry]
    var live = false
    var keyIds: [String]
    var runId = VectorWorld.run

    /// The lines as `LogExportFile.lines` writes them. That writer leaves out a seal it cannot
    /// read and picks the entries itself, so a changed file is put together here; the tests
    /// hold this function against that writer on the honest file.
    func lines() throws -> [Data] {
        var lines = [
            try CanonicalJSON.encode([
                "schema": .string(LogExportFile.schema), "device_id": .string(VectorWorld.device),
                "run_id": .string(runId), "records": .number(Double(records.count)),
                "live": .bool(live), "verified_at": .string(VectorWorld.verifiedAt),
                "key_ids": .array(keyIds.map { .string($0) }),
            ])
        ]
        lines += records
        for key in keys {
            lines.append(
                try CanonicalJSON.encode([
                    "schema": .string(LogExportFile.keySchema), "alg": .string(key.alg),
                    "key_id": .string(key.keyId), "public_key": .string(key.publicKey),
                ]))
        }
        for seal in seals {
            lines.append(
                try CanonicalJSON.encode([
                    "schema": .string(LogExportFile.sealSchema),
                    "bytes": .string(seal.base64EncodedString()),
                ]))
        }
        for entry in entries {
            var m: [String: JSONValue] = [
                "schema": .string(LogExportFile.installSchema), "id": .number(Double(entry.id)),
                "kind": .string(entry.kind), "ts": .number(Double(entry.ts)),
                "body": .string(entry.body.base64EncodedString()), "hash": .string(entry.hash),
                "prev_hash": .string(entry.prevHash),
            ]
            if let run = entry.runId { m["run_id"] = .string(run) }
            lines.append(try CanonicalJSON.encode(.object(m)))
        }
        return lines
    }

    func file() throws -> Data { LogExportFile.file(try lines()) }

    /// The same as a verifier beside a database reads it.
    func store(
        log: [LogVerifier.InstallEntry]? = nil, live: Bool = false, now: Int64? = nil,
        existing: Set<String> = [VectorWorld.run]
    ) -> LogVerifier.Input {
        LogVerifier.Input(
            runId: runId,
            records: records.map {
                LogVerifier.Record(bytes: $0, hash: CanonicalEvent.hash($0))
            },
            seals: seals, installLog: log ?? entries, installLogComplete: true,
            keys: LogKeysReply(keys: keys).trustedKeys(), live: live, now: now,
            existingRuns: existing, deviceId: VectorWorld.device)
    }
}

/// The fixed ids, times and keys of the vectors, the base run of section 16, and the functions
/// that make a changed log of it.
struct VectorWorld {
    static let device = "0192f0c4-7b3a-7c1e-8a52-3f1d9e4b6a10"
    static let otherDevice = "0192f0c4-7b3a-7c1e-8a52-3f1d9e4b6fff"
    static let run = "run_01HZ0000000000000000000000"
    static let otherRun = "run_01HZ9999999999999999999999"
    static let t0: Int64 = 1_766_000_000_000_000
    static let second: Int64 = 1_000_000
    static let verifiedAt = "2025-12-17T19:33:20Z"

    let keys: VectorKeys
    /// A second pair, for the seals of somebody else.
    let otherKeys: VectorKeys
    let book: SignatureBook
    /// The base run as the daemon's store wrote it: records and entries 1 to 3.
    let base: VectorLog
    /// The two `key-made` entries, 1 and 2, which the base file does not hold.
    let keyEntries: [LogVerifier.InstallEntry]

    static func eventId(_ seq: Int) -> String {
        String(format: "0192f0c4-7b3a-7c1e-8a52-%012llx", 0x3f1d_9e4b_6a10 + Int64(seq))
    }

    // MARK: Events

    static func event(
        _ seq: Int, at ts: Int64, kind: EventKind, source: EventSource = .hostVM,
        trust: Trust = .host, summary: String, status: EventStatus = .ok,
        attrs: RecordJSON? = nil, blobs: RecordJSON? = nil, actor: EventActor? = nil
    ) -> Event {
        Event(
            runId: RunID(rawValue: run)!, id: seq, ts: ts, kind: kind, source: source, trust: trust,
            summary: summary, status: status, attrs: attrs, blobs: blobs, actor: actor)
    }

    static func marker(
        _ seq: Int, _ name: String, at ts: Int64, _ more: [String: RecordJSON] = [:],
        trust: Trust = .host, actor: EventActor? = nil
    ) -> Event {
        var attrs = more
        attrs["marker"] = .string(name)
        if name == "start" { attrs["state"] = "running" }
        if name == "end", attrs["state"] == nil { attrs["state"] = "completed" }
        return event(
            seq, at: ts, kind: .lifecycle, trust: trust, summary: "Marker: \(name)",
            attrs: .object(attrs), actor: actor)
    }

    static func net(_ seq: Int, at ts: Int64, summary: String? = nil, trust: Trust = .host) -> Event
    {
        event(
            seq, at: ts, kind: .net, source: .hostGateway, trust: trust,
            summary: summary ?? "GET example.com \(seq)",
            attrs: ["bytes": 10, "host": "example.com"])
    }

    static func loss(
        _ seq: Int, at ts: Int64, what: String = "queue", count: Int = 1, trust: Trust = .host
    ) -> Event {
        var event = event(
            seq, at: ts, kind: .loss, source: .hostGateway, trust: trust,
            summary: "Records lost: \(count) \(what)", status: .error,
            attrs: LossEvent.attrs(
                what: what, count: count, fromTs: ts, toTs: ts + second, reason: "a test"))
        event.endTs = ts + second
        return event
    }

    /// The base of section 16. N is record 5, and its summary holds one U+FFFD.
    static let baseEvents: [Event] = [
        marker(1, "start", at: t0),
        net(2, at: t0 + 10 * second),
        marker(3, "heartbeat", at: t0 + 60 * second),
        net(4, at: t0 + 70 * second),
        net(5, at: t0 + 80 * second, summary: "GET example.com \u{FFFD} 5"),
        marker(6, "heartbeat", at: t0 + 120 * second),
        net(7, at: t0 + 130 * second),
        marker(8, "end", at: t0 + 150 * second),
    ]

    /// The base with other events in some places.
    static func baseEvents(_ changed: [Int: Event]) -> [Event] {
        baseEvents.map { changed[$0.id] ?? $0 }
    }

    // MARK: Changes

    typealias Edit = (Data) throws -> Data

    struct NotThere: Error { let text: String }

    /// The first `old` becomes `new`.
    static func replace(_ old: String, _ new: Data) -> Edit {
        { data in
            guard let range = data.range(of: Data(old.utf8)) else { throw NotThere(text: old) }
            var out = data
            out.replaceSubrange(range, with: new)
            return Data(out)
        }
    }

    static func replace(_ old: String, _ new: String) -> Edit { replace(old, Data(new.utf8)) }

    /// The members are read, changed and written in the canonical form again.
    static func members(_ change: @escaping (inout [String: JSONValue]) -> Void) -> Edit {
        { data in
            guard var members = try CanonicalJSON.parseStrict(data).members else {
                throw NotThere(text: "an object")
            }
            change(&members)
            return try CanonicalJSON.encode(.object(members))
        }
    }

    static func set(_ name: String, _ value: JSONValue?) -> Edit { members { $0[name] = value } }

    // MARK: Building

    /// The records of a run by the product's writer. An edit is made after its record was
    /// written and before the next one links to it.
    static func chain(
        _ events: [Event], _ edits: [Int: Edit] = [:],
        digests: [String: (sha256: String, sha384: String)] = [:], faults: [String: String] = [:]
    ) throws -> [Data] {
        var previous: String?
        return try events.enumerated().map { index, event in
            var bytes = try CanonicalEvent.bytes(
                of: event, deviceId: device, eventId: eventId(event.id), prevHash: previous,
                blobDigests: digests, blobFaults: faults)
            if let edit = edits[index + 1] { bytes = try edit(bytes) }
            previous = CanonicalEvent.hash(bytes)
            return bytes
        }
    }

    func signers(_ pair: VectorKeys? = nil) -> [BookSigner] {
        [SealAlgorithm.mlDsa87, .ecdsaP384].map {
            BookSigner(book: book, pair: pair ?? keys, algorithm: $0)
        }
    }

    func seal(
        head: String, seq: Int64, scope: SealScope = .run, run: String = Self.run,
        device: String = Self.device, policy: SealPolicy = .hybrid, signers: [BookSigner]? = nil
    ) throws -> Data {
        try Seal.make(
            SealBody(
                deviceId: device, scope: scope, runId: scope == .run ? run : nil, head: head,
                seq: seq, ts: Self.t0 + 200 * Self.second, policy: policy),
            signers: signers ?? self.signers())
    }

    func seal(_ entry: LogVerifier.InstallEntry, by pair: VectorKeys? = nil) throws -> Data {
        try seal(
            head: entry.hash, seq: Int64(entry.id), scope: .install, signers: signers(pair))
    }

    /// An installation entry with the members `InstallLog.append` gives it. `linked` false makes
    /// the form of the preview 0.5.4, with no link in the body.
    static func entry(
        _ kind: String, run: String? = nil, at ts: Int64 = t0 + 200 * second,
        _ more: [String: JSONValue], after previous: LogVerifier.InstallEntry?,
        linked: Bool = true, id: Int? = nil
    ) throws -> LogVerifier.InstallEntry {
        var m = more
        m["kind"] = .string(kind)
        m["ts"] = .number(Double(ts))
        if let run { m["run_id"] = .string(run) }
        if linked, let previous { m["prev_hash"] = .string(previous.hash) }
        let body = try CanonicalJSON.encode(.object(m))
        return LogVerifier.InstallEntry(
            id: id ?? (previous?.id ?? 0) + 1, kind: kind, runId: run, ts: ts, body: body,
            hash: CanonicalEvent.hash(body), prevHash: previous?.hash ?? LogVerifier.installGenesis)
    }

    static func claim(_ record: Data, seq: Int64) -> [String: JSONValue] {
        ["chainHead": .string(CanonicalEvent.hash(record)), "headSeq": .number(Double(seq))]
    }

    /// The `run-head` over `records`, after `previous`.
    static func runHead(
        _ records: [Data], seq: Int64, state: String = "completed", ended: Bool = true,
        after previous: LogVerifier.InstallEntry?, linked: Bool = true, id: Int? = nil,
        _ change: (inout [String: JSONValue]) -> Void = { _ in }
    ) throws -> LogVerifier.InstallEntry {
        var m: [String: JSONValue] = [
            "runId": .string(run), "state": .string(state), "ended": .bool(ended),
            "eventCount": .number(Double(records.count)), "startedAt": .number(Double(t0)),
            "endedAt": .number(Double(t0 + 150 * second)),
        ]
        m.merge(claim(records[records.count - 1], seq: seq)) { $1 }
        change(&m)
        return try entry(
            "run-head", run: run, at: t0 + 150 * second, m, after: previous, linked: linked, id: id)
    }

    /// The export of an ended run of `records`. `seqs` are their numbers when they are not 1, 2,
    /// 3; `sealed` the places that have a seal, the last one always; `headAt` the place the
    /// `run-head` names, the last one when it is not given.
    func log(
        _ records: [Data], seqs: [Int]? = nil, sealed: [Int] = [], sealLast: Bool = true,
        headAt: Int? = nil, state: String = "completed", ended: Bool = true,
        by pair: VectorKeys? = nil
    ) throws -> VectorLog {
        let pair = pair ?? keys
        let places = sealed + (sealLast ? [records.count] : [])
        func number(_ place: Int) -> Int64 { Int64(seqs?[place - 1] ?? place) }
        let head = headAt ?? records.count
        let entry = try Self.runHead(
            Array(records.prefix(head)), seq: number(head), state: state, ended: ended,
            after: keyEntries[1])
        var seals = try places.map {
            try seal(
                head: CanonicalEvent.hash(records[$0 - 1]), seq: number($0), signers: signers(pair))
        }
        seals.append(try seal(entry, by: pair))
        return VectorLog(
            records: records, keys: pair.logKeys, seals: seals, entries: [entry],
            keyIds: pair.logKeys.map(\.keyId))
    }

    /// "Rebuilt": the records from the changed one on, the seals and the `run-head` are new.
    func rebuilt(_ edits: [Int: Edit], events: [Event] = baseEvents) throws -> VectorLog {
        try log(try Self.chain(events, edits), seqs: events.map(\.id), sealed: [3])
    }

    /// "In place": the finished records are changed and nothing else is made again.
    func inPlace(_ change: (inout [Data]) throws -> Void) throws -> VectorLog {
        var log = base
        try change(&log.records)
        return log
    }

    // MARK: The base

    init(book: SignatureBook, keys: VectorKeys, otherKeys: VectorKeys) async throws {
        self.book = book
        self.keys = keys
        self.otherKeys = otherKeys
        let store = try VectorStore()
        do {
            let all = try await store.write(run: Self.baseEvents, keys: keys)
            keyEntries = Array(all.entries.prefix(2))
            // The body of a seal is the product's, over the heads that the store gives.
            var seals: [Data] = []
            for (head, scope) in [
                (all.head(3), SealScope.run), (all.head(8), .run), (all.installHead, .install),
            ] {
                seals.append(
                    try Seal.make(
                        SealBody(
                            deviceId: Self.device, scope: scope,
                            runId: scope == .run ? Self.run : nil, head: head.head, seq: head.seq,
                            ts: Self.t0 + 200 * Self.second),
                        signers: [SealAlgorithm.mlDsa87, .ecdsaP384].map {
                            BookSigner(book: book, pair: keys, algorithm: $0)
                        }))
            }
            base = VectorLog(
                records: all.records, keys: keys.logKeys, seals: seals,
                entries: [all.entries[2]], keyIds: keys.logKeys.map(\.keyId))
        } catch {
            await store.remove()
            throw error
        }
        await store.remove()
    }

    /// The honest file as `aviary run export` writes it.
    func exported(_ log: VectorLog, entries: [LogVerifier.InstallEntry]) throws -> Data {
        LogExportFile.file(try exportedLines(log, entries: entries))
    }

    /// `lost` is the place of a record whose bytes are gone (`--force`).
    func exportedLines(
        _ log: VectorLog, entries: [LogVerifier.InstallEntry], lost: Int? = nil
    ) throws -> [Data] {
        let reply = ExportRunReply(
            runId: Self.run, deviceId: Self.device, live: false, now: Self.t0 + 200 * Self.second,
            records: zip(log.records, Self.baseEvents).map { bytes, event in
                ExportRecord(
                    bytes: event.id == lost ? nil : bytes, hash: CanonicalEvent.hash(bytes),
                    columns: event)
            },
            seals: log.seals,
            installLog: entries.map {
                ExportInstallEntry(
                    id: $0.id, kind: $0.kind, runId: $0.runId, ts: $0.ts, body: $0.body,
                    hash: $0.hash, prevHash: $0.prevHash)
            }, existingRuns: [Self.run], keys: LogKeysReply(keys: log.keys))
        var input = LogExportFile.input(from: reply, policy: .hybrid)
        // The columns are those of the event and its link; here only the bytes are of interest.
        for index in input.records.indices { input.records[index].columns = nil }
        return try LogExportFile.lines(
            reply: reply, verification: LogVerifier.verify(input),
            verifiedAt: Date(timeIntervalSince1970: Double(Self.t0 / Self.second)),
            placeholders: lost != nil)
    }
}

/// The daemon's store in a temporary folder, with fixed ids.
struct VectorStore {
    struct Written {
        var records: [Data]
        var entries: [LogVerifier.InstallEntry]

        func head(_ seq: Int) -> SealHead {
            SealHead(head: CanonicalEvent.hash(records[seq - 1]), seq: Int64(seq))
        }
        var installHead: SealHead {
            SealHead(head: entries[entries.count - 1].hash, seq: Int64(entries.count))
        }
    }

    let home: URL
    let database: AviaryDatabase
    let blobs: BlobStore

    init() throws {
        home = FileManager.default.temporaryDirectory
            .appendingPathComponent("aviary-vectors-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let folder = try DataFolder.open(home: home)
        database = try AviaryDatabase(folder: folder)
        blobs = BlobStore(folder: folder)
    }

    func remove() async {
        try? await database.close()
        try? FileManager.default.removeItem(at: home)
    }

    /// Appends `events` as the daemon does, each with its fixed event id.
    func append(_ events: [Event]) async throws -> [Data] {
        try await database.write { db in
            try db.execute(
                sql: "UPDATE installation SET deviceId = ?", arguments: [VectorWorld.device])
            if try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM runs") == 0 {
                try db.insertRun(
                    Run(
                        id: RunID(rawValue: VectorWorld.run)!, projectId: "p-abc123",
                        agentId: "claude-code", state: .completed, cwd: "/work/p",
                        profile: "default", filesystemMode: .isolated, guestUser: .agent,
                        networkMode: .allowlist, changeApply: .manual))
            }
            return try events.map { event in
                guard
                    let chained = try db.chainEvent(
                        event, eventId: VectorWorld.eventId(event.id))
                else { throw VectorWorld.NotThere(text: "a chain") }
                try db.insertChained(chained)
                return chained.canonical
            }
        }
    }

    /// The keys, the run and its `run-head`, and then what `more` adds to the installation log.
    func write(
        run events: [Event], keys: VectorKeys,
        more: @escaping @Sendable (GRDB.Database) throws -> Void = { _ in }
    ) async throws -> Written {
        let store = InMemorySealKeyStore()
        try store.add(.mlDsa87, keys.seed)
        try store.add(.p384, keys.p384Raw)
        _ = try await SealKeys.prepare(store: store, database: database, ts: VectorWorld.t0)
        let records = try await append(events)
        let entries = try await database.write { db in
            try InstallLog.appendRunHead(
                runId: VectorWorld.run, state: "completed", startedAt: VectorWorld.t0,
                endedAt: VectorWorld.t0 + 150 * VectorWorld.second, in: db)
            try more(db)
            return try InstallLog.entries(in: db)
        }
        return Written(
            records: records,
            entries: entries.map {
                LogVerifier.InstallEntry(
                    id: $0.id, kind: $0.kind.rawValue, runId: $0.runId, ts: $0.ts, body: $0.body,
                    hash: $0.hash, prevHash: $0.prevHash)
            })
    }
}

extension RecordJSON: ExpressibleByStringLiteral, ExpressibleByIntegerLiteral,
    ExpressibleByDictionaryLiteral, ExpressibleByArrayLiteral, ExpressibleByBooleanLiteral
{
    public init(stringLiteral value: String) { self = .string(value) }
    public init(integerLiteral value: Int64) { self = .int(value) }
    public init(booleanLiteral value: Bool) { self = .bool(value) }
    public init(arrayLiteral elements: RecordJSON...) { self = .array(elements) }
    public init(dictionaryLiteral elements: (String, RecordJSON)...) {
        self = .object(Dictionary(elements) { $1 })
    }
}
