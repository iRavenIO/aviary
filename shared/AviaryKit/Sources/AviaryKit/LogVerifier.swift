import Foundation

// L5-A: the verifier of one run's log. It works on plain
// values only (the records' stored bytes and hashes, the seals, the install-log entries and the
// public keys), so the daemon and an export file can both feed it. It never opens a database and
// never serialises a record again: it hashes the stored bytes (trace contract 8.1).
//
// The rules are those of `docs/record-contract.md`, section 11. Every comparison of an id, a hash
// or a head is one of bytes.

/// The fault classes of LR29.
public enum LogFaultKind: String, Sendable, CaseIterable, Codable {
    /// The stored bytes do not give the stored hash.
    case hash
    /// `prev_hash` is not the previous record's hash.
    case link
    /// A gap or a repeat in `seq`.
    case seq
    /// The record cannot be read, names another run or device, lacks a member it must have, or
    /// differs from a column.
    case columns
    /// The record names a schema this version does not know: it cannot judge it.
    case schema
    /// The run was running and has no start marker, or a file has no records and nothing sealed
    /// that says the run was deleted.
    case noStart = "no-start"
    /// No `end` marker and the run is not live.
    case notEnded = "not-ended"
    /// More time between two markers than the run's interval allows (150 s at least).
    case heartbeatGap = "heartbeat-gap"
    /// A seal fails the policy, is of another device or run, or names a head that is not the
    /// record at its `seq`.
    case seal
    /// Records after the last seal (a warning for a live run, a fault for an ended one).
    case unsealedTail = "unsealed-tail"
    case sealUnavailable = "seal-unavailable"
    /// A `run-head` entry whose run is gone with no `tombstone`.
    case vanished
    /// The installation log chain breaks.
    case installLog = "install-log"
    /// A `run-head` entry or a `tombstone` names a chain head that the run's records, the other
    /// entry or the run's seals do not agree with, or its head keys are half filled, or it is
    /// marked `legacy` while the run has chained events (P2-3).
    case chainHead = "chain-head"
    /// Only ever a warning: a `tombstone` that no valid seal of the installation log reaches. The
    /// deletion may be honest, and nothing proves it.
    case unprovenDeletion = "unproven-deletion"
}

/// One fault class, named with the first event (or install-log entry) it concerns.
public struct LogFault: Sendable, Equatable, Codable {
    public let kind: LogFaultKind
    /// The `seq` of the first record it concerns; nil when it concerns no record.
    public let seq: Int64?
    /// The id of the first install-log entry it concerns, for `vanished` and `install-log`.
    public let installId: Int?
    /// A short reason. It names no key or signature bytes.
    public let detail: String
    /// How many times the class was found.
    public var count: Int

    public init(
        kind: LogFaultKind, seq: Int64? = nil, installId: Int? = nil, detail: String,
        count: Int = 1
    ) {
        self.kind = kind
        self.seq = seq
        self.installId = installId
        self.detail = detail
        self.count = count
    }
}

/// The result of one verification.
public struct LogVerification: Sendable, Equatable {
    /// One entry per fault class found, in the order first found.
    public var faults: [LogFault] = []
    /// Found but not a fault: `unsealed-tail` of a live run, and `unproven-deletion`.
    public var warnings: [LogFault] = []
    /// Reported, not faults: the number of `loss` events per `what`.
    public var lossCounts: [String: Int] = [:]
    /// The run was made before the chain existed: it has no canonical bytes.
    public var legacy = false
    /// The run's start marker says its project turned fail closed off.
    public var failClosedOff = false
    /// The number of records read.
    public var records = 0
    /// The highest `seq` a valid seal covers, nil when none does.
    public var sealedThrough: Int64?
    /// The ids of the keys that signed a valid seal. A key that only stands in a file is not here.
    public var signedBy: Set<String> = []
    /// There are no records, and the installation log says that the run was deleted. A program
    /// says so in words: nothing is known of what was in the run.
    public var deleted = false
    /// The `id` of each installation entry `restore-accepted` that counts: from there on the log goes
    /// on from an older state that a person accepted. Not a fault; a program says it.
    public var restores: [Int] = []

    public init() {}

    /// The run is `deleted`, and only an entry that no seal reaches says so. A program never says
    /// `ok` for it.
    public var deletionUnproven: Bool {
        deleted && warnings.contains { $0.kind == .unprovenDeletion }
    }

    /// True when no fault was found. A legacy run passes: it is reported, not failed.
    public var passed: Bool { faults.isEmpty }
}

public enum LogVerifier {
    /// More than this between two markers of a live run is a gap (microseconds), unless its
    /// start marker names a longer interval.
    public static let heartbeatLimit: Int64 = 150_000_000

