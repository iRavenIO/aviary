import CryptoKit
import Foundation
import Testing

@testable import AviaryKit

/// L5-A: the verifier. Each fault class is found and named at
/// the right event; a clean run passes; a legacy run is reported, not failed.
@Suite struct LogVerifierTests {
    static let device = "0192f0c4-7b3a-7c1e-8a52-3f1d9e4b6a10"
    static let run = "run_01HZ0000000000000000000000"
    static let t0: Int64 = 1_766_000_000_000_000
    static let second: Int64 = 1_000_000

    let mlDsa = MLDSA87SealSigner(try! MLDSA87.PrivateKey())
    let p384 = P384SealSigner(P384.Signing.PrivateKey())
    var keys: [SealVerifyingKey] { [mlDsa.verifyingKey, p384.verifyingKey] }

    // MARK: Fixture

    static func event(
        _ seq: Int, at seconds: Int64, kind: EventKind = .lifecycle, trust: Trust = .host,
        attrs: [String: RecordJSON]? = nil, summary: String = "e"
    ) -> Event {
        Event(
            runId: RunID(rawValue: run)!, id: seq, ts: t0 + seconds * second, kind: kind,
            source: .hostVM, trust: trust, summary: summary, status: .ok,
            attrs: attrs.map { .object($0) })
    }

    static func marker(_ seq: Int, at seconds: Int64, _ name: String) -> Event {
        var attrs: [String: RecordJSON] = ["marker": .string(name)]
        if name == "start" { attrs["state"] = .string("running") }
        if name == "end" { attrs["state"] = .string("completed") }
        return event(seq, at: seconds, attrs: attrs)
    }

    /// A clean ended run: start, a tool event, two heartbeats, end.
    static func cleanEvents() -> [Event] {
        [
            marker(1, at: 0, "start"),
            event(2, at: 10, kind: .tool, trust: .agent, summary: "ls"),
            marker(3, at: 60, "heartbeat"),
            marker(4, at: 120, "heartbeat"),
            marker(5, at: 150, "end"),
        ]
    }

    /// Chains the events: canonical bytes with `prev_hash`, and the hash columns.
    static func chain(_ events: [Event]) throws -> [LogVerifier.Record] {
        var previous: String?
        var out: [LogVerifier.Record] = []
        for var event in events {
            let bytes = try CanonicalEvent.bytes(
                of: event, deviceId: device, eventId: UUID().uuidString.lowercased(),
                prevHash: previous, blobDigests: [:])
            event.prevHash = previous
            event.hash = CanonicalEvent.hash(bytes)
            previous = event.hash
            out.append(LogVerifier.Record(event: event, canonical: bytes))
        }
        return out
    }

    func seal(
        _ records: [LogVerifier.Record], at seq: Int, runId: String = Self.run,
        signers: [any SealSigner]? = nil, head: String? = nil
    ) throws -> Data {
        try Seal.make(
            SealBody(
                deviceId: Self.device, scope: .run, runId: runId,
                head: head ?? records[seq - 1].hash!, seq: Int64(seq), ts: Self.t0),
            signers: signers ?? [mlDsa, p384])
    }

    /// `linkedFrom`: the index of the first entry whose body carries `prev_hash`; the
    /// entries before it are in the form of the 0.5.4 preview. The first entry never has it.
    static func installLog(
        _ items: [(kind: String, runId: String?, extra: [String: JSONValue])],
        linkedFrom: Int = 1
    ) throws -> [LogVerifier.InstallEntry] {
        var previous = LogVerifier.installGenesis
        var out: [LogVerifier.InstallEntry] = []
        for (index, item) in items.enumerated() {
            var members = item.extra
            members["kind"] = .string(item.kind)
            members["ts"] = .number(Double(t0 + Int64(index)))
            if let runId = item.runId { members["run_id"] = .string(runId) }
            if index > 0 && index >= linkedFrom { members["prev_hash"] = .string(previous) }
            let body = try CanonicalJSON.encode(.object(members))
            let hash = CanonicalEvent.hash(body)
            out.append(
                LogVerifier.InstallEntry(
                    id: index + 1, kind: item.kind, runId: item.runId, ts: t0 + Int64(index),
                    body: body, hash: hash, prevHash: previous))
            previous = hash
        }
        return out
    }

