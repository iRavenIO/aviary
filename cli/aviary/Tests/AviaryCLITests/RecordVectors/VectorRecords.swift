import CryptoKit
import Foundation

@testable import AviaryKit
@testable import AviaryStorage

// Section 16.2 of the record contract: records the writer makes, each with what went in.

extension VectorWorld {
    /// One event for a writer and the bytes that must come out.
    struct Write {
        var name: String
        var event: Event
        /// Which of the members of section 4.2 the record must have. Written by hand.
        var moved: Set<String> = []
    }

    /// The members of section 4.2.
    static let movable: Set<String> = [
        "attrs_blob", "attrs_form", "attrs_omitted", "blobs_blob", "summary_cut", "tool_use_id_cut",
    ]

    private static func digests(_ data: Data) -> (sha256: String, sha384: String) {
        (ContentHash.sha256Hex(data), BlobDigests.sha384Hex(data))
    }

    /// The lines of `records.json` for `writes`, whose records are `made`. `blob` gives the
    /// content that a digest in a record names.
    private static func lines(
        _ writes: [Write], _ made: [Data], file: String, store: Bool,
        digests: [String: (sha256: String, sha384: String)] = [:], faults: [String: String] = [:],
        blob: (String) throws -> Data
    ) throws -> [JSONValue] {
        var previous: String?
        return try zip(writes, made).map { write, bytes in
            let event = write.event
            var input: [String: JSONValue] = [
                "seq": .number(Double(event.id)), "ts": .number(Double(event.ts)),
                "kind": .string(event.kind.rawValue), "origin": .string(event.source.rawValue),
                "trust": .string(event.trust.rawValue), "outcome": .string(event.status.rawValue),
                "summary": .string(event.summary), "device_id": .string(device),
                "run_id": .string(run), "event_id": .string(eventId(event.id)),
            ]
            if let end = event.endTs { input["end_ts"] = .number(Double(end)) }
            if let parent = event.parentId { input["parent_seq"] = .number(Double(parent)) }
            if let tool = event.toolUseId { input["tool_use_id"] = .string(tool) }
            if let actor = event.actor { input["actor"] = actor.json }
            if let previous { input["prev_hash"] = .string(previous) }
            // As JSON texts: they may hold what this file itself may not.
            for (name, value) in [("attrs_json", event.attrs), ("blobs_json", event.blobs)] {
                guard let value, let raw = CanonicalEvent.rawAttrsBytes(of: value) else { continue }
                input[name] = .string(String(decoding: raw, as: UTF8.self))
            }
            var known: [String: JSONValue] = [:]
            if case .object(let blobs)? = event.blobs {
                for case .string(let name) in blobs.values {
                    if let pair = digests[name] {
                        known[name] =
                            pair.sha384.isEmpty
                            ? ["fault": .string(faults[name] ?? "no-digest")]
                            : ["sha384": .string(pair.sha384)]
                    } else if ContentHash.isSHA256Hex(name) {
                        known[name] = ["fault": "missing"]
                    }
                }
            }
            if !known.isEmpty { input["known_blobs"] = .object(known) }
            let hash = CanonicalEvent.hash(bytes)
            previous = hash
            guard let record = CanonicalEvent.members(of: bytes) else {
                throw NotThere(text: "a record")
            }
            var stored: [String: JSONValue] = [:]
            for name in ["attrs_blob", "blobs_blob"] {
                guard let sha = record[name]?.members?["sha256"]?.text else { continue }
                stored[name] = .string(String(decoding: try blob(sha), as: UTF8.self))
            }
            var m: [String: JSONValue] = [
                "name": .string(write.name), "event": .object(input), "store_open": .bool(store),
                "file": .string("records/\(file).jsonl"), "bytes": .number(Double(bytes.count)),
                "record": .string(String(decoding: bytes, as: UTF8.self)), "hash": .string(hash),
                "moved": .array(write.moved.sorted().map { .string($0) }),
            ]
            if !stored.isEmpty { m["blobs_written"] = .object(stored) }
            return .object(m)
        }
    }