    /// The range of `log.heartbeatSeconds`, and so of the start marker's member of that name.
    public static let heartbeatSeconds: ClosedRange<Int64> = 15...600

    /// The limit for a run whose start marker names `interval` seconds: 2.5 times it, and never
    /// below `heartbeatLimit` (record contract, section 6.2).
    static func limit(interval: Int64) -> Int64 { max(heartbeatLimit, interval * 2_500_000) }

    /// One record of the run as stored.
    public struct Record: Sendable {
        /// The canonical bytes as stored; nil for a record made before the chain existed.
        public var bytes: Data?
        /// The stored hash; nil for a record made before the chain existed.
        public var hash: String?
        /// The event as its columns hold it, when the database is the source. An export file
        /// has no columns, so the `columns` check is skipped for it.
        public var columns: Event?

        public init(bytes: Data?, hash: String?, columns: Event? = nil) {
            self.bytes = bytes
            self.hash = hash
            self.columns = columns
        }

        /// Nothing of a chain is there: no bytes, no hash and no link.
        var isUnchained: Bool { bytes == nil && hash == nil && columns?.prevHash == nil }

        /// A record read from the database: the stored hash is the event's `hash` column.
        public init(event: Event, canonical: Data?) {
            self.init(bytes: canonical, hash: event.hash, columns: event)
        }
    }

    /// One installation log entry as stored (trace contract 8.4).
    public struct InstallEntry: Sendable, Equatable {
        public var id: Int
        public var kind: String
        public var runId: String?
        public var ts: Int64
        public var body: Data
        public var hash: String
        public var prevHash: String

        public init(
            id: Int, kind: String, runId: String?, ts: Int64, body: Data, hash: String,
            prevHash: String
        ) {
            self.id = id
            self.kind = kind
            self.runId = runId
            self.ts = ts
            self.body = body
            self.hash = hash
            self.prevHash = prevHash
        }
    }

    /// Everything the verifier reads.
    public struct Input: Sendable {
        public var runId: String
        /// The run's records in `seq` order, as stored.
        public var records: [Record]
        /// The seals as stored (canonical bytes), of scope `run` for this run and of scope
        /// `install`.
        public var seals: [Data]
        /// The install-log entries, in id order.
        public var installLog: [InstallEntry]
        /// True when `installLog` is the whole log from id 1 (the daemon); false when it holds
        /// only the entries that concern the run (an export file).
        public var installLogComplete: Bool
        /// The public keys of the `key-made` entries.
        public var keys: [SealVerifyingKey]
        /// The run is live (running or paused) now.
        public var live: Bool
        /// The time of the check (microseconds); with `live`, a gap since the last marker counts.
        public var now: Int64?
        /// The ids of the runs that exist, for `vanished`; nil when not known (an export file).
        public var existingRuns: Set<String>?
        public var policy: SealPolicy
        /// The device id the records and the seals must name (an export header's, or the
        /// daemon's); nil: the first record's, against which the others and the seals are held.
        public var deviceId: String?

        public init(
            runId: String, records: [Record], seals: [Data] = [], installLog: [InstallEntry] = [],
            installLogComplete: Bool = false, keys: [SealVerifyingKey] = [], live: Bool = false,
            now: Int64? = nil, existingRuns: Set<String>? = nil, policy: SealPolicy = .hybrid,
            deviceId: String? = nil
        ) {
            self.deviceId = deviceId
            self.runId = runId
            self.records = records
            self.seals = seals
            self.installLog = installLog
            self.installLogComplete = installLogComplete
            self.keys = keys
            self.live = live
            self.now = now
            self.existingRuns = existingRuns
            self.policy = policy
        }
    }

    /// The genesis `prev_hash` of the install log: 48 zero bytes.
    public static let installGenesis = "sha384:" + String(repeating: "0", count: 96)

    public static func verify(_ input: Input) -> LogVerification {
        var check = Check(input: input)
        check.run()
        return check.result
    }
}

private func same(_ one: String?, _ other: String?) -> Bool { InstallLogBody.same(one, other) }
private func text(_ value: JSONValue?) -> String? { InstallLogBody.text(value) }
private func whole(_ value: JSONValue?) -> Int64? { InstallLogBody.whole(value) }
/// A text as a key that is equal only by its bytes.
private func key(_ text: String) -> Data { Data(text.utf8) }

/// One record after parsing.
private struct Parsed {
    var seq: Int64
    var hash: String?
    /// Nil for a record that cannot be read or has a schema this version does not know.
    var record: [String: JSONValue]?

    /// `attrs` when it is an object; one of another type is as if it were not there.
    static func attrs(_ record: [String: JSONValue]) -> [String: JSONValue] {
        if case .object(let object)? = record["attrs"] { return object }
        return [:]
    }
}

