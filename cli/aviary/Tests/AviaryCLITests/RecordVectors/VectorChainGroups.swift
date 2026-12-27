import Foundation

@testable import AviaryKit

// Sections 16.3 to 16.5 of the record contract: the actor, the chain and the markers.

extension VectorWorld {
    private static let actorJSON: JSONValue = [
        "id": "uid:501", "kind": "person", "vouched_by": "mac",
    ]

    /// Section 16.3.
    func actorGroup() throws -> VectorGroup {
        var group = VectorGroup("actor")
        var events = [Self.marker(1, "start", at: Self.t0)]
        var shown: [VectorCase.Shown] = [.init(seq: 1, text: "not recorded")]
        for voucher in [EventActor.Voucher.mac, .cluster, .odin] {
            for (kind, id, who) in [
                (EventActor.Kind.person, "alice@example.com", "alice@example.com"),
                (.key, "key_01HZ", "the key key_01HZ"), (.program, nil, "the program in the run"),
                (.system, nil, "Aviary"),
            ] {
                var event = Self.net(events.count + 1, at: Self.t0 + Self.second)
                event.actor = EventActor(
                    kind: kind, id: id, vouchedBy: voucher,
                    voucherId: voucher == .odin ? "inst_01HZ" : nil)
                let says =
                    switch voucher {
                    case .mac: "this Mac"
                    case .cluster: "the cluster"
                    case .odin: "Odin inst_01HZ"
                    }
                shown.append(.init(seq: Int64(event.id), text: "\(who), says \(says)"))
                events.append(event)
            }
        }
        events.append(Self.marker(14, "end", at: Self.t0 + 2 * Self.second))
        group.add(
            "every-kind-and-voucher", "Each kind of actor with each voucher",
            try log(try Self.chain(events)).file(), .init(sealed: 14, records: 14))
        group.cases[0].actors = shown

        // Forms that no writer makes and that no verifier may judge.
        var odd: [Int: Edit] = [:]
        odd[2] = Self.set("actor", ["kind": "robot", "vouched_by": "mac"])
        odd[4] = Self.set("actor", ["id": "x", "kind": "person", "vouched_by": "somebody"])
        odd[5] = Self.set(
            "actor", ["id": "uid:501", "kind": "person", "role": "owner", "vouched_by": "mac"])
        odd[7] = Self.set("actor", "alice")
        var agent = Self.net(3, at: Self.t0 + 60 * Self.second, trust: .agent)
        agent.source = .agentHook
        odd[3] = Self.set("actor", Self.actorJSON)
        group.add(
            "unknown-forms",
            "An unknown kind (2), an actor on a record of trust agent (3), an unknown voucher (4), an unknown member (5), an actor that is a text (7)",
            try rebuilt(odd, events: Self.baseEvents([3: agent])).file(),
            .init(sealed: 8, records: 8))
        group.cases[1].actors = [
            .init(seq: 2, text: "not known to this version"), .init(seq: 3, text: "not recorded"),
            .init(seq: 4, text: "not known to this version"),
            .init(seq: 5, text: "not known to this version"),
            .init(seq: 7, text: "not known to this version"),
        ]
        let unreadable = VectorVerdict(
            [.init(.link, 5), .init(.columns, 5)], sealed: 8, records: 8)
        group.add(
            "null-inside", "A null inside the actor of record 5, rebuilt",
            try rebuilt([
                5: Self.set("actor", ["id": .null, "kind": "system", "vouched_by": "mac"])
            ]).file(), unreadable)
        group.add(
            "name-twice-inside", "The member kind twice inside the actor of record 5, rebuilt",
            try rebuilt([
                5: { data in
                    try Self.replace("\"kind\":\"person\"", "\"kind\":\"person\",\"kind\":\"key\"")(
                        try Self.set("actor", Self.actorJSON)(data))
                }
            ]).file(), unreadable)

        var named = Self.baseEvents[4]
        named.actor = EventActor(
            kind: .person, id: "alice\u{202E}moc.live", vouchedBy: .cluster)
        let direction = try rebuilt([:], events: Self.baseEvents([5: named]))
        group.add(
            "direction-character", "An id with U+202E on record 5", try direction.file(),
            .init(sealed: 8, records: 8))
        group.cases[group.cases.count - 1].actors = [
            .init(seq: 5, text: "alice\\u{202E}moc.live, says the cluster")
        ]
        var changed = direction
        changed.records[4] = try Self.replace("\"id\":\"alice", "\"id\":\"malice")(
            changed.records[4])
        group.add(
            "id-changed", "The id of the actor of record 5 changed, in place", try changed.file(),
            .init([.init(.link, 6)], sealed: 8, records: 8))
        return group
    }