    /// What the daemon writes: every kind, and every way out for a record that does not fit.
    static func daemonWrites() throws -> [Write] {
        var all: [Write] = []
        func add(
            _ name: String, _ kind: EventKind, _ source: EventSource, _ trust: Trust = .host,
            _ attrs: RecordJSON? = nil, blobs: RecordJSON? = nil, status: EventStatus = .ok,
            summary: String? = nil, tool: String? = nil, moved: Set<String> = [],
            _ change: (inout Event) -> Void = { _ in }
        ) {
            var event = event(
                all.count + 1, at: t0 + Int64(all.count) * second, kind: kind, source: source,
                trust: trust, summary: summary ?? name, status: status, attrs: attrs, blobs: blobs)
            event.toolUseId = tool
            change(&event)
            all.append(Write(name: name, event: event, moved: moved))
        }
        func kind(
            _ kind: EventKind, _ source: EventSource, _ trust: Trust = .host, _ attrs: RecordJSON
        ) { add("kind-\(kind.rawValue)", kind, source, trust, attrs) }

        add(
            "kind-lifecycle", .lifecycle, .hostVM, .host,
            [
                "clock": "host-realtime", "heartbeatSeconds": 60, "marker": "start",
                "policy": "none", "state": "running",
            ], summary: "Run started"
        ) { $0.actor = .macPerson(uid: 501) }
        kind(.system, .hostVM, .host, ["note": "restart"])
        kind(.user, .agentHook, .agent, ["chars": 12])
        kind(.context, .agentHook, .agent, ["files": ["CLAUDE.md"]])
        kind(.assistant, .agentOTel, .agent, ["cost": .double(0.0125), "tokens": 1200])
        add(
            "kind-tool", .tool, .agentHook, .agent, ["name": "Bash"], status: .running,
            tool: "toolu_1"
        ) { $0.parentId = 3 }
        kind(.process, .guestSensor, .guest, ["pid": 42])
        kind(.file, .hostShare, .host, ["path": "a.txt"])
        add("kind-net", .net, .hostGateway, .host, ["host": "example.com"]) {
            $0.endTs = $0.ts + 1
        }
        kind(.dns, .hostGateway, .host, ["name": "example.com"])
        add(
            "kind-blocked", .blocked, .hostGateway, .host, ["host": "example.org"], status: .blocked
        )
        kind(.checkpoint, .hostShare, .host, ["id": 1])
        kind(.apply, .hostShare, .host, ["files": 2])
        add("kind-gap", .gap, .guestSensor, .guestRoot, ["from": 1], status: .error)
        kind(.alert, .hostMonitor, .host, ["rule": "disk"])
        kind(.advisor, .hostMonitor, .host, ["step": "offered"])
        kind(.browser, .hostGateway, .host, ["actor": "agent", "step": "open"])
        add(
            "kind-loss", .loss, .hostGateway, .host,
            LossEvent.attrs(what: "row", count: 2, fromTs: t0, toTs: t0 + 5, reason: "full"),
            status: .error
        ) {
            $0.ts = t0
            $0.endTs = t0 + 5
        }

        let large = String(repeating: "x", count: 33_000)
        let clean: RecordJSON = ["text": .string(large)]
        add("attrs-over-the-size", .net, .hostGateway, .host, clean, moved: ["attrs_blob"])
        for (name, attrs) in [
            ("attrs-over-2-53", ["big": 9_007_199_254_740_993]),
            ("attrs-null-in-an-array", ["list": [1, .null]]),
            ("attrs-name-not-ascii", ["\u{E9}": 1]),
        ] as [(String, RecordJSON)] {
            add(name, .net, .hostGateway, .host, attrs, moved: ["attrs_blob", "attrs_form"])
        }
        var many: [String: RecordJSON] = [:]
        for index in 0..<320 {
            many[String(format: "part-%03d", index)] = .string(
                digests(Data("part \(index)".utf8)).sha256)
        }
        add(
            "blobs-over-the-size", .net, .hostGateway, .host, blobs: .object(many),
            moved: ["blobs_blob"])
        // The cut of the summary falls between a letter and its accent.
        add(
            "both-cuts", .tool, .agentHook, .agent, clean, blobs: .object(many),
            summary: String(repeating: "e", count: 64) + "\u{301}"
                + String(repeating: "b", count: 99),
            tool: String(repeating: "t", count: 33_000),
            moved: ["attrs_blob", "blobs_blob", "summary_cut", "tool_use_id_cut"])
        // `blobs` is what is too large, and `attrs` still moves first.
        add(
            "attrs-move-before-blobs", .net, .hostGateway, .host, ["host": "example.com"],
            blobs: .object(many), moved: ["attrs_blob", "blobs_blob"])
        // One byte too large: the cut of the summary alone would do, and both are cut.
        func cutTogether(_ tool: String) -> Event {
            let seq = all.count + 1
            var event = event(
                seq, at: t0 + Int64(seq - 1) * second, kind: .tool, source: .agentHook,
                trust: .agent, summary: String(repeating: "s", count: 200))
            event.toolUseId = tool
            return event
        }
        let short = try CanonicalEvent.bytes(
            of: cutTogether("t"), deviceId: device, eventId: eventId(all.count + 1),
            prevHash: LogVerifier.installGenesis, blobDigests: [:])
        let long = cutTogether(
            String(repeating: "t", count: CanonicalEvent.maxBytes + 2 - short.count))
        add(
            "cuts-come-together", .tool, .agentHook, .agent, summary: long.summary,
            tool: long.toolUseId, moved: ["summary_cut", "tool_use_id_cut"])
        add(
            "null-in-attrs", .net, .hostGateway, .host, ["gone": .null, "inner": ["gone": .null]])
        add("byte-order-mark-in-front", .net, .hostGateway, summary: "\u{FEFF}hidden")
        let full = all.count + 1
        let empty = event(
            full, at: t0 + Int64(full - 1) * second, kind: .net, source: .hostGateway,
            summary: "bytes-32768", attrs: ["text": ""])
        let bare = try CanonicalEvent.bytes(
            of: empty, deviceId: device, eventId: eventId(full),
            prevHash: LogVerifier.installGenesis, blobDigests: [:])
        add(
            "bytes-32768", .net, .hostGateway, .host,
            ["text": .string(String(repeating: "x", count: CanonicalEvent.maxBytes - bare.count))])
        add("last", .lifecycle, .hostVM, .host, ["marker": "end", "state": "completed"])
        return all
    }