private struct Check {
    let input: LogVerifier.Input
    var result = LogVerification()
    /// The stored hash of each record by `seq`, and the hash the bytes give.
    var stored: [Int64: (stored: String?, computed: String?)] = [:]
    var lastSeq: Int64 = 0
    /// The sender: the input's device id, or without it the first one a record names.
    let sender: String?
    /// The bodies of the installation log, by position; nil for one that cannot be read.
    let bodies: [InstallLogBody?]
    /// By position: the entry is right in itself (its hash, its copies, its link).
    var entryRight: [Bool]
    /// By position: a valid install seal reaches the entry (record contract, section 11).
    var reached: [Bool]
    /// By position: the entry counts. In a whole log every entry does. In a file only one that is
    /// reached (anybody can write such a line), and a tombstone of the oldest form of a run with
    /// no records, which `oldestTombstones` allows and which gives a warning.
    var counts: [Bool]
    /// The (seq, head) of each seal of this run that passed its checks (P2-3).
    var runSealHeads: [(seq: Int64, head: String)] = []

    init(input: LogVerifier.Input) {
        self.input = input
        bodies = input.installLog.map { InstallLogBody($0.body) }
        entryRight = Array(repeating: false, count: input.installLog.count)
        reached = entryRight
        counts = Array(repeating: input.installLogComplete, count: input.installLog.count)
        sender =
            input.deviceId.flatMap { $0.isEmpty ? nil : $0 }
            ?? input.records.lazy.compactMap { record in
                record.bytes.flatMap(CanonicalEvent.members(of:)).flatMap { text($0["device_id"]) }
            }.first
    }

    mutating func fault(_ kind: LogFaultKind, seq: Int64?, install: Int? = nil, _ detail: String) {
        add(LogFault(kind: kind, seq: seq, installId: install, detail: detail), to: &result.faults)
    }

    private func add(_ fault: LogFault, to list: inout [LogFault]) {
        if let index = list.firstIndex(where: { $0.kind == fault.kind }) {
            list[index].count += 1
        } else {
            list.append(fault)
        }
    }

    /// The installation log and its seals come first: until they are checked nobody knows which
    /// entry of a file may be used.
    mutating func run() {
        result.records = input.records.count
        installChain()
        var runSeals: [SealBody?] = []
        var claims: [Int64?] = []
        let keys = Dictionary(
            input.keys.map { ($0.keyId, $0) }, uniquingKeysWith: { old, _ in old })
        for data in input.seals {
            do {
                var signers: [String] = []
                let body = try Seal.verify(
                    data, policy: input.policy, key: { keys[$0] },
                    check: { key, signature, message in
                        signers.append(key.keyId)
                        return key.isValid(signature, for: message)
                    })
                // One wrong signature fails the seal, so here all of them are right.
                result.signedBy.formUnion(signers)
                if body.scope == .install {
                    installSeal(body)
                } else {
                    runSeals.append(body)
                    claims.append(body.seq)
                }
            } catch {
                let (scope, seq) = Self.claimed(data)
                if scope == SealScope.install.rawValue {
                    fault(
                        .seal, seq: nil, install: seq.flatMap { Int(exactly: $0) },
                        "a seal fails the policy")
                } else {
                    runSeals.append(nil)
                    claims.append(seq)
                }
            }
        }
        if !input.installLogComplete {
            counts = reached
            if input.records.isEmpty { oldestTombstones() }
        }
        unprovenDeletions()
        result.restores = input.installLog.indices.filter {
            counts[$0] && input.installLog[$0].kind == "restore-accepted"
        }.map { input.installLog[$0].id }
        let parsed = records()
        seals(runSeals, claims: claims, parsed)
        vanished()
        installHeads()
        chainHeads(parsed)
        if result.legacy { return }
        if !parsed.isEmpty { markers(parsed) }
        runHeadCount(parsed)
    }

    /// The entries of this run of one kind that count.
    private func mine(_ kind: String) -> [LogVerifier.InstallEntry] {
        zip(input.installLog, counts).compactMap { entry, counted in
            counted && entry.kind == kind && same(entry.runId, input.runId) ? entry : nil
        }
    }

    // MARK: Records: hash, link, seq, columns

