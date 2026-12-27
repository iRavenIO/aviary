import CryptoKit
import Foundation
import Testing

@testable import AviaryKit

// The rules of the record contract, section 11, that the verifier did not hold at first.
// Each negative test has its honest twin.

extension LogVerifierTests {
    static let otherRun = "run_01HZ9999999999999999999999"

    /// Records from members, chained: the test may leave out or change any member first.
    static func rechain(
        _ events: [Event], _ change: (Int, inout [String: JSONValue]) -> Void
    ) throws -> [LogVerifier.Record] {
        var previous: String?
        var out: [LogVerifier.Record] = []
        for event in events {
            let bytes = try CanonicalEvent.bytes(
                of: event, deviceId: device, eventId: "0192f0c4-7b3a-7c1e-8a52-3f1d9e4b6a11",
                prevHash: previous, blobDigests: [:])
            guard case .object(var members) = try CanonicalJSON.parseStrict(bytes) else {
                throw SealError.malformed("test")
            }
            change(event.id, &members)
            let made = try CanonicalJSON.encode(.object(members))
            previous = CanonicalEvent.hash(made)
            out.append(LogVerifier.Record(bytes: made, hash: previous))
        }
        return out
    }

    func installSeal(
        _ log: [LogVerifier.InstallEntry], at id: Int, device: String = Self.device
    ) throws -> Data {
        try Seal.make(
            SealBody(
                deviceId: device, scope: .install, runId: nil, head: log[id - 1].hash,
                seq: Int64(id), ts: Self.t0),
            signers: [mlDsa, p384])
    }

    /// The input as an export file gives it: no columns, a part of the installation log.
    func fileInput(
        _ records: [LogVerifier.Record], seals: [Data], installLog: [LogVerifier.InstallEntry]
    ) -> LogVerifier.Input {
        LogVerifier.Input(
            runId: Self.run,
            records: records.map { LogVerifier.Record(bytes: $0.bytes, hash: $0.hash) },
            seals: seals, installLog: installLog, installLogComplete: false, keys: keys,
            policy: .hybrid, deviceId: Self.device)
    }

    /// Everything of a file that is honest but the change: a finished run under its seals.
    func finished(_ records: [LogVerifier.Record]) throws -> LogVerifier.Input {
        let log = try Self.installLog([Self.headEntry("run-head", records)])
        return fileInput(
            records, seals: [try seal(records, at: records.count), try installSeal(log, at: 1)],
            installLog: log)
    }

    /// One handmade entry: right in itself, with any id and link.
    static func handmade(
        id: Int, kind: String = "tombstone", prevHash: String = LogVerifier.installGenesis,
        extra: [String: JSONValue] = [:]
    ) throws -> LogVerifier.InstallEntry {
        var members = extra
        members["kind"] = .string(kind)
        members["ts"] = .number(Double(t0))
        members["run_id"] = .string(run)
        members["prev_hash"] = .string(prevHash)
        let body = try CanonicalJSON.encode(.object(members))
        return LogVerifier.InstallEntry(
            id: id, kind: kind, runId: run, ts: t0, body: body, hash: CanonicalEvent.hash(body),
            prevHash: prevHash)
    }

    func first(_ result: LogVerification, _ kind: LogFaultKind) -> LogFault? {
        result.faults.first { $0.kind == kind }
    }

    // MARK: An emptied export