    static func runHead(_ runId: String, count: Int) -> (String, String?, [String: JSONValue]) {
        ("run-head", runId, ["runId": .string(runId), "eventCount": .number(Double(count))])
    }

    func input(
        _ records: [LogVerifier.Record], seals: [Data]? = nil,
        installLog: [LogVerifier.InstallEntry]? = nil, live: Bool = false, now: Int64? = nil,
        policy: SealPolicy = .hybrid, existingRuns: Set<String>? = nil
    ) throws -> LogVerifier.Input {
        let log = try installLog ?? Self.installLog([Self.runHead(Self.run, count: records.count)])
        return LogVerifier.Input(
            runId: Self.run, records: records,
            seals: try seals ?? (records.isEmpty ? [] : [seal(records, at: records.count)]),
            installLog: log, installLogComplete: true, keys: keys, live: live, now: now,
            existingRuns: existingRuns, policy: policy)
    }

    func only(_ result: LogVerification, _ kind: LogFaultKind, seq: Int64?) {
        #expect(result.faults.map(\.kind).contains(kind), "\(kind) not found: \(result.faults)")
        #expect(result.faults.first { $0.kind == kind }?.seq == seq)
    }

    // MARK: Clean and reported

    @Test func cleanRunPasses() throws {
        let records = try Self.chain(Self.cleanEvents())
        let result = LogVerifier.verify(try input(records))
        #expect(result.faults == [])
        #expect(result.warnings == [])
        #expect(result.passed)
        #expect(result.sealedThrough == 5)
        #expect(result.records == 5)
        #expect(!result.legacy)
    }

    @Test func cleanRunFromAnExportWithoutColumnsPasses() throws {
        let records = try Self.chain(Self.cleanEvents()).map {
            LogVerifier.Record(bytes: $0.bytes, hash: $0.hash)
        }
        let log = try Self.installLog([Self.runHead(Self.run, count: 5)])
        var plain = try input(records, installLog: log)
        plain.installLogComplete = false
        #expect(LogVerifier.verify(plain).faults == [])
    }

    @Test func legacyRunIsReportedNotFailed() throws {
        let records = Self.cleanEvents().map { LogVerifier.Record(event: $0, canonical: nil) }
        let result = LogVerifier.verify(try input(records, seals: []))
        #expect(result.legacy)
        #expect(result.passed)
    }

    @Test func aLegacyLookingRunWithASealFails() throws {
        // Stripping every record's bytes to pass as legacy leaves the seal naming no record.
        let chained = try Self.chain(Self.cleanEvents())
        let stripped = Self.unchained(chained)
        let result = LogVerifier.verify(try input(stripped, seals: [seal(chained, at: 5)]))
        only(result, .seal, seq: 5)
    }

    @Test func lossCountsAndFailClosedAreReportedNotFailed() throws {
        var events = Self.cleanEvents()
        events[0] = Self.event(
            1, at: 0,
            attrs: [
                "marker": .string("start"), "state": .string("running"),
                "failClosed": .bool(false),
            ])
        events.insert(
            Self.event(
                3, at: 20, kind: .loss,
                attrs: ["what": .string("queue"), "count": .int(4), "reason": .string("full")]),
            at: 2)
        events.insert(
            Self.event(
                4, at: 30, kind: .loss, attrs: ["what": .string("queue"), "count": .int(1)]),
            at: 3)
        events.insert(
            Self.event(5, at: 40, kind: .loss, attrs: ["what": .string("blob"), "count": .int(1)]),
            at: 4)
        for index in events.indices { events[index].id = index + 1 }
        let records = try Self.chain(events)
        let result = LogVerifier.verify(try input(records))
        #expect(result.faults == [])
        #expect(result.lossCounts == ["queue": 2, "blob": 1])
        #expect(result.failClosedOff)
    }