    private mutating func records() -> [Parsed] {
        let records = input.records
        if records.isEmpty {
            result.deleted = !mine("tombstone").isEmpty
            // In a whole log a run that is gone is `vanished` (below). A file with no records
            // proves nothing by itself, so only a tombstone that counts explains it.
            let known =
                result.deleted || (input.installLogComplete && !mine("run-head").isEmpty)
            if !known { fault(.noStart, seq: nil, "the run has no record") }
            return []
        }
        if records.allSatisfy({ $0.isUnchained }) {
            // Trace contract 8.1: a run made before the chain existed is legacy, reported, not failed. No
            // writer ever stored a hash or a link without the bytes, so one that is there says
            // that the bytes were taken away.
            result.legacy = true
            return []
        }
        var out: [Parsed] = []
        var previousHash: String?
        for (index, record) in records.enumerated() {
            let position = Int64(index + 1)
            guard let bytes = record.bytes else {
                // A chained run never has a record without bytes: they were removed.
                let seq = record.columns.map { Int64($0.id) } ?? position
                fault(.hash, seq: seq, "the record has no canonical bytes")
                previousHash = record.hash
                out.append(Parsed(seq: seq, hash: record.hash, record: nil))
                lastSeq = max(lastSeq, seq)
                continue
            }
            let computed = CanonicalEvent.hash(bytes)
            let members = CanonicalEvent.members(of: bytes)
            // A record without a right `seq` keeps its place, so the other checks go on.
            let named = whole(members?["seq"]).flatMap { $0 >= 1 ? $0 : nil }
            let seq = named ?? record.columns.map { Int64($0.id) } ?? position
            if !same(record.hash, computed) {
                fault(.hash, seq: seq, "the bytes do not give the stored hash")
            }
            // Seq: from 1, each one more than the one before.
            let expected = lastSeq + 1
            if seq != expected {
                fault(.seq, seq: seq, seq <= lastSeq ? "seq repeats" : "seq has a gap")
            }
            lastSeq = max(lastSeq, seq)
            // Link: the first record has no prev_hash; each other names the record before.
            let link = text(members?["prev_hash"])
            if index == 0 {
                if link != nil { fault(.link, seq: seq, "the first record names a previous one") }
            } else if link == nil || !same(link, previousHash) {
                fault(.link, seq: seq, "prev_hash is not the previous record's hash")
            }
            // The stored hash, not the one the bytes give: a changed record is one fault here,
            // and the record after it is not named for it.
            previousHash = record.hash
            if stored[seq] == nil { stored[seq] = (record.hash, computed) }
            var judged = members
            if let members, let schema = text(members["schema"]),
                !same(schema, CanonicalEvent.schema), !same(schema, Self.missingSchema)
            {
                fault(.schema, seq: seq, "this version does not know the record's schema")
                judged = nil
            } else if let why = Self.columns(
                record, members: members, link: link, runId: input.runId, sender: sender)
            {
                fault(.columns, seq: seq, why)
            }
            out.append(Parsed(seq: seq, hash: record.hash, record: judged))
        }
        return out
    }

    /// The line of an export in the place of a record that is lost: no record, and known.
    private static let missingSchema = "aviary-missing/v1"

    /// The members every record has, beside `schema`, `run_id`, `device_id` and `seq`.
    private static let texts = ["event_id", "kind", "origin", "trust", "outcome", "summary"]

    /// The first thing wrong with a record that was read, or nil. `CanonicalEvent.bytes` always
    /// writes every member asked for here, so no honest record fails.
    private static func columns(
        _ record: LogVerifier.Record, members: [String: JSONValue]?, link: String?, runId: String,
        sender: String?
    ) -> String? {
        // Bytes that are not one strict JSON object are named `columns`.
        guard let members else { return "the record is not readable" }
        guard same(text(members["schema"]), CanonicalEvent.schema) else { return "schema" }
        guard same(text(members["run_id"]), runId) else { return "run_id" }
        guard let device = text(members["device_id"]) else { return "device_id" }
        guard same(device, sender) else { return "device_id is not the sender's" }
        guard let seq = whole(members["seq"]), seq >= 1 else { return "seq" }
        guard whole(members["ts"]) != nil else { return "ts" }
        for name in texts where text(members[name]) == nil { return name }
        if members["prev_hash"] != nil, link == nil { return "prev_hash" }
        let host = same(text(members["trust"]), Trust.host.rawValue)
        // A loss is the host's word. From anyone else it is no loss.
        if same(text(members["kind"]), EventKind.loss.rawValue), !host { return "trust of a loss" }
        if host, same(text(members["kind"]), EventKind.lifecycle.rawValue),
            text(Parsed.attrs(members)["marker"]) != nil, !isOfTheVM(members)
        {
            return "origin of a marker"
        }
        if host, startInterval(members) == .bad { return "heartbeatSeconds" }
        guard let event = record.columns, let bytes = record.bytes else { return nil }
        if let field = CanonicalEvent.mismatch(of: event, in: bytes) { return field }
        return same(event.prevHash, link) ? nil : "prev_hash"
    }

