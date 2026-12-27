import Foundation

@testable import AviaryKit
@testable import aviary

/// The answer a verifier must give for a vector (record contract, section 16). It is written by
/// hand in the generator, from the contract, and never taken from what the code answered.
struct VectorVerdict: Equatable {
    struct Fault: Equatable {
        var kind: LogFaultKind
        var seq: Int64?
        var entry: Int?
        var count = 1

        init(_ kind: LogFaultKind, _ seq: Int64? = nil, entry: Int? = nil, count: Int = 1) {
            self.kind = kind
            self.seq = seq
            self.entry = entry
            self.count = count
        }

        init(_ fault: LogFault) {
            self.init(fault.kind, fault.seq, entry: fault.installId, count: fault.count)
        }

        init?(_ json: JSONValue) {
            guard let m = json.members, let name = m["kind"]?.text,
                let kind = LogFaultKind(rawValue: name), let count = m["count"]?.whole
            else { return nil }
            self.init(
                kind, m["seq"]?.whole, entry: m["install_id"]?.whole.map { Int($0) },
                count: Int(count))
        }

        var json: JSONValue {
            var m: [String: JSONValue] = [
                "kind": .string(kind.rawValue), "count": .number(Double(count)),
            ]
            if let seq { m["seq"] = .number(Double(seq)) }
            if let entry { m["install_id"] = .number(Double(entry)) }
            return .object(m)
        }
    }

    var faults: [Fault] = []
    var warnings: [Fault] = []
    var losses: [String: Int] = [:]
    var sealedThrough: Int64?
    var records: Int
    var deleted = false
    var failClosedOff = false
    var legacy = false

    /// The answer of the product.
    init(_ result: LogVerification) {
        faults = result.faults.map { Fault($0) }
        warnings = result.warnings.map { Fault($0) }
        losses = result.lossCounts
        sealedThrough = result.sealedThrough
        records = result.records
        deleted = result.deleted
        failClosedOff = result.failClosedOff
        legacy = result.legacy
    }

    init(
        _ faults: [Fault] = [], warnings: [Fault] = [], losses: [String: Int] = [:],
        sealed: Int64?, records: Int, deleted: Bool = false, failClosedOff: Bool = false,
        legacy: Bool = false
    ) {
        self.faults = faults
        self.warnings = warnings
        self.losses = losses
        sealedThrough = sealed
        self.records = records
        self.deleted = deleted
        self.failClosedOff = failClosedOff
        self.legacy = legacy
    }

    init?(_ m: [String: JSONValue]) {
        guard let faults = m["faults"]?.elements, let warnings = m["warnings"]?.elements,
            let losses = m["losses"]?.members, let records = m["records"]?.whole
        else { return nil }
        self.init(
            faults.compactMap(Fault.init), warnings: warnings.compactMap(Fault.init),
            losses: losses.compactMapValues { $0.whole.map { Int($0) } },
            sealed: m["sealed_through"]?.whole, records: Int(records),
            deleted: m["deleted"] == .bool(true),
            failClosedOff: m["fail_closed_off"] == .bool(true), legacy: m["legacy"] == .bool(true))
        guard self.faults.count == faults.count, self.warnings.count == warnings.count else {
            return nil
        }
    }

    var json: [String: JSONValue] {
        var m: [String: JSONValue] = [
            "faults": .array(faults.map(\.json)), "warnings": .array(warnings.map(\.json)),
            "losses": .object(losses.mapValues { .number(Double($0)) }),
            "records": .number(Double(records)),
        ]
        if let sealedThrough { m["sealed_through"] = .number(Double(sealedThrough)) }
        if deleted { m["deleted"] = true }
        if failClosedOff { m["fail_closed_off"] = true }
        if legacy { m["legacy"] = true }
        return m
    }
}

/// One line of a `cases.json`: a file and the answer for it.
struct VectorCase: Equatable {
    /// What a reader shows for the actor of one record.
    struct Shown: Equatable {
        var seq: Int64
        var text: String
    }

    var name: String
    /// What was done to the log.
    var what: String
    /// Relative to the folder of the vectors.
    var file: String
    var policy = SealPolicy.hybrid
    /// Nil: the reader says that this is not an export file.
    var verdict: VectorVerdict?
    /// The ids of the keys a file brings along, where that is the point.
    var keyIds: [String]?
    var actors: [Shown] = []

    var json: JSONValue {
        var m: [String: JSONValue] = verdict?.json ?? ["not_an_export": true]
        m["name"] = .string(name)
        m["what"] = .string(what)
        m["file"] = .string(file)
        m["policy"] = .string(policy.rawValue)
        if let keyIds { m["key_ids"] = .array(keyIds.map { .string($0) }) }
        if !actors.isEmpty {
            m["actors"] = .array(
                actors.map { ["seq": .number(Double($0.seq)), "shown": .string($0.text)] })
        }
        return .object(m)
    }