    /// Every form of an entry of `blobs` (section 4.3).
    static func blobWrites() -> (
        writes: [Write], digests: [String: (sha256: String, sha384: String)],
        faults: [String: String]
    ) {
        var digests: [String: (sha256: String, sha384: String)] = [:]
        var faults: [String: String] = [:]
        var blobs: [String: RecordJSON] = ["wrong": "not a digest"]
        let known = Self.digests(Data("a body\n".utf8))
        digests[known.sha256] = known
        blobs["requestBody"] = .string(known.sha256)
        for fault in ["no-store", "missing", "unreadable", "digest-mismatch", "no-digest"] {
            let sha = Self.digests(Data(fault.utf8)).sha256
            digests[sha] = (sha, "")
            faults[sha] = fault
            blobs[fault] = .string(sha)
        }
        return (
            [
                Write(name: "start", event: marker(1, "start", at: t0)),
                Write(
                    name: "every-form-of-a-blob",
                    event: event(
                        2, at: t0 + second, kind: .net, source: .hostGateway, summary: "Blobs",
                        blobs: .object(blobs))),
                Write(name: "end", event: marker(3, "end", at: t0 + 2 * second)),
            ], digests, faults
        )
    }

    /// The events of section 7 in a run of a program that is no coding agent. No code of the Mac
    /// writes them; the canonical form of each is the product's.
    static func commandRun() throws -> (
        writes: [Write], digests: [String: (sha256: String, sha384: String)]
    ) {
        let alice = EventActor(kind: .person, id: "alice@example.com", vouchedBy: .cluster)
        let key = EventActor(
            kind: .key, id: "key_01HZ", vouchedBy: .odin, voucherId: "inst_01HZ")
        let system = EventActor(kind: .system, vouchedBy: .cluster)
        var all: [Write] = []
        var known: [String: (sha256: String, sha384: String)] = [:]
        func body(_ text: String) -> (blob: RecordJSON, digest: RecordJSON, size: RecordJSON) {
            let pair = digests(Data(text.utf8))
            known[pair.sha256] = pair
            return (
                .string(pair.sha256), .string("sha384:" + pair.sha384), .int(Int64(text.utf8.count))
            )
        }
        func add(
            _ name: String, _ kind: EventKind, _ summary: String, _ attrs: RecordJSON,
            blobs: RecordJSON? = nil, status: EventStatus = .ok, _ actor: EventActor? = nil
        ) {
            all.append(
                Write(
                    name: name,
                    event: event(
                        all.count + 1, at: t0 + Int64(all.count) * second, kind: kind,
                        summary: summary, status: status, attrs: attrs, blobs: blobs, actor: actor))
            )
        }
        func closed(
            _ name: String, _ id: String, _ reason: String, _ more: [String: RecordJSON] = [:],
            act: String = "exec", status: EventStatus = .ok, by actor: EventActor? = nil
        ) {
            var attrs: [String: RecordJSON] = [
                "act": .string(act), "step": "closed", "id": .string(id), "reason": .string(reason),
                "durationMs": 412, "stdinBytes": 0, "stdoutBytes": 0, "bodies": "stored",
            ]
            if act == "exec" { attrs["stderrBytes"] = 0 }
            attrs.merge(more) { $1 }
            add(
                name, .process, act == "exec" ? "Exec closed" : "Shell closed", .object(attrs),
                status: status, actor)
        }
        let input = body("make test\n")
        let output = body("ok\n")

        add(
            "start", .lifecycle, "Run started",
            [
                "clock": "host-realtime", "heartbeatSeconds": 60, "marker": "start",
                "policy": "none", "state": "running",
            ], alice)
        add(
            "main-opened", .process, "Exec opened",
            ["act": "exec", "argv": ["make", "all"], "id": "main", "step": "opened"], alice)
        all.append(Write(name: "net", event: net(3, at: t0 + 2 * second)))
        add(
            "exec-opened", .process, "Exec opened",
            [
                "act": "exec", "argv": ["sh", "-s"], "cwd": "/workspace", "id": "x1",
                "step": "opened", "user": "agent",
            ], alice)
        add(
            "exec-joined", .process, "Exec joined", ["act": "exec", "id": "x1", "step": "joined"],
            key)
        add(
            "exec-exited", .process, "Exec closed",
            [
                "act": "exec", "bodies": "stored", "durationMs": 412, "exit": 0,
                "fromGuest": ["exit", "reason"], "id": "x1", "reason": "exited", "stderrBytes": 0,
                "stdinBytes": input.size, "stdinDigest": input.digest, "stdoutBytes": output.size,
                "stdoutDigest": output.digest, "step": "closed",
            ], blobs: ["stdin": input.blob, "stdout": output.blob])
        closed(
            "exec-signal-policy-off", "x2", "signal",
            [
                "bodies": "policy-off", "fromGuest": ["reason", "signal"], "signal": "SIGKILL",
                "stderrBytes": output.size, "stderrDigest": output.digest,
            ])
        closed("exec-time-limit", "x3", "time-limit", by: system)
        closed("exec-stopped", "x4", "stopped", by: key)
        closed("exec-lost", "x5", "lost", status: .error)
        closed("exec-not-started", "x6", "not-started", status: .error)
        add(
            "exec-refused", .process, "Exec opened",
            ["act": "exec", "argv": ["reboot"], "id": "x7", "step": "opened"], status: .blocked,
            alice)
        add(
            "shell-opened", .process, "Shell opened",
            ["act": "shell", "cwd": "/workspace", "id": "s1", "step": "opened", "user": "agent"],
            alice)
        add(
            "shell-joined", .process, "Shell joined",
            ["act": "shell", "id": "s1", "step": "joined"], key)

        let list = body(
            "[{\"bytes\":3,\"digest\":\"sha384:\(digests(Data("ok\n".utf8)).sha384)\",\"path\":\"a.txt\"},"
                + "{\"bytes\":0,\"excluded\":true,\"path\":\"secret.env\"}]")
        add(
            "file-upload", .file, "File moved in",
            [
                "act": "move", "bytes": output.size, "digest": output.digest, "direction": "in",
                "files": 1, "path": "/workspace/a.txt", "via": "upload",
            ], alice)
        add(
            "file-clone", .file, "Files moved in",
            [
                "act": "move", "bytes": 3, "direction": "in", "files": 2,
                "fromGuest": ["bytes", "files", "list"], "path": "/workspace/src", "via": "clone",
            ], blobs: ["list": list.blob], alice)
        add(
            "file-clone-without-a-list", .file, "Files moved in",
            [
                "act": "move", "bytes": 9_000_000, "direction": "in", "files": 10_001,
                "fromGuest": ["bytes", "files"], "listOmitted": "too-many",
                "path": "/workspace/big", "via": "clone",
            ], alice)
        add(
            "file-download-name-not-utf8", .file, "File moved out",
            [
                "act": "move", "bytes": output.size, "digest": output.digest, "direction": "out",
                "files": 1, "path_b64": .string(Data([0x61, 0xFF]).base64EncodedString()),
                "via": "download",
            ], key)
        add(
            "file-refused", .file, "File moved in",
            [
                "act": "move", "bytes": 0, "direction": "in", "files": 1, "path": "/etc/passwd",
                "reason": "outside the workspace", "via": "upload",
            ], status: .blocked, alice)
        add(
            "control-mode", .system, "Control: mode",
            ["control": "mode", "note": "control", "value": "plan"], key)
        add(
            "control-signal", .system, "Control: signal",
            ["control": "signal", "id": "main", "note": "control", "value": "SIGINT"], alice)
        add(
            "control-extend-refused", .system, "Control: extend",
            ["control": "extend", "note": "control", "value": "60"], status: .blocked, alice)
        closed("shell-run-ended", "s1", "run-ended", act: "shell", by: alice)
        closed("main-run-ended", "main", "run-ended", by: alice)
        add(
            "file-result", .file, "File moved out",
            [
                "act": "move", "bytes": output.size, "digest": output.digest, "direction": "out",
                "files": 1, "path": "/workspace/result.txt", "via": "result",
            ], system)
        add(
            "end", .lifecycle, "Run ended", ["marker": "end", "state": "completed"], alice)
        return (all, known)
    }