    /// A marker has the origin `host.vm` (record contract, section 6.2). Every writer since 0.5.4
    /// gave it that one.
    private static func isOfTheVM(_ record: [String: JSONValue]) -> Bool {
        same(text(record["origin"]), EventSource.hostVM.rawValue)
    }

    private enum StartInterval: Equatable {
        case absent, bad
        case seconds(Int64)
    }

    /// `heartbeatSeconds` of a start marker (record contract, section 6.2).
    private static func startInterval(_ record: [String: JSONValue]) -> StartInterval {
        let attrs = Parsed.attrs(record)
        guard same(text(record["kind"]), EventKind.lifecycle.rawValue),
            same(text(attrs["marker"]), "start"), let value = attrs["heartbeatSeconds"]
        else { return .absent }
        guard let seconds = whole(value), LogVerifier.heartbeatSeconds.contains(seconds) else {
            return .bad
        }
        return .seconds(seconds)
    }

    // MARK: Markers, loss, failClosed, seal-unavailable

    private mutating func markers(_ parsed: [Parsed]) {
        var sawStart = false
        var sawEnd = false
        var reachedRunning = false
        var limit = LogVerifier.heartbeatLimit
        var lastMarker: (seq: Int64, ts: Int64, asleep: Bool)?
        for item in parsed {
            // Markers, losses, the fail-open note and seal-unavailable come only from the host.
            guard let record = item.record, let kind = text(record["kind"]),
                same(text(record["trust"]), Trust.host.rawValue)
            else { continue }
            let attrs = Parsed.attrs(record)
            // A loss that does not say of what is still a loss: it counts under the empty name.
            if kind == EventKind.loss.rawValue {
                result.lossCounts[text(attrs["what"]) ?? "", default: 0] += 1
            }
            if kind == EventKind.system.rawValue, attrs["sealUnavailable"] == .bool(true) {
                fault(.sealUnavailable, seq: item.seq, "a seal could not be made")
            }
            guard kind == EventKind.lifecycle.rawValue else { continue }
            if attrs["failClosed"] == .bool(false) { result.failClosedOff = true }
            if let state = text(attrs["state"]),
                state == RunState.running.rawValue || state == RunState.paused.rawValue
            {
                reachedRunning = true
            }
            guard let marker = text(attrs["marker"]), let ts = whole(record["ts"]),
                Self.isOfTheVM(record)
            else { continue }
            switch marker {
            case "start":
                sawStart = true
                reachedRunning = true
            case "end": sawEnd = true
            case "heartbeat": reachedRunning = true
            // The daemon writes `sleep` and `wake` when the Mac sleeps and wakes.
            case "sleep", "wake": break
            default: continue
            }
            if let last = lastMarker, !last.asleep, ts - last.ts > limit {
                fault(.heartbeatGap, seq: item.seq, Self.gapDetail(limit))
            }
            // The interval holds for the markers after the start marker that names it.
            if marker == "start" {
                if case .seconds(let seconds) = Self.startInterval(record) {
                    limit = LogVerifier.limit(interval: seconds)
                } else {
                    limit = LogVerifier.heartbeatLimit
                }
            }
            lastMarker = marker == "end" ? nil : (item.seq, ts, marker == "sleep")
        }
        // A run that never ran (it failed or the daemon stopped while it started) had no start
        // marker to write. A removed start marker breaks the chain, so this leaves no hole.
        if !sawStart && reachedRunning {
            fault(.noStart, seq: parsed.first?.seq, "no start marker")
        }
        if !sawEnd && !input.live {
            fault(.notEnded, seq: parsed.last?.seq, "no end marker")
        }
        // An end marker takes `lastMarker` away, so a run that ended has no gap, and one that
        // started again after it has.
        if input.live, let now = input.now, let marker = lastMarker, !marker.asleep,
            now - marker.ts > limit
        {
            fault(.heartbeatGap, seq: marker.seq, Self.gapDetail(limit))
        }
    }

    private static func gapDetail(_ limit: Int64) -> String {
        let tenths = limit / 100_000
        let seconds = tenths % 10 == 0 ? "\(tenths / 10)" : "\(tenths / 10).\(tenths % 10)"
        return "more than \(seconds) s since the last marker"
    }

    /// The `run-head` entry counts the run's events when it ended. Fewer records
    /// than that means records were removed; named `seq` at the last record.
    private mutating func runHeadCount(_ parsed: [Parsed]) {
        // A run with no record left is `vanished` or deleted; that is named elsewhere.
        guard !parsed.isEmpty else { return }
        for entry in mine("run-head") {
            guard let count = whole(InstallLogBody(entry.body)?.members["eventCount"]) else {
                continue
            }
            if Int64(input.records.count) < count {
                fault(
                    .seq, seq: parsed.last?.seq,
                    "fewer records than the run-head counts: records were removed after the end")
            }
        }
    }