    init(name: String, what: String, file: String) {
        self.name = name
        self.what = what
        self.file = file
    }

    init?(_ json: JSONValue) {
        guard let m = json.members, let name = m["name"]?.text, let what = m["what"]?.text,
            let file = m["file"]?.text, let policy = (m["policy"]?.text).flatMap(SealPolicy.init)
        else { return nil }
        self.init(name: name, what: what, file: file)
        self.policy = policy
        if m["not_an_export"] != .bool(true) {
            guard let verdict = VectorVerdict(m) else { return nil }
            self.verdict = verdict
        }
        keyIds = m["key_ids"]?.elements?.compactMap(\.text)
        actors = (m["actors"]?.elements ?? []).compactMap { item in
            guard let m = item.members, let seq = m["seq"]?.whole, let text = m["shown"]?.text
            else { return nil }
            return Shown(seq: seq, text: text)
        }
    }

    /// What the product answers for `data`, in the form of a case.
    func answered(_ data: Data) throws -> VectorCase {
        var answer = VectorCase(name: name, what: what, file: file)
        answer.policy = policy
        let input: LogVerifier.Input
        if file.hasSuffix(".jsonl") {
            do {
                let read = try LogExportFile.read(data, policy: policy)
                input = read.input
                if keyIds != nil { answer.keyIds = read.keyIds }
            } catch LogExportFile.Failure.notAnExport { return answer }
        } else {
            input = try StoreFile.read(data, policy: policy)
        }
        answer.verdict = VectorVerdict(LogVerifier.verify(input))
        for shown in actors {
            let record = input.records.lazy.compactMap { $0.bytes }
                .compactMap(CanonicalEvent.members(of:)).first { $0["seq"]?.whole == shown.seq }
            answer.actors.append(
                Shown(seq: shown.seq, text: EventActor.reading(of: record ?? [:]).text))
        }
        return answer
    }
}

/// The vectors that no export file can carry: what a verifier beside a database reads. The whole
/// installation log, a live run, the ids of the runs that exist.
enum StoreFile {
    static func write(_ input: LogVerifier.Input) -> JSONValue {
        func b64(_ data: Data) -> JSONValue { .string(data.base64EncodedString()) }
        var m: [String: JSONValue] = [
            "run_id": .string(input.runId), "device_id": .string(input.deviceId ?? ""),
            "live": .bool(input.live), "install_log_complete": .bool(input.installLogComplete),
            "records": .array(
                input.records.map {
                    var record: [String: JSONValue] = [:]
                    record["bytes"] = $0.bytes.map(b64)
                    record["hash"] = $0.hash.map { .string($0) }
                    // Beside bytes the link stands in them, and a case never says it twice.
                    if $0.bytes == nil {
                        record["prev_hash"] = ($0.columns?.prevHash).map { .string($0) }
                    }
                    return .object(record)
                }),
            "seals": .array(input.seals.map(b64)),
            "keys": .array(
                LogKeysReply(input.keys).keys.map {
                    [
                        "alg": .string($0.alg), "key_id": .string($0.keyId),
                        "public_key": .string($0.publicKey),
                    ]
                }),
            "install_log": .array(
                input.installLog.map { entry in
                    var m: [String: JSONValue] = [
                        "id": .number(Double(entry.id)), "kind": .string(entry.kind),
                        "ts": .number(Double(entry.ts)), "body": b64(entry.body),
                        "hash": .string(entry.hash), "prev_hash": .string(entry.prevHash),
                    ]
                    if let run = entry.runId { m["run_id"] = .string(run) }
                    return .object(m)
                }),
        ]
        if let now = input.now { m["now"] = .number(Double(now)) }
        if let runs = input.existingRuns {
            m["existing_runs"] = .array(runs.sorted().map { .string($0) })
        }
        return .object(m)
    }

    struct Unreadable: Error {}

    /// The columns of a record that has no bytes and still names the record before it.
    static func link(_ hash: String, of seq: Int, run: String) -> Event? {
        RunID(rawValue: run).map {
            Event(
                runId: $0, id: seq, ts: 0, kind: .system, source: .hostVM, trust: .host,
                summary: "", status: .ok, prevHash: hash)
        }
    }