    // MARK: Fault classes

    @Test func changedBytesAreAHashFault() throws {
        var records = try Self.chain(Self.cleanEvents())
        var bytes = records[2].bytes!
        bytes[bytes.index(bytes.startIndex, offsetBy: 20)] ^= 0x01
        records[2].bytes = bytes
        only(LogVerifier.verify(try input(records)), .hash, seq: 3)
    }

    @Test func removedBytesInAChainedRunAreAHashFault() throws {
        var records = try Self.chain(Self.cleanEvents())
        records[1].bytes = nil
        let result = LogVerifier.verify(try input(records))
        only(result, .hash, seq: 2)
        #expect(!result.legacy)
    }

    @Test func aWrongPrevHashIsALinkFault() throws {
        var events = Self.cleanEvents()
        var records = try Self.chain(events)
        // Record 3 re-made with a wrong link, its own hash correct.
        let bytes = try CanonicalEvent.bytes(
            of: events[2], deviceId: Self.device, eventId: UUID().uuidString.lowercased(),
            prevHash: records[0].hash, blobDigests: [:])
        events[2].prevHash = records[0].hash
        events[2].hash = CanonicalEvent.hash(bytes)
        records[2] = LogVerifier.Record(event: events[2], canonical: bytes)
        only(LogVerifier.verify(try input(records)), .link, seq: 3)
    }

    // Security negative: a middle install-log entry is
    // rewritten with its hash made again and the next entry's `prev_hash` column fixed up. The
    // next entry's body still carries the old link.
    @Test func aRewrittenInstallEntryWithAFixedUpLinkIsFound() throws {
        let records = try Self.chain(Self.cleanEvents())
        let tomb: (String, String?, [String: JSONValue]) = ("tombstone", "r-x", [:])
        var log = try Self.installLog([
            Self.runHead(Self.run, count: records.count), tomb, ("key-made", nil, [:]),
        ])
        let members: [String: JSONValue] = [
            "kind": .string("tombstone"), "ts": .number(Double(log[1].ts)),
            "run_id": .string("r-x"), "prev_hash": .string(log[0].hash), "forged": .bool(true),
        ]
        log[1].body = try CanonicalJSON.encode(.object(members))
        log[1].hash = CanonicalEvent.hash(log[1].body)
        log[2].prevHash = log[1].hash
        let result = LogVerifier.verify(try input(records, installLog: log))
        only(result, .installLog, seq: nil)
        #expect(result.faults.first { $0.kind == .installLog }?.installId == 3)
    }

    // A log that starts with entries written before the change (no `prev_hash` in the
    // body) still verifies; one without it after one with it is a fault.
    @Test func anInstallLogThatStartsWithOldFormEntriesVerifies() throws {
        let records = try Self.chain(Self.cleanEvents())
        let items: [(kind: String, runId: String?, extra: [String: JSONValue])] = [
            ("key-made", nil, [:]), ("tombstone", "r-x", [:]),
            Self.runHead(Self.run, count: records.count), ("key-made", nil, [:]),
        ]
        let log = try Self.installLog(items, linkedFrom: 2)
        #expect(LogVerifier.verify(try input(records, installLog: log)).faults == [])
        var stripped = try Self.installLog(items)
        let old = try Self.installLog(items, linkedFrom: 4)
        stripped[3] = old[3]
        stripped[3].prevHash = stripped[2].hash
        let result = LogVerifier.verify(try input(records, installLog: stripped))
        only(result, .installLog, seq: nil)
        #expect(result.faults.first { $0.kind == .installLog }?.installId == 4)
    }

    @Test func aRemovedRecordIsASeqGap() throws {
        var records = try Self.chain(Self.cleanEvents())
        let full = records
        records.remove(at: 2)
        let result = LogVerifier.verify(try input(records, seals: [seal(full, at: 5)]))
        only(result, .seq, seq: 4)
        only(result, .link, seq: 4)
    }

    @Test func aRepeatedRecordIsASeqFault() throws {
        var records = try Self.chain(Self.cleanEvents())
        records.insert(records[1], at: 2)
        only(LogVerifier.verify(try input(records)), .seq, seq: 2)
    }