    // MARK: Seals

    /// A seal of another device proves nothing about this sender, whoever holds its keys.
    private func isForeign(_ body: SealBody) -> Bool {
        sender.map { !same($0, body.deviceId) } ?? false
    }

    /// One valid seal of the installation log: against the entry it names, and then every entry
    /// it reaches in a file.
    private mutating func installSeal(_ body: SealBody) {
        let id = Int(exactly: body.seq) ?? -1
        guard !isForeign(body) else {
            fault(.seal, seq: nil, install: id, "a seal is of another device")
            return
        }
        let places = input.installLog.indices.filter { input.installLog[$0].id == id }
        guard !places.isEmpty else {
            if input.installLogComplete, id > (input.installLog.map(\.id).max() ?? 0) {
                fault(.installLog, seq: nil, install: id, "the log ends before a sealed entry")
            }
            return
        }
        guard
            let place = places.first(where: {
                same(CanonicalEvent.hash(input.installLog[$0].body), body.head)
                    && same(input.installLog[$0].hash, body.head)
            })
        else {
            fault(.seal, seq: nil, install: id, "the seal's head is not the entry")
            return
        }
        // Down from the sealed entry, as long as each entry is right and its own body, which is
        // under the seal by now, names the hash of the one with the next lower id. The column
        // beside a body is not enough: nothing covers it.
        var index = place
        while entryRight[index], !reached[index] {
            reached[index] = true
            guard index > 0, input.installLog[index - 1].id == input.installLog[index].id - 1,
                let link = bodies[index]?.prevHash,
                same(link, CanonicalEvent.hash(input.installLog[index - 1].body))
            else { break }
            index -= 1
        }
    }

    /// A file of a run that the preview 0.5.4 deleted: its writer put no `prev_hash` into a body,
    /// so the seal reaches the newest entry of that form and none below it. A tombstone below it
    /// counts, with a warning, when every entry from there down is of that form, right in itself,
    /// with no id left out and each link column fitting. That is all the evidence such a line
    /// has, and somebody who has a log with such entries can make it. In a log without them
    /// nothing gets in here: there every body but the first one's has its link.
    private mutating func oldestTombstones() {
        let log = input.installLog
        for start in log.indices where reached[start] {
            var index = start
            while log[index].id > 1, bodies[index]?.prevHash == nil, index > 0,
                log[index - 1].id == log[index].id - 1, entryRight[index - 1],
                bodies[index - 1]?.prevHash == nil, !reached[index - 1],
                same(log[index].prevHash, CanonicalEvent.hash(log[index - 1].body))
            {
                index -= 1
                if log[index].kind == "tombstone" { counts[index] = true }
            }
        }
    }

    /// Names every deletion that the log tells and no seal reaches: those of this run, or of every
    /// run when the check is of the installation log alone.
    private mutating func unprovenDeletions() {
        guard input.records.isEmpty else { return }
        let log = input.installLog
        var newest = 0
        for index in log.indices where reached[index] { newest = max(newest, log[index].id) }
        for index in log.indices where log[index].kind == "tombstone" && counts[index] {
            let run = log[index].runId ?? ""
            guard input.runId.isEmpty || same(run, input.runId), !reached[index] else { continue }
            let proven = log.indices.contains {
                reached[$0] && log[$0].kind == "tombstone" && same(log[$0].runId, run)
            }
            guard !proven else { continue }
            let why =
                log[index].id > newest
                ? "no seal covers that yet; the next seal of the installation log does"
                : "no seal reaches the entry that says so"
            add(
                LogFault(
                    kind: .unprovenDeletion, installId: log[index].id,
                    detail: "the log says that the run \(ShownText.quoted(run)) was deleted, and "
                        + why),
                to: &result.warnings)
        }
    }