    static func read(_ data: Data, policy: SealPolicy) throws -> LogVerifier.Input {
        func b64(_ value: JSONValue?) throws -> Data {
            guard let data = (value?.text).flatMap({ Data(base64Encoded: $0) }) else {
                throw Unreadable()
            }
            return data
        }
        func text(_ value: JSONValue?) throws -> String {
            guard let text = value?.text else { throw Unreadable() }
            return text
        }
        guard let m = try CanonicalJSON.parseStrict(data).members else { throw Unreadable() }
        let keys = try (m["keys"]?.elements ?? []).map {
            LogKey(
                alg: try text($0.members?["alg"]), keyId: try text($0.members?["key_id"]),
                publicKey: try text($0.members?["public_key"]))
        }
        let run = try text(m["run_id"])
        return LogVerifier.Input(
            runId: run,
            records: try (m["records"]?.elements ?? []).enumerated().map { index, value in
                guard let record = value.members else { throw Unreadable() }
                let bytes = try record["bytes"].map { try b64($0) }
                // A record with bytes always has its hash beside it.
                let hash =
                    bytes == nil
                    ? try record["hash"].map { try text($0) } : try text(record["hash"])
                let columns = try record["prev_hash"].flatMap {
                    link(try text($0), of: index + 1, run: run)
                }
                return LogVerifier.Record(bytes: bytes, hash: hash, columns: columns)
            },
            seals: try (m["seals"]?.elements ?? []).map(b64),
            installLog: try (m["install_log"]?.elements ?? []).map {
                guard let m = $0.members, let id = m["id"]?.whole, let ts = m["ts"]?.whole else {
                    throw Unreadable()
                }
                return LogVerifier.InstallEntry(
                    id: Int(id), kind: try text(m["kind"]), runId: m["run_id"]?.text, ts: ts,
                    body: try b64(m["body"]), hash: try text(m["hash"]),
                    prevHash: try text(m["prev_hash"]))
            },
            installLogComplete: m["install_log_complete"] == .bool(true),
            keys: LogKeysReply(keys: keys).trustedKeys(), live: m["live"] == .bool(true),
            now: m["now"]?.whole,
            existingRuns: (m["existing_runs"]?.elements).map { Set($0.compactMap(\.text)) },
            policy: policy, deviceId: try text(m["device_id"]))
    }
}

/// JSON with one element a line, so a change shows as a changed line. The strings are the
/// product's canonical ones.
enum VectorJSON {
    static func file(_ value: JSONValue) throws -> Data {
        Data((try text(value, depth: 0) + "\n").utf8)
    }

    /// Objects and arrays on the first two levels are broken into lines.
    private static func text(_ value: JSONValue, depth: Int) throws -> String {
        let pad = String(repeating: " ", count: depth + 1)
        let end = "\n" + String(repeating: " ", count: depth)
        switch value {
        case .object(let members) where depth < 1 && !members.isEmpty:
            let lines = try members.sorted { $0.key < $1.key }.map { name, member in
                try pad + CanonicalJSON.string(.string(name)) + ": "
                    + text(member, depth: depth + 1)
            }
            return "{\n" + lines.joined(separator: ",\n") + end + "}"
        case .array(let elements) where depth < 2 && !elements.isEmpty:
            let lines = try elements.map { try pad + CanonicalJSON.string($0) }
            return "[\n" + lines.joined(separator: ",\n") + end + "]"
        default: return try CanonicalJSON.string(value)
        }
    }
}

extension JSONValue {
    var members: [String: JSONValue]? {
        if case .object(let members) = self { return members }
        return nil
    }
    var elements: [JSONValue]? {
        if case .array(let elements) = self { return elements }
        return nil
    }
    var text: String? {
        if case .string(let text) = self { return text }
        return nil
    }
    var whole: Int64? {
        if case .number(let number) = self { return Int64(exactly: number) }
        return nil
    }
}

/// The files of one folder of vectors and their `cases.json`.
struct VectorGroup {
    let folder: String
    var files: [String: Data] = [:]
    var cases: [VectorCase] = []

    init(_ folder: String) { self.folder = folder }

    /// A file and its answer.
    mutating func add(
        _ name: String, _ what: String, _ data: Data, _ verdict: VectorVerdict?
    ) {
        let path = "\(folder)/\(name).jsonl"
        precondition(files[path] == nil, "two vectors have the name \(path)")
        files[path] = data
        again(name, what, file: path, verdict)
    }

    mutating func add(
        _ name: String, _ what: String, store: LogVerifier.Input, _ verdict: VectorVerdict
    ) throws {
        let path = "\(folder)/\(name).json"
        precondition(files[path] == nil, "two vectors have the name \(path)")
        files[path] = try VectorJSON.file(StoreFile.write(store))
        again(name, what, file: path, verdict)
    }

    /// Another answer for a file that is there: another policy, or another point to make.
    mutating func again(
        _ name: String, _ what: String, file: String, policy: SealPolicy = .hybrid,
        _ verdict: VectorVerdict?
    ) {
        precondition(!cases.contains { $0.name == name }, "two cases have the name \(name)")
        var made = VectorCase(name: name, what: what, file: file)
        made.policy = policy
        made.verdict = verdict
        cases.append(made)
    }

    /// The files with the list of the cases.
    func complete() throws -> [String: Data] {
        var all = files
        if !cases.isEmpty {
            all["\(folder)/cases.json"] = try VectorJSON.file(
                ["cases": .array(cases.map(\.json))])
        }
        return all
    }
}