    /// Section 16.4.
    func chainGroup() throws -> VectorGroup {
        var group = VectorGroup("chain")
        func good(_ name: String, _ what: String, _ log: VectorLog) throws {
            group.add(name, what, try log.file(), .init(sealed: 8, records: 8))
        }
        func bad(
            _ name: String, _ what: String, _ log: VectorLog, _ faults: [VectorVerdict.Fault],
            sealed: Int64? = 8, records: Int = 8, losses: [String: Int] = [:]
        ) throws {
            group.add(
                name, what, try log.file(),
                .init(faults, losses: losses, sealed: sealed, records: records))
        }
        let reordered: Edit = { data in
            // The first member goes to the end.
            let text = String(decoding: data, as: UTF8.self)
            let attrs = "\"attrs\":{\"bytes\":10,\"host\":\"example.com\"}"
            guard text.hasPrefix("{\(attrs),") else { throw NotThere(text: attrs) }
            return Data(("{" + text.dropFirst(attrs.count + 2).dropLast() + ",\(attrs)}").utf8)
        }

        try good("base", "The base", base)
        try bad(
            "summary-changed", "One letter of the summary of record 5 changed, in place",
            try inPlace { $0[4] = try Self.replace("GET", "PET")($0[4]) }, [.init(.link, 6)])
        try bad(
            "last-summary-changed",
            "One letter of the summary of the last record changed, in place",
            try inPlace { $0[7] = try Self.replace("Marker: end", "Marker: and")($0[7]) },
            [.init(.seal, 8), .init(.unsealedTail, 4), .init(.chainHead, 8)], sealed: 3)
        try bad(
            "reordered", "Members of record 5 in another order, in place",
            try inPlace { $0[4] = try reordered($0[4]) }, [.init(.link, 6)])
        try good(
            "reordered-rebuilt", "Members of record 5 in another order, rebuilt",
            try rebuilt([5: reordered]))
        let unreadable: [VectorVerdict.Fault] = [.init(.link, 5), .init(.columns, 5)]
        try bad(
            "name-twice", "The member kind twice in record 5, rebuilt",
            try rebuilt([5: Self.replace("\"kind\":\"net\"", "\"kind\":\"net\",\"kind\":\"net\"")]),
            unreadable)
        try good(
            "other-number-form", "1.0e1 in place of 10 in record 5, rebuilt",
            try rebuilt([5: Self.replace("\"bytes\":10", "\"bytes\":1.0e1")]))
        try bad(
            "invalid-byte", "The byte FF over the U+FFFD in record 5, in place",
            try inPlace { $0[4] = try Self.replace("\u{FFFD}", Data([0xFF]))($0[4]) },
            [.init(.link, 5, count: 2), .init(.columns, 5)])
        let feed = try rebuilt([5: Self.replace("{\"attrs\":", "{\n\"attrs\":")])
        try group.add(
            "line-feed-in-a-record",
            "A line feed between two tokens of record 5, rebuilt, as a database holds it",
            store: feed.store(log: keyEntries + feed.entries),
            .init(unreadable, sealed: 8, records: 8))
        for (name, value) in [
            ("seq-missing", nil), ("seq-text", "5"), ("seq-fraction", 5.5),
        ] as [(String, JSONValue?)] {
            try bad(
                name,
                "The seq of record 5 is \(try value.map(CanonicalJSON.string) ?? "not there"), rebuilt",
                try rebuilt([5: Self.set("seq", value)]), [.init(.columns, 5)])
        }
        for name in ["ts", "kind", "trust", "event_id"] {
            try bad(
                "no-" + name.replacingOccurrences(of: "_", with: "-"),
                "Record 5 has no \(name), rebuilt", try rebuilt([5: Self.set(name, nil)]),
                [.init(.columns, 5)])
        }
        try bad(
            "first-link-no-text", "The first record has a prev_hash of 5, rebuilt",
            try rebuilt([1: Self.set("prev_hash", 5)]), [.init(.columns, 1)])
        try bad(
            "link-no-text", "Record 5 has a prev_hash of 5, rebuilt",
            try rebuilt([5: Self.set("prev_hash", 5)]), unreadable)
        try bad(
            "removed", "Record 5 removed, in place", try inPlace { $0.remove(at: 4) },
            [.init(.seq, 6, count: 2), .init(.link, 6)], records: 7)
        let without = Self.baseEvents.filter { $0.id != 5 }
        try bad(
            "left-out", "Record 5 left out, seq going from 4 to 6, rebuilt",
            try rebuilt([:], events: without), [.init(.seq, 6)], records: 7)
        let late = Self.baseEvents.suffix(3).map { event in
            var moved = event
            moved.id += 1
            return moved
        }
        let lossHere = Self.loss(5, at: Self.t0 + 80 * Self.second)
        try bad(
            "loss-before-a-gap", "A loss as record 5, and seq going on with 7, rebuilt",
            try rebuilt([:], events: Self.baseEvents.prefix(4) + [lossHere] + late),
            [.init(.seq, 7)], sealed: 9, losses: ["queue": 1])
        group.add(
            "loss", "A loss as record 5 and no gap",
            try rebuilt([:], events: Self.baseEvents([5: lossHere])).file(),
            .init(losses: ["queue": 1], sealed: 8, records: 8))
        try bad(
            "loss-of-the-guest", "A loss with trust guest as record 5, rebuilt",
            try rebuilt(
                [:],
                events: Self.baseEvents([
                    5: Self.loss(5, at: Self.t0 + 80 * Self.second, trust: .guest)
                ])), [.init(.columns, 5)])
        try bad(
            "twice", "Record 5 twice, in place", try inPlace { $0.insert($0[4], at: 4) },
            [.init(.seq, 5), .init(.link, 5)], records: 9)
        try bad(
            "exchanged", "Records 5 and 6 exchanged, in place", try inPlace { $0.swapAt(4, 5) },
            [.init(.seq, 6, count: 2), .init(.link, 6, count: 3)])
        try bad(
            "first-with-a-link", "The first record names a previous one, rebuilt",
            try rebuilt([1: Self.set("prev_hash", .string(LogVerifier.installGenesis))]),
            [.init(.link, 1)])
        try bad(
            "second-without-a-link", "The second record names none, rebuilt",
            try rebuilt([2: Self.set("prev_hash", nil)]), [.init(.link, 2)])
        try bad(
            "of-another-run", "Record 5 names another run, rebuilt",
            try rebuilt([5: Self.set("run_id", .string(Self.otherRun))]), [.init(.columns, 5)])
        try bad(
            "of-another-device", "Record 5 names another device, rebuilt",
            try rebuilt([5: Self.set("device_id", .string(Self.otherDevice))]),
            [.init(.columns, 5)])
        try bad(
            "schema-v2", "Record 5 has the schema aviary-event/v2, rebuilt",
            try rebuilt([5: Self.set("schema", "aviary-event/v2")]), [.init(.schema, 5)])
        try bad(
            "an-array", "Record 5 is an array, rebuilt",
            try rebuilt([5: { _ in Data("[1]".utf8) }]), unreadable)
        try bad(
            "no-json", "Record 5 is not JSON, rebuilt",
            try rebuilt([5: { _ in Data("GET example.com".utf8) }]), unreadable)
        try bad(
            "too-large", "Record 5 has 32,769 bytes, rebuilt",
            try rebuilt([
                5: { data in
                    let pad = CanonicalEvent.maxBytes + 1 - data.count
                    return try Self.replace(
                        "\"host\":\"", "\"host\":\"" + String(repeating: "x", count: pad))(data)
                }
            ]), unreadable)
        try databaseCases(&group)
        return group
    }