    @Test func aFileWithNoRecordsAndAHandmadeTombstoneIsNoStart() throws {
        let records = try Self.chain(Self.cleanEvents())
        let kept = try seal(records, at: 5)
        for seals in [[], [kept]] {
            let result = LogVerifier.verify(
                fileInput([], seals: seals, installLog: [try Self.handmade(id: 7)]))
            #expect(Self.faults(result).contains(.noStart), "\(result.faults)")
            #expect(first(result, .noStart)?.seq == nil)
        }
        // Without any line it was a fault already.
        #expect(
            Self.faults(LogVerifier.verify(fileInput([], seals: [], installLog: []))) == [.noStart])
    }

    // The harder form: a real entry under a real seal, and the handmade one far below it. Nothing
    // links the two, so the seal says nothing about the handmade one.
    @Test func aHandmadeTombstoneWithALowIdIsNotReached() throws {
        let records = try Self.chain(Self.cleanEvents())
        let log = try Self.installLog([
            ("key-made", nil, [:]), ("loss", nil, [:]), ("key-made", nil, [:]),
        ])
        let real = log[2]
        let seals = [try seal(records, at: 5), try installSeal(log, at: 3)]
        let result = LogVerifier.verify(
            fileInput([], seals: seals, installLog: [try Self.handmade(id: 1), real]))
        #expect(Self.faults(result).contains(.noStart), "\(result.faults)")
        #expect(result.sealedThrough == nil)
        // Next to it, with a link that does not hold: no better.
        let beside = LogVerifier.verify(
            fileInput([], seals: seals, installLog: [try Self.handmade(id: 2), real]))
        #expect(Self.faults(beside).contains(.noStart))
        #expect(Self.faults(beside).contains(.installLog))
        // Above the sealed entry: after what the seal covers.
        let above = LogVerifier.verify(
            fileInput(
                [], seals: seals,
                installLog: [real, try Self.handmade(id: 4, prevHash: real.hash)]))
        #expect(Self.faults(above).contains(.noStart))
        // With a head claim of its own the handmade line is still not read as one.
        let claim: [String: JSONValue] = [
            "chainHead": .string(records[4].hash!), "headSeq": .number(5),
        ]
        let claimed = LogVerifier.verify(
            fileInput(
                [], seals: seals, installLog: [try Self.handmade(id: 1, extra: claim), real]))
        #expect(Self.faults(claimed).contains(.noStart))
    }

    @Test func aFileOfADeletedRunUnderAnInstallSealPasses() throws {
        let records = try Self.chain(Self.cleanEvents())
        let log = try Self.installLog([
            ("key-made", nil, [:]), Self.headEntry("run-head", records),
            ("run-head", Self.otherRun, ["eventCount": .number(1)]),
            Self.headEntry("tombstone", records), ("key-made", nil, [:]),
        ])
        let seals = [try seal(records, at: 5), try installSeal(log, at: 5)]
        let result = LogVerifier.verify(
            fileInput([], seals: seals, installLog: Array(log[1...])))
        #expect(result.faults == [])
        #expect(result.records == 0)
        #expect(result.sealedThrough == 5)
        // One entry taken out of the middle: the tombstone is still reached, the run-head not.
        let gap = LogVerifier.verify(
            fileInput([], seals: seals, installLog: [log[1], log[3], log[4]]))
        #expect(!Self.faults(gap).contains(.noStart))
        // One taken out between the tombstone and the seal: nothing reaches the tombstone.
        let cut = LogVerifier.verify(fileInput([], seals: seals, installLog: [log[3]]))
        #expect(Self.faults(cut).contains(.noStart))
    }

    // A handmade run-head with a low id does not count either.
    @Test func aHandmadeRunHeadWithALowIdDoesNotAccuse() throws {
        let records = try Self.chain(Self.cleanEvents())
        var input = try finished(records)
        let log = try Self.installLog([
            ("key-made", nil, [:]), ("loss", nil, [:]), Self.headEntry("run-head", records),
        ])
        input.installLog = [
            try Self.handmade(id: 1, kind: "run-head", extra: ["eventCount": .number(99)]), log[2],
        ]
        input.seals = [try seal(records, at: 5), try installSeal(log, at: 3)]
        #expect(LogVerifier.verify(input).faults == [])
        input.installLog.removeFirst()
        #expect(LogVerifier.verify(input).faults == [])
    }

    // MARK: Missing and mistyped members

    @Test(
        arguments: [nil, .string("5"), .number(5.5), .number(0), .number(-2), .bool(true)]
            as [JSONValue?])
    func aRecordWithoutASeqIsAColumnsFault(value: JSONValue?) throws {
        let records = try Self.rechain(Self.cleanEvents()) { seq, members in
            if seq == 3 { members["seq"] = value }
        }
        let result = LogVerifier.verify(try finished(records))
        #expect(first(result, .columns)?.seq == 3, "\(result.faults)")
        #expect(first(result, .columns)?.count == 1)
        // Its position stands for it in every other check.
        #expect(Self.faults(result) == [.columns])
    }

    @Test(
        arguments: [
            ("ts", nil), ("ts", .string("5")), ("ts", .number(1.5)), ("kind", nil),
            ("kind", .number(1)), ("trust", nil), ("trust", .bool(true)), ("event_id", nil),
            ("event_id", .number(3)), ("origin", nil), ("outcome", nil), ("summary", nil),
            ("summary", .number(0)), ("device_id", nil), ("run_id", .number(1)), ("schema", nil),
            ("schema", .number(1)),
        ] as [(String, JSONValue?)])
    func aRecordWithoutAMemberItMustHaveIsAColumnsFault(name: String, value: JSONValue?) throws {
        // Record 2 is a tool call, so no marker is lost with its member.
        let records = try Self.rechain(Self.cleanEvents()) { seq, members in
            if seq == 2 { members[name] = value }
        }
        let result = LogVerifier.verify(try finished(records))
        #expect(Self.faults(result) == [.columns], "\(name): \(result.faults)")
        #expect(first(result, .columns)?.seq == 2)
    }

    @Test func aFirstRecordWithANumberAsPrevHashIsAColumnsFault() throws {
        let records = try Self.rechain(Self.cleanEvents()) { seq, members in
            if seq == 1 { members["prev_hash"] = .number(5) }
        }
        #expect(first(LogVerifier.verify(try finished(records)), .columns)?.seq == 1)
        let later = try Self.rechain(Self.cleanEvents()) { seq, members in
            if seq == 3 { members["prev_hash"] = .number(5) }
        }
        let result = LogVerifier.verify(try finished(later))
        #expect(first(result, .columns)?.seq == 3)
        #expect(first(result, .link)?.seq == 3)
    }

    // An optional member of a wrong type is as if it were not there.
    @Test func anOptionalMemberOfAWrongTypeIsNoFault() throws {
        let records = try Self.rechain(Self.cleanEvents()) { seq, members in
            if seq == 2 {
                members["end_ts"] = .string("x")
                members["tool_use_id"] = .number(1)
                members["attrs"] = .number(1)
                members["later"] = .array([])
            }
        }
        #expect(LogVerifier.verify(try finished(records)).faults == [])
    }

    @Test func aLossFromTheGuestIsAColumnsFaultAndNotCounted() throws {
        let attrs: [String: RecordJSON] = [
            "what": .string("queue"), "count": .int(1), "fromTs": .int(Self.t0),
            "toTs": .int(Self.t0), "reason": .string("full"),
        ]
        var events = Self.cleanEvents()
        events[1] = Self.event(2, at: 10, kind: .loss, trust: .guest, attrs: attrs)
        let result = LogVerifier.verify(try finished(try Self.chain(events)))
        #expect(first(result, .columns)?.seq == 2)
        #expect(result.lossCounts == [:])
        events[1] = Self.event(2, at: 10, kind: .loss, attrs: attrs)
        let honest = LogVerifier.verify(try finished(try Self.chain(events)))
        #expect(honest.faults == [])
        #expect(honest.lossCounts == ["queue": 1])
    }

    @Test(
        arguments: [
            ("ts", .number(Double(LogVerifierTests.t0) + 0.5)), ("ts", .string("1")), ("ts", nil),
            ("kind", .number(1)), ("run_id", .number(7)), ("eventCount", .number(5.5)),
            ("eventCount", .string("5")),
        ] as [(String, JSONValue?)])
    func anInstallEntryWithAFractionBreaksTheInstallLog(name: String, value: JSONValue?) throws {
        let records = try Self.chain(Self.cleanEvents())
        var log = try Self.installLog([Self.headEntry("run-head", records)])
        guard case .object(var members) = try CanonicalJSON.parseStrict(log[0].body) else { return }
        members[name] = value
        // The copies beside the body follow it as far as they can.
        if name == "run_id" { log[0].runId = nil }
        log[0].body = try CanonicalJSON.encode(.object(members))
        log[0].hash = CanonicalEvent.hash(log[0].body)
        let result = LogVerifier.verify(
            try input(
                records, seals: [seal(records, at: 5), installSeal(log, at: 1)], installLog: log))
        #expect(first(result, .installLog)?.installId == 1, "\(result.faults)")
    }

    // MARK: Items 1 and 8, the size of a record and a line feed in it

    @Test func aRecordOver32768BytesIsAColumnsFault() throws {
        func sized(_ size: Int) throws -> [LogVerifier.Record] {
            try Self.rechain(Self.cleanEvents()) { seq, members in
                guard seq == 2 else { return }
                members["pad"] = .string("")
                let bare = (try? CanonicalJSON.encode(.object(members)).count) ?? 0
                members["pad"] = .string(String(repeating: "x", count: size - bare))
            }
        }
        let most = try sized(CanonicalEvent.maxBytes)
        #expect(most[1].bytes?.count == 32_768)
        #expect(LogVerifier.verify(try finished(most)).faults == [])
        let over = LogVerifier.verify(try finished(try sized(CanonicalEvent.maxBytes + 1)))
        #expect(first(over, .columns)?.seq == 2)
    }

    @Test func aRecordThatHoldsALineFeedIsAColumnsFault() throws {
        var records = try Self.chain([Self.marker(1, at: 0, "start"), Self.marker(2, at: 5, "end")])
        var bytes = records[1].bytes!
        bytes.insert(0x0A, at: bytes.startIndex + 1)
        records[1] = LogVerifier.Record(bytes: bytes, hash: CanonicalEvent.hash(bytes))
        #expect(first(LogVerifier.verify(try finished(records)), .columns)?.seq == 2)
    }

    // MARK: Two rules of the markers and the tail

    // A crash while the run started: no marker, no end, and it never ran.
    @Test func aCrashWhileStartingIsNotEndedOnly() throws {
        let events = [
            Self.event(1, at: 0, kind: .system),
            Self.event(2, at: 5, attrs: ["state": .string("interrupted")]),
        ]
        let result = LogVerifier.verify(try input(try Self.chain(events)))
        #expect(Self.faults(result) == [.notEnded])
        #expect(first(result, .notEnded)?.seq == 2)
        // A run that ran and lost its start marker is still named.
        let ran = events + [Self.marker(3, at: 6, "heartbeat")]
        #expect(
            Self.faults(LogVerifier.verify(try input(try Self.chain(ran)))) == [
                .noStart, .notEnded,
            ])
    }

    @Test func anUnsealedSealUnavailableLineDoesNotRenameTheTail() throws {
        let records = try Self.chain(Self.cleanEvents())
        let log = try Self.installLog([
            ("seal-unavailable", Self.run, ["reason": .string("keys loading")])
        ])
        let early = try seal(records, at: 3)
        let loose = LogVerifier.verify(fileInput(records, seals: [early], installLog: log))
        #expect(Self.faults(loose) == [.unsealedTail])
        // Under an install seal the entry is the sender's word.
        let sealed = LogVerifier.verify(
            fileInput(records, seals: [early, try installSeal(log, at: 1)], installLog: log))
        #expect(Self.faults(sealed) == [.sealUnavailable])
        #expect(first(sealed, .sealUnavailable)?.seq == 4)
    }

    // MARK: Schema, sender, equality

    @Test func anUnknownSchemaIsASchemaFault() throws {
        let schema = try #require(LogFaultKind(rawValue: "schema"))
        let records = try Self.rechain(Self.cleanEvents()) { seq, members in
            if seq == 2 {
                members["schema"] = .string("aviary-event/v2")
                // Nothing else in it is judged.
                members["ts"] = nil
                members["trust"] = nil
            }
        }
        let result = LogVerifier.verify(try finished(records))
        #expect(Self.faults(result) == [schema])
        #expect(first(result, schema)?.seq == 2)
    }

    @Test func aMissingMarkerLineStaysAColumnsFault() throws {
        var records = try Self.chain(Self.cleanEvents())
        let marker = Data(#"{"schema":"aviary-missing/v1","seq":2}"#.utf8)
        let input = try finished(records)
        records[1] = LogVerifier.Record(bytes: marker, hash: CanonicalEvent.hash(marker))
        var damaged = input
        damaged.records = records
        let result = LogVerifier.verify(damaged)
        #expect(first(result, .columns)?.seq == 2)
        #expect(!result.faults.contains { $0.kind.rawValue == "schema" })
    }

    @Test func aSealOfAnotherDeviceIsASealFault() throws {
        let records = try Self.chain(Self.cleanEvents())
        let foreign = try Seal.make(
            SealBody(
                deviceId: "0192f0c4-0000-7000-8000-000000000000", scope: .run, runId: Self.run,
                head: records[4].hash!, seq: 5, ts: Self.t0),
            signers: [mlDsa, p384])
        let log = try Self.installLog([Self.headEntry("run-head", records)])
        for known in [Self.device, nil] {
            var input = try finished(records)
            input.deviceId = known
            #expect(LogVerifier.verify(input).faults == [])
            input.seals = [foreign, try installSeal(log, at: 1)]
            #expect(first(LogVerifier.verify(input), .seal)?.seq == 5)
            input.seals = [
                try seal(records, at: 5),
                try installSeal(log, at: 1, device: "0192f0c4-0000-7000-8000-000000000000"),
            ]
            let install = first(LogVerifier.verify(input), .seal)
            #expect(install?.installId == 1 && install?.seq == nil)
        }
    }

    // The sender is not known at all: a deleted run, and an export without a device id.
    @Test func aSealIsNotHeldAgainstAnUnknownDevice() throws {
        let records = try Self.chain(Self.cleanEvents())
        let log = try Self.installLog([
            Self.headEntry("run-head", records), Self.headEntry("tombstone", records),
        ])
        var input = fileInput(
            [], seals: [try seal(records, at: 5), try installSeal(log, at: 2)], installLog: log)
        input.deviceId = nil
        #expect(LogVerifier.verify(input).faults == [])
    }

    @Test func idsAreComparedByTheirBytes() throws {
        let one = "caf\u{e9}"
        let two = "cafe\u{301}"
        // Swift calls the two texts equal.
        #expect(one == two)
        let records = try Self.rechain(Self.cleanEvents()) { _, members in
            members["device_id"] = .string(one)
        }
        var input = try finished(records)
        input.deviceId = two
        input.seals = []
        #expect(first(LogVerifier.verify(input), .columns)?.seq == 1)
        input.deviceId = one
        #expect(first(LogVerifier.verify(input), .columns) == nil)
        let mixed = try Self.rechain(Self.cleanEvents()) { seq, members in
            members["device_id"] = .string(seq == 3 ? two : one)
        }
        var held = try finished(mixed)
        held.deviceId = nil
        held.seals = []
        #expect(first(LogVerifier.verify(held), .columns)?.seq == 3)
        let runs = try Self.rechain(Self.cleanEvents()) { _, members in
            members["run_id"] = .string(one)
        }
        var named = try finished(runs)
        named.runId = two
        #expect(first(LogVerifier.verify(named), .columns)?.seq == 1)
    }

    // MARK: Installation bodies

    @Test func anInstallBodyWithANameTwiceBreaksTheInstallLog() throws {
        let records = try Self.chain(Self.cleanEvents())
        var log = try Self.installLog([Self.headEntry("run-head", records)])
        let text = String(decoding: log[0].body, as: UTF8.self)
        log[0].body = Data(
            text.replacingOccurrences(
                of: "\"eventCount\":5", with: "\"eventCount\":9,\"eventCount\":5"
            )
            .utf8)
        log[0].hash = CanonicalEvent.hash(log[0].body)
        let result = LogVerifier.verify(
            try input(
                records, seals: [seal(records, at: 5), installSeal(log, at: 1)], installLog: log))
        #expect(first(result, .installLog)?.installId == 1, "\(result.faults)")
    }

    // An event record has every member an entry needs, so the same bytes were good in both
    // places.
    @Test func anEventRecordIsNoInstallEntry() throws {
        let records = try Self.chain(Self.cleanEvents())
        let loss = Self.event(
            9, at: 1, kind: .loss,
            attrs: [
                "what": .string("queue"), "count": .int(1), "fromTs": .int(1), "toTs": .int(1),
                "reason": .string("full"),
            ])
        var log = try Self.installLog([Self.headEntry("run-head", records)])
        let body = try CanonicalEvent.bytes(
            of: loss, deviceId: Self.device, eventId: "0192f0c4-7b3a-7c1e-8a52-3f1d9e4b6a11",
            prevHash: log[0].hash, blobDigests: [:])
        log.append(
            LogVerifier.InstallEntry(
                id: 2, kind: "loss", runId: Self.run, ts: loss.ts, body: body,
                hash: CanonicalEvent.hash(body), prevHash: log[0].hash))
        let result = LogVerifier.verify(
            try input(
                records, seals: [seal(records, at: 5), installSeal(log, at: 2)], installLog: log))
        #expect(first(result, .installLog)?.installId == 2)
    }

    // MARK: The interval

    /// A run whose start marker names `interval`, with one heartbeat after `gap` microseconds.
    private func paced(_ interval: RecordJSON?, gap: Int64) throws -> LogVerification {
        var attrs: [String: RecordJSON] = [
            "marker": .string("start"), "state": .string("running"),
        ]
        if let interval { attrs["heartbeatSeconds"] = interval }
        var beat = Self.marker(2, at: 0, "heartbeat")
        beat.ts = Self.t0 + gap
        var end = Self.marker(3, at: 0, "end")
        end.ts = beat.ts + 1
        let records = try Self.chain([Self.event(1, at: 0, attrs: attrs), beat, end])
        return LogVerifier.verify(try finished(records))
    }

    @Test func aRunWithAnIntervalOf600SecondsPasses() throws {
        var events = [
            Self.event(
                1, at: 0,
                attrs: [
                    "marker": .string("start"), "state": .string("running"),
                    "heartbeatSeconds": .int(600),
                ])
        ]
        for beat in 1...4 {
            events.append(Self.marker(beat + 1, at: Int64(beat) * 600, "heartbeat"))
        }
        events.append(Self.marker(6, at: 2_500, "end"))
        #expect(LogVerifier.verify(try finished(try Self.chain(events))).faults == [])
        // Live: the time from the last marker to now has the same limit.
        let live = try Self.chain(Array(events.prefix(3)))
        for (seconds, passes) in [(1_500, true), (1_501, false)] {
            let result = LogVerifier.verify(
                try input(
                    live, live: true, now: Self.t0 + (1_200 + Int64(seconds)) * Self.second))
            #expect(result.faults.isEmpty == passes, "\(seconds): \(result.faults)")
        }
    }

    @Test func theLimitIsTwoAndAHalfIntervals() throws {
        for (interval, limit) in [
            (nil, 150), (15, 150), (60, 150), (61, 152.5), (120, 300), (600, 1_500),
        ] as [(Int64?, Double)] {
            let most = Int64(limit * 1_000_000)
            let named = interval.map { RecordJSON.int($0) }
            #expect(try paced(named, gap: most).faults == [], "\(String(describing: interval))")
            let over = try paced(named, gap: most + 1)
            #expect(Self.faults(over) == [.heartbeatGap], "\(String(describing: interval))")
            #expect(first(over, .heartbeatGap)?.seq == 2)
        }
    }

    @Test(
        arguments: [.string("60"), .double(60.5), .int(14), .int(601), .bool(true)] as [RecordJSON])
    func aBadIntervalIsAColumnsFault(value: RecordJSON) throws {
        let result = try paced(value, gap: 150_000_000)
        #expect(Self.faults(result) == [.columns])
        #expect(first(result, .columns)?.seq == 1)
        // The limit is then 150 s, so a bad value buys no time.
        #expect(try Self.faults(paced(value, gap: 150_000_001)) == [.columns, .heartbeatGap])
    }

    // Only the host's start marker is read, and a second one holds from there on.
    @Test func eachStartMarkerHoldsUntilTheNextOne() throws {
        func start(_ seq: Int, at seconds: Int64, _ interval: Int64) -> Event {
            Self.event(
                seq, at: seconds,
                attrs: [
                    "marker": .string("start"), "state": .string("running"),
                    "heartbeatSeconds": .int(interval),
                ])
        }
        let events = [
            start(1, at: 0, 600), start(2, at: 1_000, 60), Self.marker(3, at: 1_151, "end"),
        ]
        #expect(
            Self.faults(LogVerifier.verify(try finished(try Self.chain(events)))) == [
                .heartbeatGap
            ])
    }

    // MARK: The actor is no matter of the verdict

    @Test(
        arguments: [
            .object([
                "kind": .string("person"), "id": .string("uid:501"), "vouched_by": .string("mac"),
            ]),
            .object(["kind": .string("robot"), "vouched_by": .string("nobody")]),
            .object(["kind": .string("person"), "more": .array([.number(1)])]),
            .object([:]), .string("me"), .number(1),
        ] as [JSONValue])
    func anUnknownActorIsNoFault(actor: JSONValue) throws {
        let records = try Self.rechain(Self.cleanEvents()) { _, members in
            members["actor"] = actor
        }
        #expect(LogVerifier.verify(try finished(records)).faults == [])
    }
}