    @Test func aChangedColumnIsAColumnsFault() throws {
        var records = try Self.chain(Self.cleanEvents())
        records[1].columns?.summary = "rm -rf"
        let result = LogVerifier.verify(try input(records))
        only(result, .columns, seq: 2)
        #expect(result.faults.first { $0.kind == .columns }?.detail == "summary")
    }

    @Test func aRecordOfAnotherRunIsAColumnsFault() throws {
        var records = try Self.chain(Self.cleanEvents())
        records = records.map { LogVerifier.Record(bytes: $0.bytes, hash: $0.hash) }
        var plain = try input(records)
        plain.runId = "run_01HZ9999999999999999999999"
        let result = LogVerifier.verify(plain)
        #expect(result.faults.first { $0.kind == .columns }?.detail == "run_id")
    }

    @Test func noStartMarkerIsNoStart() throws {
        var events = Self.cleanEvents()
        events[0] = Self.event(1, at: 0, attrs: ["state": .string("starting")])
        only(LogVerifier.verify(try input(try Self.chain(events))), .noStart, seq: 1)
    }

    @Test func aRunThatFailedWhileStartingIsNotNoStart() throws {
        let events = [
            Self.event(1, at: 0, attrs: ["state": .string("starting")]),
            Self.event(2, at: 5, attrs: ["state": .string("failed"), "marker": .string("end")]),
        ]
        #expect(LogVerifier.verify(try input(try Self.chain(events))).faults == [])
    }

    @Test func aMarkerFromTheGuestDoesNotCount() throws {
        var events = Self.cleanEvents()
        events[0] = Self.event(
            1, at: 0, trust: .guest,
            attrs: ["marker": .string("start"), "state": .string("running")])
        only(LogVerifier.verify(try input(try Self.chain(events))), .noStart, seq: 1)
    }

    @Test func noEndAndNotLiveIsNotEnded() throws {
        let records = try Self.chain(Array(Self.cleanEvents().prefix(4)))
        only(LogVerifier.verify(try input(records)), .notEnded, seq: 4)
        let live = LogVerifier.verify(
            try input(records, live: true, now: Self.t0 + 130 * Self.second))
        #expect(live.faults == [])
    }

    @Test func moreThan150sBetweenMarkersIsAHeartbeatGap() throws {
        var events = Self.cleanEvents()
        events[3] = Self.marker(4, at: 211, "heartbeat")
        events[4] = Self.marker(5, at: 230, "end")
        only(LogVerifier.verify(try input(try Self.chain(events))), .heartbeatGap, seq: 4)
        // Exactly 150 s is not a gap.
        events[3] = Self.marker(4, at: 210, "heartbeat")
        #expect(LogVerifier.verify(try input(try Self.chain(events))).faults == [])
    }

    @Test func aLiveRunSilentFor150sIsAHeartbeatGap() throws {
        let records = try Self.chain(Array(Self.cleanEvents().prefix(4)))
        let result = LogVerifier.verify(
            try input(records, live: true, now: Self.t0 + 271 * Self.second))
        only(result, .heartbeatGap, seq: 4)
    }

    @Test func aSealByAnUnknownKeyFailsThePolicy() throws {
        let records = try Self.chain(Self.cleanEvents())
        let stranger = MLDSA87SealSigner(try MLDSA87.PrivateKey())
        let strangerP = P384SealSigner(P384.Signing.PrivateKey())
        let result = LogVerifier.verify(
            try input(records, seals: [seal(records, at: 5, signers: [stranger, strangerP])]))
        only(result, .seal, seq: 5)
        only(result, .unsealedTail, seq: 1)
    }

    @Test func aClassicalOnlySealFailsBothPolicies() throws {
        let records = try Self.chain(Self.cleanEvents())
        let classical = try seal(records, at: 5, signers: [p384])
        only(LogVerifier.verify(try input(records, seals: [classical])), .seal, seq: 5)
        let pq = try input(records, seals: [classical], policy: .pq)
        only(LogVerifier.verify(pq), .seal, seq: 5)
    }