    /// The export files of the runs, and `records.json` with every record and its input.
    func recordGroup() async throws -> VectorGroup {
        var group = VectorGroup("records")
        var lines: [JSONValue] = []
        func export(
            _ name: String, _ what: String, _ made: [Data], losses: [String: Int] = [:]
        ) throws {
            group.add(
                name, what, try log(made).file(),
                .init(losses: losses, sealed: Int64(made.count), records: made.count))
        }

        let writes = try Self.daemonWrites()
        let store = try VectorStore()
        do {
            let made = try await store.append(writes.map(\.event))
            lines += try Self.lines(writes, made, file: "daemon", store: true) {
                try store.blobs.get(hash: $0)
            }
            try export(
                "daemon", "Every kind the daemon writes, and every record that did not fit", made,
                losses: ["row": 1])
        } catch {
            await store.remove()
            throw error
        }
        await store.remove()

        // With no blob store the attributes are lost, and the record says so. The daemon has a
        // store whenever it has a database file, so the two steps are taken here by hand.
        let start = Self.marker(1, "start", at: Self.t0)
        let lost = Self.event(
            2, at: Self.t0 + Self.second, kind: .net, source: .hostGateway, summary: "No store",
            attrs: ["text": .string(String(repeating: "x", count: 33_000))])
        let end = Self.marker(3, "end", at: Self.t0 + 2 * Self.second)
        var omitted = CanonicalEvent.Overflow()
        omitted.attrsOmitted = true
        var previous: String?
        let bare = try [start, lost, end].map { event in
            let bytes = try CanonicalEvent.bytes(
                of: event, deviceId: Self.device, eventId: Self.eventId(event.id),
                prevHash: previous, blobDigests: [:],
                overflow: event.id == 2 ? omitted : CanonicalEvent.Overflow())
            previous = CanonicalEvent.hash(bytes)
            return bytes
        }
        lines += try Self.lines(
            [
                Write(name: "no-store-start", event: start),
                Write(name: "no-store", event: lost, moved: ["attrs_omitted"]),
                Write(name: "no-store-end", event: end),
            ], bare, file: "no-store", store: false
        ) { throw NotThere(text: $0) }
        try export("no-store", "A record too large with no blob store open", bare)

        let blobs = Self.blobWrites()
        let withBlobs = try Self.chain(
            blobs.writes.map(\.event), digests: blobs.digests, faults: blobs.faults)
        lines += try Self.lines(
            blobs.writes, withBlobs, file: "blob-forms", store: true, digests: blobs.digests,
            faults: blobs.faults
        ) { throw NotThere(text: $0) }
        try export("blob-forms", "Each form of an entry of blobs", withBlobs)

        let command = try Self.commandRun()
        let run = try Self.chain(command.writes.map(\.event), digests: command.digests)
        lines += try Self.lines(
            command.writes, run, file: "command-run", store: true, digests: command.digests
        ) { throw NotThere(text: $0) }
        try export(
            "command-run",
            "A run of a program that is no coding agent, with one record of each row of section 7",
            run)

        group.files["records/records.json"] = try VectorJSON.file([
            "records": .array(lines),
            // Nothing in Swift takes these two decisions. They stand here for the first writer
            // that has them.
            "refused": [
                [
                    "name": "opened-that-cannot-be-stored",
                    "what":
                        "The attributes of an opened record have to move to a blob and no store takes them: the start is refused, no record with attrs_omitted is written",
                    "argv_bytes": 33_000, "store_open": false,
                ],
                [
                    "name": "argv-that-is-not-utf-8",
                    "what": "The second argument is the byte FF: the call is refused",
                    "argv_hex": ["7368", "ff"], "store_open": true,
                ],
            ],
        ])
        return group
    }
}