    /// The seals of the run. A nil body is a seal that failed; `claims` holds the `seq` each one
    /// names.
    private mutating func seals(_ bodies: [SealBody?], claims: [Int64?], _ parsed: [Parsed]) {
        var sealedThrough: Int64?
        for (body, claim) in zip(bodies, claims) {
            guard let body else {
                fault(.seal, seq: claim, "a seal fails the policy")
                continue
            }
            guard same(body.runId, input.runId) else {
                fault(.seal, seq: body.seq, "a seal names another run")
                continue
            }
            guard !isForeign(body) else {
                fault(.seal, seq: body.seq, "a seal is of another device")
                continue
            }
            // A deleted run keeps its seals but not its rows: with a tombstone, the seal is
            // held against the tombstone's head instead (P2-fix 10).
            if !result.deleted {
                guard let entry = stored[body.seq], same(entry.stored, body.head),
                    same(entry.computed, body.head)
                else {
                    fault(.seal, seq: body.seq, "the seal's head is not the record at its seq")
                    continue
                }
            }
            sealedThrough = max(sealedThrough ?? 0, body.seq)
            runSealHeads.append((body.seq, body.head))
        }
        result.sealedThrough = sealedThrough
        guard !result.legacy, let last = parsed.last?.seq else { return }
        let through = sealedThrough ?? 0
        guard through < last else { return }
        // The install log says the seal could not be made for this
        // run. That is the fault, not a tail that someone left unsealed.
        if !mine("seal-unavailable").isEmpty {
            fault(
                .sealUnavailable, seq: through + 1,
                "a seal could not be made for this run; `aviary log reseal` makes one")
            return
        }
        let tail = LogFault(
            kind: .unsealedTail, seq: through + 1, detail: "records after the last seal")
        if input.live {
            add(tail, to: &result.warnings)
        } else {
            add(tail, to: &result.faults)
        }
    }

    /// The scope and seq a seal claims, read without trusting it, to name a failed seal.
    private static func claimed(_ data: Data) -> (String?, Int64?) {
        guard case .object(let members)? = try? CanonicalJSON.parseStrict(data) else {
            return (nil, nil)
        }
        return (text(members["scope"]), whole(members["seq"]))
    }

    // MARK: Install log

    /// A body carries `prev_hash`, equal to the column. Entries without it (the 0.5.4
    /// preview) are accepted only before the first entry that has it; their link is the column.
    private mutating func installChain() {
        var previous: LogVerifier.InstallEntry?
        var linked = false
        for (index, entry) in input.installLog.enumerated() {
            var right = true
            func wrong(_ why: String, at id: Int, in check: inout Check) {
                right = false
                check.fault(.installLog, seq: nil, install: id, why)
            }
            if input.installLogComplete {
                if entry.id != index + 1 {
                    wrong("an entry is missing", at: index + 1, in: &self)
                    return
                }
                if !same(entry.prevHash, previous?.hash ?? LogVerifier.installGenesis) {
                    wrong("prev_hash breaks the chain", at: entry.id, in: &self)
                }
            } else if let previous {
                // A partial log (an export) is linked where its ids are adjacent.
                if entry.id <= previous.id {
                    wrong("ids out of order", at: entry.id, in: &self)
                } else if entry.id == previous.id + 1, !same(entry.prevHash, previous.hash) {
                    wrong("prev_hash breaks the chain", at: entry.id, in: &self)
                }
            }
            if let body = bodies[index] {
                if !same(CanonicalEvent.hash(entry.body), entry.hash) {
                    wrong("the body does not give the hash", at: entry.id, in: &self)
                } else if !body.agrees(kind: entry.kind, runId: entry.runId, ts: entry.ts) {
                    wrong("a column differs from the body", at: entry.id, in: &self)
                } else if let link = body.prevHash {
                    if !same(link, entry.prevHash) {
                        wrong("the body's prev_hash differs", at: entry.id, in: &self)
                    }
                    linked = true
                } else if linked {
                    wrong("an entry has no prev_hash", at: entry.id, in: &self)
                }
            } else {
                wrong("the body is not an entry", at: entry.id, in: &self)
            }
            entryRight[index] = right
            previous = entry
        }
    }

    // MARK: Chain heads in the installation log (P2-3)

    /// What a `run-head` entry or a `tombstone` says about the run's chain.
    private enum HeadClaim {
        /// Written before P2-3: none of the three keys.
        case absent
        case legacy
        case head(String, Int64)
        case halfFilled
    }

    private static func claim(_ entry: LogVerifier.InstallEntry) -> HeadClaim {
        guard let body = InstallLogBody(entry.body)?.members else { return .absent }
        switch (body["chainHead"], body["headSeq"], body["legacy"]) {
        case (nil, nil, nil): return .absent
        case (nil, nil, .bool(true)?): return .legacy
        case (let head?, let number?, nil):
            guard let head = text(head), let seq = whole(number) else { return .halfFilled }
            return .head(head, seq)
        default: return .halfFilled
        }
    }