    /// Section 16.5.
    func markerGroup() throws -> VectorGroup {
        var group = VectorGroup("markers")
        let s = Self.second
        func add(
            _ name: String, _ what: String, _ events: [Event], _ faults: [VectorVerdict.Fault] = [],
            edits: [Int: Edit] = [:], losses: [String: Int] = [:], failClosedOff: Bool = false,
            state: String = "completed", ended: Bool = true
        ) throws {
            let count = events.count
            group.add(
                name, what,
                try log(try Self.chain(events, edits), state: state, ended: ended).file(),
                .init(
                    faults, losses: losses, sealed: Int64(count), records: count,
                    failClosedOff: failClosedOff))
        }
        func lifecycle(_ seq: Int, at ts: Int64) -> Event {
            Self.event(
                seq, at: ts, kind: .lifecycle, summary: "Running", attrs: ["state": "running"])
        }
        /// Start, one heartbeat after `gap`, end.
        func run(_ gap: Int64, _ interval: RecordJSON? = nil, trust: Trust = .host) -> [Event] {
            [
                Self.marker(
                    1, "start", at: Self.t0,
                    interval.map { ["heartbeatSeconds": $0] } ?? [:], trust: trust),
                Self.marker(2, "heartbeat", at: Self.t0 + gap),
                Self.marker(3, "end", at: Self.t0 + gap + s),
            ]
        }

        try add(
            "no-start", "Record 1 is no marker", Self.baseEvents([1: lifecycle(1, at: Self.t0)]),
            [.init(.noStart, 1)])
        try add(
            "no-end", "Record 8 is no marker",
            Self.baseEvents([8: lifecycle(8, at: Self.t0 + 150 * s)]), [.init(.notEnded, 8)],
            state: "interrupted", ended: false)
        try add(
            "two-starts", "Record 5 is a second start marker",
            Self.baseEvents([5: Self.marker(5, "start", at: Self.t0 + 80 * s)]))
        // Section 6.2: the origin of a marker is host.vm.
        var ofTheGateway = Self.baseEvents
        ofTheGateway[0].source = .hostGateway
        try add(
            "start-of-the-gateway", "The start marker has the origin host.gateway", ofTheGateway,
            [.init(.columns, 1), .init(.noStart, 1)])
        ofTheGateway = Self.baseEvents
        ofTheGateway[2].source = .hostGateway
        try add(
            "heartbeat-of-the-gateway", "The heartbeat at 3 has the origin host.gateway",
            ofTheGateway, [.init(.columns, 3)])
        var resumed = lifecycle(5, at: Self.t0 + 80 * s)
        resumed.source = .hostGateway
        try add(
            "no-marker-of-the-gateway",
            "Record 5 is a lifecycle record of the origin host.gateway with no marker",
            Self.baseEvents([5: resumed]))
        try add(
            "loss-without-a-name", "Record 5 is a loss with no what",
            Self.baseEvents([
                5: Self.event(
                    5, at: Self.t0 + 80 * s, kind: .loss, source: .hostGateway,
                    summary: "Records lost", status: .error, attrs: ["count": 1])
            ]), losses: ["": 1])

        let after = try Self.chain(
            Self.baseEvents + [
                Self.event(
                    9, at: Self.t0 + 190 * s, kind: .system, summary: "Keep running",
                    attrs: ["note": "keep-running"])
            ])
        group.add(
            "late-record-sealed",
            "A record after the end marker, with a late seal over it; the run-head names record 8",
            try log(after, sealed: [3, 8], headAt: 8).file(), .init(sealed: 9, records: 9))
        group.add(
            "late-record", "A record after the end marker that no seal covers",
            try log(after, sealed: [3, 8], sealLast: false, headAt: 8).file(),
            .init([.init(.unsealedTail, 9)], sealed: 8, records: 9))
        try add(
            "never-ran", "Failed before it ran: an end marker and no start marker",
            [
                Self.event(1, at: Self.t0, kind: .system, summary: "The image is missing"),
                Self.marker(2, "end", at: Self.t0 + s, ["state": "failed"]),
            ], state: "failed")

        let limits: [(String, RecordJSON?, Int64)] = [
            ("none", nil, 150 * s), ("15", 15, 150 * s), ("60", 60, 150 * s),
            ("61", 61, 152_500_000), ("600", 600, 1_500 * s),
        ]
        for (name, interval, limit) in limits {
            let what =
                (interval == nil ? "No heartbeatSeconds" : "heartbeatSeconds is \(name)")
                + ", \(limit) microseconds"
            try add("interval-\(name)-at-the-limit", what, run(limit, interval))
            try add(
                "interval-\(name)-over-the-limit", what + " and one more", run(limit + 1, interval),
                [.init(.heartbeatGap, 2)])
        }
        try add(
            "old-log-of-600", "Heartbeats 600 s apart and no heartbeatSeconds",
            [
                Self.marker(1, "start", at: Self.t0),
                Self.marker(2, "heartbeat", at: Self.t0 + 600 * s),
                Self.marker(3, "heartbeat", at: Self.t0 + 1_200 * s),
                Self.marker(4, "end", at: Self.t0 + 1_201 * s),
            ], [.init(.heartbeatGap, 2, count: 2)])
        for (name, value) in [
            ("text", "60"), ("fraction", .double(60.5)), ("too-small", 14), ("too-large", 601),
        ] as [(String, RecordJSON)] {
            try add(
                "interval-\(name)", "heartbeatSeconds out of its form or range",
                run(60 * s, value), [.init(.columns, 1)])
        }
        try add(
            "interval-of-the-guest",
            "heartbeatSeconds is 5000 on a start marker of trust guest, which counts for nothing",
            run(60 * s, 5000, trust: .guest), [.init(.noStart, 1)])
        try add(
            "start-of-the-guest", "A start marker of trust guest", run(60 * s, trust: .guest),
            [.init(.noStart, 1)])
        try add(
            "sleep", "Eight hours between sleep and wake",
            [
                Self.marker(1, "start", at: Self.t0), Self.marker(2, "sleep", at: Self.t0 + 60 * s),
                Self.marker(3, "wake", at: Self.t0 + 28_860 * s),
                Self.marker(4, "end", at: Self.t0 + 28_900 * s),
            ])
        try add(
            "crash-while-starting", "System records and no marker at all",
            [
                Self.event(1, at: Self.t0, kind: .system, summary: "Image checked"),
                Self.event(2, at: Self.t0 + s, kind: .system, summary: "Disk made"),
            ], [.init(.notEnded, 2)], state: "interrupted", ended: false)
        try add(
            "clock-set-forward", "The clock set forward by 200 s between two heartbeats",
            Self.baseEvents.map { event in
                var moved = event
                if event.id >= 6 { moved.ts += 200 * s }
                return moved
            }, [.init(.heartbeatGap, 6)])
        try add(
            "crash", "A batch loss and no end marker",
            Array(Self.baseEvents.prefix(7)) + [Self.loss(8, at: Self.t0 + 130 * s, what: "batch")],
            [.init(.notEnded, 8)], losses: ["batch": 1], state: "interrupted", ended: false)
        try add(
            "fail-closed-off", "failClosed is false on the start marker",
            Self.baseEvents([1: Self.marker(1, "start", at: Self.t0, ["failClosed": false])]),
            failClosedOff: true)
        try add(
            "seal-unavailable", "Record 5 says that a seal could not be made",
            Self.baseEvents([
                5: Self.event(
                    5, at: Self.t0 + 80 * s, kind: .system, summary: "Seal unavailable: a test",
                    status: .error, attrs: ["reason": "a test", "sealUnavailable": true])
            ]), [.init(.sealUnavailable, 5)])

        // A live run, as the daemon reads it from its database.
        let records = Array(base.records.prefix(3))
        var live = base
        live.records = records
        live.entries = keyEntries
        live.seals = [base.seals[0], try seal(keyEntries[1])]
        let last = Self.t0 + 60 * s
        try group.add(
            "live-at-the-limit", "A live run, 150 s after its last marker",
            store: live.store(live: true, now: last + 150 * s), .init(sealed: 3, records: 3))
        try group.add(
            "live-over-the-limit", "A live run, 150 s and 1 microsecond after its last marker",
            store: live.store(live: true, now: last + 150 * s + 1),
            .init([.init(.heartbeatGap, 3)], sealed: 3, records: 3))
        live.records = Array(base.records.prefix(5))
        try group.add(
            "live-with-a-tail", "A live run with two records after its last seal",
            store: live.store(live: true, now: last + 30 * s),
            .init(warnings: [.init(.unsealedTail, 4)], sealed: 3, records: 5))
        try restartCases(&group)
        return group
    }