    @Test func aPqOnlySealPassesPqAndFailsHybrid() throws {
        let records = try Self.chain(Self.cleanEvents())
        let pqSeal = try seal(records, at: 5, signers: [mlDsa])
        #expect(LogVerifier.verify(try input(records, seals: [pqSeal], policy: .pq)).passed)
        only(LogVerifier.verify(try input(records, seals: [pqSeal])), .seal, seq: 5)
    }

    @Test func aSealNamingAnotherHeadIsASealFault() throws {
        let records = try Self.chain(Self.cleanEvents())
        let wrong = try seal(records, at: 5, head: records[3].hash)
        only(LogVerifier.verify(try input(records, seals: [wrong])), .seal, seq: 5)
        let otherRun = try seal(records, at: 5, runId: "run_01HZ9999999999999999999999")
        only(LogVerifier.verify(try input(records, seals: [otherRun])), .seal, seq: 5)
    }

    @Test func aSealOverRewrittenRecordsIsASealFault() throws {
        // The records are rebuilt consistently after the seal: only the seal tells.
        let original = try Self.chain(Self.cleanEvents())
        var events = Self.cleanEvents()
        events[1].summary = "something else"
        let rebuilt = try Self.chain(events)
        let result = LogVerifier.verify(try input(rebuilt, seals: [seal(original, at: 5)]))
        only(result, .seal, seq: 5)
    }

    @Test func recordsAfterTheLastSealAreAnUnsealedTail() throws {
        let records = try Self.chain(Self.cleanEvents())
        let early = try seal(records, at: 3)
        only(LogVerifier.verify(try input(records, seals: [early])), .unsealedTail, seq: 4)
        // A live run: a warning, not a fault.
        let live = try Self.chain(Array(Self.cleanEvents().prefix(4)))
        let result = LogVerifier.verify(
            try input(
                live, seals: [seal(live, at: 3)], live: true, now: Self.t0 + 130 * Self.second))
        #expect(result.faults == [])
        #expect(result.warnings.map(\.kind) == [.unsealedTail])
        #expect(result.warnings.first?.seq == 4)
    }

    @Test func aSealUnavailableEventIsAFault() throws {
        var events = Self.cleanEvents()
        events[1] = Self.event(
            2, at: 10, kind: .system,
            attrs: ["sealUnavailable": .bool(true), "reason": .string("no key")])
        only(LogVerifier.verify(try input(try Self.chain(events))), .sealUnavailable, seq: 2)
    }

    @Test func aGoneRunWithoutTombstoneHasVanished() throws {
        let log = try Self.installLog([Self.runHead(Self.run, count: 5)])
        only(LogVerifier.verify(try input([], installLog: log)), .vanished, seq: nil)
        #expect(LogVerifier.verify(try input([], installLog: log)).faults.first?.installId == 1)
        let tomb = try Self.installLog([
            Self.runHead(Self.run, count: 5), ("tombstone", Self.run, ["eventCount": .number(5)]),
        ])
        #expect(LogVerifier.verify(try input([], installLog: tomb)).faults == [])
        // Another run listed in the log and gone, from the existing runs.
        let records = try Self.chain(Self.cleanEvents())
        let two = try Self.installLog([
            Self.runHead("run_01HZ8888888888888888888888", count: 3),
            Self.runHead(Self.run, count: 5),
        ])
        let result = LogVerifier.verify(
            try input(records, installLog: two, existingRuns: [Self.run]))
        only(result, .vanished, seq: nil)
        #expect(result.faults.first?.installId == 1)
    }

    @Test func aRemovedTailBelowTheRunHeadCountIsASeqFault() throws {
        let records = try Self.chain(Self.cleanEvents())
        let log = try Self.installLog([Self.runHead(Self.run, count: 7)])
        only(LogVerifier.verify(try input(records, installLog: log)), .seq, seq: 5)
    }