    /// P2-fix 10: what the installation log says about the chain heads of every run in it. It
    /// runs for the whole log, so `aviary verify` without a run finds a tombstone that
    /// disagrees with its run-head entry. Entries with none of the three keys are skipped.
    private mutating func installHeads() {
        var byRun: [Data: [LogVerifier.InstallEntry]] = [:]
        for (entry, counted) in zip(input.installLog, counts)
        where counted && (entry.kind == "run-head" || entry.kind == "tombstone") {
            guard let run = entry.runId else { continue }
            byRun[key(run), default: []].append(entry)
        }
        for run in byRun.keys.sorted(by: { $0.lexicographicallyPrecedes($1) }) {
            var runHead: (seq: Int64, head: String)?
            var tombstone: (seq: Int64, head: String, id: Int)?
            var legacy: [String: Int] = [:]
            for entry in byRun[run] ?? [] {
                switch Self.claim(entry) {
                case .absent: continue
                case .halfFilled:
                    fault(
                        .chainHead, seq: nil, install: entry.id,
                        "the \(entry.kind) entry has a half-filled chain head")
                case .legacy: legacy[entry.kind] = entry.id
                case .head(let head, let seq):
                    if entry.kind == "run-head" {
                        runHead = (seq, head)
                    } else {
                        tombstone = (seq, head, entry.id)
                    }
                }
            }
            if let tombstone {
                if let runHead {
                    if tombstone.seq < runHead.seq {
                        fault(
                            .chainHead, seq: tombstone.seq, install: tombstone.id,
                            "the tombstone's head is older than the run-head entry's")
                    } else if tombstone.seq == runHead.seq, !same(tombstone.head, runHead.head) {
                        fault(
                            .chainHead, seq: tombstone.seq, install: tombstone.id,
                            "the tombstone and the run-head entry give different heads")
                    }
                } else if let id = legacy["run-head"] {
                    fault(
                        .chainHead, seq: nil, install: id,
                        "the tombstone has a head, but the run-head entry says legacy")
                }
            } else if let id = legacy["tombstone"], runHead != nil {
                fault(
                    .chainHead, seq: nil, install: id,
                    "the tombstone says legacy, but the run-head entry has a head")
            }
        }
    }

    /// P2-3: what the installation log says about the chain head of this run, against the run's
    /// records and the seals that are kept. A run whose rows are gone is checked against its
    /// tombstone and the kept seals.
    private mutating func chainHeads(_ parsed: [Parsed]) {
        var tombstone: (seq: Int64, head: String, id: Int)?
        var runHead: (seq: Int64, head: String)?
        var legacyMarks: [String] = []
        for (entry, counted) in zip(input.installLog, counts)
        where counted && (entry.kind == "run-head" || entry.kind == "tombstone")
            && same(entry.runId, input.runId)
        {
            switch Self.claim(entry) {
            case .absent, .halfFilled: continue
            case .legacy:
                legacyMarks.append(entry.kind)
            case .head(let head, let seq):
                if entry.kind == "run-head" {
                    runHead = (seq, head)
                } else {
                    tombstone = (seq, head, entry.id)
                }
                // The records, when they are kept: the event at headSeq has that hash.
                if !input.records.isEmpty {
                    if let known = stored[seq], same(known.stored, head), same(known.computed, head)
                    {
                        continue
                    }
                    fault(
                        .chainHead, seq: seq, install: nil,
                        "the \(entry.kind) entry's head is not the event at its headSeq: "
                            + "the event was changed or removed")
                }
            }
        }
        // A legacy mark on a run that has chained events is a fault.
        let chained = input.records.contains { !$0.isUnchained }
        for kind in legacyMarks where chained {
            fault(
                .chainHead, seq: nil, install: nil,
                "the \(kind) entry says legacy, but the run has chained events")
        }
        // The seals that are kept: none may reach past the tombstone's head, and one at its
        // seq names its head.
        if let tombstone {
            for seal in runSealHeads
            where seal.seq > tombstone.seq
                || (seal.seq == tombstone.seq && !same(seal.head, tombstone.head))
            {
                fault(
                    .chainHead, seq: seal.seq, install: nil,
                    "the tombstone's head disagrees with a seal of the run")
            }
        } else if let runHead {
            for seal in runSealHeads where seal.seq == runHead.seq && !same(seal.head, runHead.head)
            {
                fault(
                    .chainHead, seq: seal.seq, install: nil,
                    "the run-head entry's head disagrees with a seal of the run")
            }
        }
    }

    // MARK: Vanished

    /// A `run-head` counts here without a seal as well: it can only accuse. A tombstone, which
    /// excuses, must count.
    private mutating func vanished() {
        let tombstones = Set(
            zip(input.installLog, counts).compactMap { entry, counted in
                counted && entry.kind == "tombstone" ? entry.runId.map(key) : nil
            })
        let existing = input.existingRuns.map { Set($0.map(key)) }
        for entry in input.installLog where entry.kind == "run-head" {
            guard let run = entry.runId, !tombstones.contains(key(run)) else { continue }
            let gone =
                (same(run, input.runId) && input.records.isEmpty)
                || (existing.map { !$0.contains(key(run)) } ?? false)
            if gone {
                fault(.vanished, seq: nil, install: entry.id, "the run is gone with no tombstone")
            }
        }
    }
}