    /// A live run whose log has an end marker: from there the time counts from a new start marker.
    private func restartCases(_ group: inout VectorGroup) throws {
        let s = Self.second
        let again = Self.t0 + 9_000 * s
        let events =
            Self.baseEvents + [
                Self.event(9, at: again, kind: .system, summary: "Starting again"),
                Self.marker(10, "start", at: again + 10 * s),
                Self.marker(11, "heartbeat", at: again + 70 * s),
            ]
        for (name, what, count, now) in [
            (
                "live-starting-again", "A live run an hour after a record that follows its end", 9,
                again + 3_600 * s
            ),
            (
                "live-again-at-the-limit",
                "A live run that ended and started again, 150 s after its last marker", 11,
                again + 220 * s
            ),
            (
                "live-again-over-the-limit", "The same run 1 microsecond later", 11,
                again + 220 * s + 1
            ),
        ] {
            var live = base
            live.records = try Self.chain(Array(events.prefix(count)))
            live.entries = keyEntries
            live.seals = [
                try seal(head: CanonicalEvent.hash(live.records[count - 1]), seq: Int64(count)),
                try seal(keyEntries[1]),
            ]
            try group.add(
                name, what, store: live.store(live: true, now: now),
                .init(
                    name == "live-again-over-the-limit" ? [.init(.heartbeatGap, 11)] : [],
                    sealed: Int64(count), records: count))
        }
    }