    @Test func aChangedInstallEntryBreaksTheInstallLog() throws {
        let records = try Self.chain(Self.cleanEvents())
        var log = try Self.installLog([
            ("key-made", nil, ["alg": .string("ml-dsa-87")]), Self.runHead(Self.run, count: 5),
        ])
        log[0].body = try CanonicalJSON.encode(
            .object([
                "kind": .string("key-made"), "ts": .number(Double(Self.t0)),
                "alg": .string("ecdsa-p384-sha384"),
            ]))
        let result = LogVerifier.verify(try input(records, installLog: log))
        #expect(result.faults.first { $0.kind == .installLog }?.installId == 1)
    }

    @Test func aRemovedInstallEntryBreaksTheInstallLog() throws {
        let records = try Self.chain(Self.cleanEvents())
        var log = try Self.installLog([
            ("key-made", nil, [:]), ("loss", nil, [:]), Self.runHead(Self.run, count: 5),
        ])
        log.remove(at: 1)
        let result = LogVerifier.verify(try input(records, installLog: log))
        #expect(result.faults.first { $0.kind == .installLog }?.installId == 2)
    }

    @Test func aChangedInstallColumnBreaksTheInstallLog() throws {
        let records = try Self.chain(Self.cleanEvents())
        var log = try Self.installLog([Self.runHead(Self.run, count: 5)])
        log[0].runId = "run_01HZ9999999999999999999999"
        let result = LogVerifier.verify(try input(records, installLog: log))
        #expect(result.faults.first { $0.kind == .installLog }?.installId == 1)
    }

    @Test func aTruncatedInstallLogUnderAnInstallSealBreaksIt() throws {
        let records = try Self.chain(Self.cleanEvents())
        let full = try Self.installLog([("key-made", nil, [:]), Self.runHead(Self.run, count: 5)])
        let installSeal = try Seal.make(
            SealBody(
                deviceId: Self.device, scope: .install, runId: nil, head: full[1].hash, seq: 2,
                ts: Self.t0), signers: [mlDsa, p384])
        let clean = try input(
            records, seals: [seal(records, at: 5), installSeal], installLog: full)
        #expect(LogVerifier.verify(clean).faults == [])
        let cut = try input(
            records, seals: [seal(records, at: 5), installSeal], installLog: [full[0]])
        #expect(LogVerifier.verify(cut).faults.first { $0.kind == .installLog }?.installId == 2)
    }

    // A gap that a `sleep` marker begins is not a heartbeat gap; without the marker it is.
    @Test func aSleepMarkerCoversTheGapAfterIt() throws {
        var events = Self.cleanEvents()
        events[2] = Self.marker(3, at: 60, "sleep")
        events[3] = Self.marker(4, at: 600, "wake")
        events[4] = Self.marker(5, at: 630, "end")
        #expect(LogVerifier.verify(try input(try Self.chain(events))).faults == [])
        events[2] = Self.marker(3, at: 60, "heartbeat")
        events[3] = Self.marker(4, at: 600, "heartbeat")
        only(LogVerifier.verify(try input(try Self.chain(events))), .heartbeatGap, seq: 4)
    }

    @Test func aLiveRunAsleepIsNotAHeartbeatGap() throws {
        var events = Array(Self.cleanEvents().prefix(3))
        events[2] = Self.marker(3, at: 60, "sleep")
        let records = try Self.chain(events)
        let result = LogVerifier.verify(
            try input(records, live: true, now: Self.t0 + 900 * Self.second))
        #expect(result.faults == [])
    }

    // A `seal-unavailable` entry of the install log for the run
    // names the fault; the run is not reported as an unsealed tail.
    @Test func anInstallLogSealUnavailableNamesTheRun() throws {
        let records = try Self.chain(Self.cleanEvents())
        let log = try Self.installLog([
            ("seal-unavailable", Self.run, ["reason": .string("keys loading")])
        ])
        let result = LogVerifier.verify(try input(records, seals: [], installLog: log))
        #expect(result.faults.map(\.kind).contains(.sealUnavailable))
        #expect(!result.faults.map(\.kind).contains(.unsealedTail))
        // Another run's entry does not name this run.
        let other = try Self.installLog([
            ("seal-unavailable", "run_01HZ9999999999999999999999", [:])
        ])
        let unsealed = LogVerifier.verify(try input(records, seals: [], installLog: other))
        #expect(unsealed.faults.map(\.kind).contains(.unsealedTail))
        #expect(!unsealed.faults.map(\.kind).contains(.sealUnavailable))
    }

    // In a file the run-head line counts only as far as an install seal covers it, and
    // `live` is never taken from a file (the input says not live); a cut file has a tail.
    @Test func aRunHeadLineWithNoInstallSealIsNotTrusted() throws {
        let records = try Self.chain(Self.cleanEvents())
        let log = try Self.installLog([Self.runHead(Self.run, count: 9)])
        var partial = try input(records, installLog: log)
        partial.installLogComplete = false
        #expect(LogVerifier.verify(partial).faults == [])
        var complete = partial
        complete.installLogComplete = true
        #expect(LogVerifier.verify(complete).faults.map(\.kind).contains(.seq))
        // With an install seal over the entry, the line is trusted again.
        let installSeal = try Seal.make(
            SealBody(
                deviceId: Self.device, scope: .install, runId: nil, head: log[0].hash, seq: 1,
                ts: Self.t0),
            signers: [mlDsa, p384])
        var sealed = partial
        sealed.seals.append(installSeal)
        #expect(LogVerifier.verify(sealed).faults.map(\.kind).contains(.seq))
    }

    @Test func aCutFileWithNoSealHasAnUnsealedTail() throws {
        let records = try Self.chain(Array(Self.cleanEvents().prefix(3)))
        var cut = try input(records, seals: [], installLog: [])
        cut.installLogComplete = false
        let result = LogVerifier.verify(cut)
        #expect(result.faults.map(\.kind).contains(.unsealedTail))
        #expect(result.faults.map(\.kind).contains(.notEnded))
    }

    // The records' device id must be the file's (or the Mac's).
    @Test func aRecordOfAnotherDeviceIsAColumnsFault() throws {
        let records = try Self.chain(Self.cleanEvents())
        var named = try input(records)
        named.deviceId = Self.device
        #expect(LogVerifier.verify(named).faults == [])
        named.deviceId = "0192f0c4-0000-7000-8000-000000000000"
        #expect(LogVerifier.verify(named).faults.map(\.kind).contains(.columns))
    }
}

// P2-3: the chain head in the `run-head` entry and the tombstone.
extension LogVerifierTests {
    static func headEntry(
        _ kind: String, _ records: [LogVerifier.Record], seq: Int? = nil, head: String? = nil
    ) -> (String, String?, [String: JSONValue]) {
        let at = seq ?? records.count
        return (
            kind, run,
            [
                "runId": .string(run), "eventCount": .number(Double(records.count)),
                "chainHead": .string(head ?? records[at - 1].hash!),
                "headSeq": .number(Double(at)),
            ]
        )
    }

    static func faults(_ result: LogVerification) -> [LogFaultKind] { result.faults.map(\.kind) }

    @Test func aRunHeadWithTheRightHeadPasses() throws {
        let records = try Self.chain(Self.cleanEvents())
        let log = try Self.installLog([Self.headEntry("run-head", records)])
        #expect(LogVerifier.verify(try input(records, installLog: log)).faults == [])
    }

    @Test func eventsAfterTheHeadSeqAreAllowed() throws {
        let records = try Self.chain(Self.cleanEvents())
        let log = try Self.installLog([Self.headEntry("run-head", records, seq: 3)])
        #expect(LogVerifier.verify(try input(records, installLog: log)).faults == [])
    }