    /// What only a database can show: a stored hash beside the bytes, and records without bytes.
    private func databaseCases(_ group: inout VectorGroup) throws {
        let changed = try inPlace {
            $0[4] = try Self.replace("GET example.com", "GET example.org")($0[4])
        }
        var input = changed.store(log: keyEntries + changed.entries)
        input.records[4].hash = CanonicalEvent.hash(base.records[4])
        try group.add(
            "bytes-changed-in-a-database",
            "The bytes of record 5 changed, in place, and its stored hash not", store: input,
            .init([.init(.hash, 5)], sealed: 8, records: 8))

        var old = base
        old.entries = keyEntries
        old.seals = [try seal(keyEntries[1])]
        input = old.store()
        input.records = input.records.map { _ in LogVerifier.Record(bytes: nil, hash: nil) }
        try group.add(
            "legacy", "No record has bytes, a hash or a link", store: input,
            .init(sealed: nil, records: 8, legacy: true))
        let stripped: [VectorVerdict.Fault] = [
            .init(.hash, 1, count: 8), .init(.unsealedTail, 1), .init(.notEnded, 8),
        ]
        var one = input
        one.records[4].hash = CanonicalEvent.hash(base.records[4])
        try group.add(
            "hash-without-bytes", "The same, and record 5 still has its hash", store: one,
            .init(stripped, sealed: nil, records: 8))
        one = input
        one.records[4].columns = StoreFile.link(
            CanonicalEvent.hash(base.records[3]), of: 5, run: Self.run)
        try group.add(
            "link-without-bytes", "The same, and record 5 still has its prev_hash", store: one,
            .init(stripped, sealed: nil, records: 8))
    }
}