    @Test func aChangedEventAtHeadSeqIsFound() throws {
        var records = try Self.chain(Self.cleanEvents())
        let log = try Self.installLog([Self.headEntry("run-head", records)])
        records[4] = LogVerifier.Record(
            bytes: records[4].bytes, hash: "sha384:" + String(repeating: "a", count: 96))
        #expect(
            Self.faults(LogVerifier.verify(try input(records, installLog: log))).contains(
                .chainHead))
    }

    @Test func aCutEventAtHeadSeqIsFound() throws {
        var records = try Self.chain(Self.cleanEvents())
        let log = try Self.installLog([Self.headEntry("run-head", records)])
        records.removeLast()
        let result = LogVerifier.verify(try input(records, installLog: log))
        #expect(Self.faults(result).contains(.chainHead))
    }

    @Test func aTombstoneThatAgreesPasses() throws {
        let records = try Self.chain(Self.cleanEvents())
        let log = try Self.installLog([
            Self.headEntry("run-head", records), Self.headEntry("tombstone", records),
        ])
        #expect(LogVerifier.verify(try input([], seals: [], installLog: log)).faults == [])
    }

    @Test func aTombstoneWhoseHeadDisagreesIsFound() throws {
        let records = try Self.chain(Self.cleanEvents())
        let other = "sha384:" + String(repeating: "b", count: 96)
        let log = try Self.installLog([
            Self.headEntry("run-head", records),
            Self.headEntry("tombstone", records, head: other),
        ])
        let result = LogVerifier.verify(try input([], installLog: log))
        #expect(Self.faults(result).contains(.chainHead))
        let older = try Self.installLog([
            Self.headEntry("run-head", records), Self.headEntry("tombstone", records, seq: 4),
        ])
        #expect(
            Self.faults(LogVerifier.verify(try input([], installLog: older))).contains(.chainHead))
    }

    @Test func aTombstoneAgainstASealThatReachesPastIt() throws {
        let records = try Self.chain(Self.cleanEvents())
        let log = try Self.installLog([
            Self.headEntry("run-head", records, seq: 4),
            Self.headEntry("tombstone", records, seq: 4),
        ])
        // The seal is kept and checks against its record; it reaches past the tombstone's head.
        let result = LogVerifier.verify(try input(records, installLog: log))
        #expect(Self.faults(result).contains(.chainHead))
    }

    @Test func legacyIsReportedNotFailedAndFailsOnAChainedRun() throws {
        let records = try Self.chain(Self.cleanEvents())
        let legacy: (String, String?, [String: JSONValue]) = (
            "run-head", Self.run,
            ["runId": .string(Self.run), "eventCount": .number(5), "legacy": .bool(true)]
        )
        let log = try Self.installLog([legacy])
        #expect(
            Self.faults(LogVerifier.verify(try input(records, installLog: log))) == [.chainHead])
        // No chained event: a legacy mark is fine.
        let old = Self.unchained(records)
        let result = LogVerifier.verify(try input(old, seals: [], installLog: log))
        #expect(!Self.faults(result).contains(.chainHead))
    }

    @Test func anEntryWrittenBeforeTheChangeStillVerifies() throws {
        let records = try Self.chain(Self.cleanEvents())
        let log = try Self.installLog([Self.runHead(Self.run, count: 5)])
        #expect(LogVerifier.verify(try input(records, installLog: log)).faults == [])
        let tomb = try Self.installLog([
            Self.runHead(Self.run, count: 5), ("tombstone", Self.run, ["eventCount": .number(5)]),
        ])
        #expect(LogVerifier.verify(try input([], installLog: tomb)).faults == [])
    }

    @Test func aHalfFilledEntryIsAFault() throws {
        let records = try Self.chain(Self.cleanEvents())
        for extra: [String: JSONValue] in [
            ["chainHead": .string(records[4].hash!)], ["headSeq": .number(5)],
            ["legacy": .bool(true), "headSeq": .number(5)],
            ["chainHead": .string(records[4].hash!), "headSeq": .number(5), "legacy": .bool(true)],
        ] {
            var members: [String: JSONValue] = [
                "runId": .string(Self.run), "eventCount": .number(5),
            ]
            members.merge(extra) { $1 }
            let log = try Self.installLog([("run-head", Self.run, members)])
            #expect(
                Self.faults(LogVerifier.verify(try input(records, installLog: log))) == [.chainHead]
            )
        }
    }
}
