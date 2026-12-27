import AviaryKit
import CryptoKit
import Foundation

/// The export file of a run and the verifier's report (L5-B,
/// LR32 b). JSON Lines: a header, the records as stored, the public keys, the run's seals and the
/// installation log entries that concern the run.
enum LogExportFile {
    static let schema = "aviary-export/v1"
    static let keySchema = "aviary-key/v1"
    static let sealSchema = "aviary-seal/v1"
    static let installSchema = "aviary-install/v1"

    /// What a file holds, as the verifier reads it.
    struct Contents {
        var input: LogVerifier.Input
        /// Each key id once, in the order of the file.
        var keyIds: [String]
        var deviceId: String
        /// What the header says; shown, never trusted.
        var liveAtExport: Bool
        /// The other claims of the header, as lines to print. Shown, never trusted.
        var claims: [String]
    }

    enum Failure: Error, Equatable {
        case notAnExport(String)
    }

    // MARK: Writing

    /// The verifier's input from the daemon's reply.
    static func input(
        from reply: ExportRunReply, policy: SealPolicy, complete: Bool = true
    ) -> LogVerifier.Input {
        LogVerifier.Input(
            runId: reply.runId,
            records: reply.records.map {
                LogVerifier.Record(bytes: $0.bytes, hash: $0.hash, columns: $0.columns)
            },
            seals: reply.seals,
            installLog: reply.installLog.map {
                LogVerifier.InstallEntry(
                    id: $0.id, kind: $0.kind, runId: $0.runId, ts: $0.ts, body: $0.body,
                    hash: $0.hash, prevHash: $0.prevHash)
            },
            installLogComplete: complete, keys: reply.keys.trustedKeys(), live: reply.live,
            now: reply.now, existingRuns: Set(reply.existingRuns), policy: policy,
            deviceId: reply.deviceId.isEmpty ? nil : reply.deviceId)
    }

    /// The file's lines (without line breaks). Throws when a record has no stored bytes: a run
    /// made by an older version has none, and has nothing to export.
    static func lines(
        reply: ExportRunReply, verification: LogVerification, verifiedAt: Date,
        placeholders: Bool = false
    ) throws -> [Data] {
        var records: [Data] = []
        var damaged: [Int] = []
        // A run with no stored bytes at all was made before the local log: nothing to write.
        if reply.records.allSatisfy({ $0.bytes == nil }) && !reply.records.isEmpty {
            throw Failure.notAnExport("the run has records made before the local log")
        }
        for record in reply.records {
            // The bytes as they are, damaged or not: a file that repairs a record hides a fault.
            if let bytes = record.bytes, !bytes.contains(0x0A), !bytes.isEmpty {
                records.append(bytes)
                continue
            }
            // A chained run that lost a record's bytes, or a record with a line feed in it, which
            // one line cannot carry: under --force the file marks the place, so the damage
            // travels with the evidence. The verifier finds it as a fault.
            guard placeholders else {
                let why =
                    record.bytes?.isEmpty == false ? "holds a line feed" : "has no stored bytes"
                throw Failure.notAnExport(
                    "record \(record.columns.id) \(why); --force writes a marker")
            }
            damaged.append(record.columns.id)
            let marker: [String: Any] = [
                "schema": "aviary-missing/v1", "seq": record.columns.id,
            ]
            records.append(
                (try? JSONSerialization.data(
                    withJSONObject: marker, options: [.sortedKeys, .withoutEscapingSlashes]))
                    ?? Data("{}".utf8))
        }
        var header: [String: Any] = [
            "schema": schema, "device_id": reply.deviceId, "run_id": reply.runId,
            "records": records.count, "live": reply.live,
            "verified_at": ISO8601DateFormatter().string(from: verifiedAt),
            "key_ids": reply.keys.trustedKeys().map(\.keyId),
        ]
        if !damaged.isEmpty { header["damaged_records"] = damaged }
        if reply.live {
            header["warning"] = "the run was live at export; the records end where it was then"
        }
        if !verification.faults.isEmpty {
            header["faults"] = verification.faults.map { fault -> [String: Any] in
                var item: [String: Any] = ["kind": fault.kind.rawValue, "detail": fault.detail]
                if let seq = fault.seq { item["seq"] = seq }
                if let id = fault.installId { item["install_id"] = id }
                return item
            }
        }
        var out = [json(header)]
        out += records
        for key in reply.keys.keys {
            out.append(
                json([
                    "schema": keySchema, "alg": key.alg, "key_id": key.keyId,
                    "public_key": key.publicKey,
                ]))
        }
        // The run's own entries, and the chain from its first one to the first install
        // seal at or after its last one, with that seal; so the lines are signed as far as the
        // seal reaches.
        let mine = reply.installLog.filter { $0.runId == reply.runId }.map(\.id)
        var range: ClosedRange<Int>?
        var cover: Int?
        if let first = mine.min(), let last = mine.max() {
            let sealed = reply.seals.compactMap { seal -> Int? in
                guard case .object(let members)? = try? CanonicalJSON.parseStrict(seal),
                    members["scope"] == .string(SealScope.install.rawValue),
                    case .number(let seq)? = members["seq"], Int(seq) >= last
                else { return nil }
                return Int(seq)
            }
            if let end = sealed.min() {
                cover = end
                // Not a set of all numbers: a false seal may name any `seq` up to 2^53.
                range = first...end
            }
        }
        for seal in reply.seals {
            guard case .object(let members)? = try? CanonicalJSON.parseStrict(seal),
                case .string(let scope)? = members["scope"]
            else { continue }
            if scope == SealScope.install.rawValue {
                guard case .number(let seq)? = members["seq"], Int(seq) == cover else { continue }
            }
            out.append(json(["schema": sealSchema, "bytes": seal.base64EncodedString()]))
        }
        for entry in reply.installLog
        where range?.contains(entry.id) ?? (entry.runId == reply.runId) {
            var item: [String: Any] = [
                "schema": installSchema, "id": entry.id, "kind": entry.kind, "ts": entry.ts,
                "body": entry.body.base64EncodedString(), "hash": entry.hash,
                "prev_hash": entry.prevHash,
            ]
            if let runId = entry.runId { item["run_id"] = runId }
            out.append(json(item))
        }
        return out
    }

    /// The bytes of the file: every line ends with a line feed.
    static func file(_ lines: [Data]) -> Data {
        var out = Data()
        for line in lines {
            out += line
            out.append(0x0A)
        }
        return out
    }

    /// `sha384:<hex>` of the file's bytes.
    static func sha384(_ data: Data) -> String {
        "sha384:" + SHA384.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func json(_ object: [String: Any]) -> Data {
        (try? JSONSerialization.data(
            withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]))
            ?? Data("{}".utf8)
    }

    // MARK: Reading

    /// The longest line that is no record, in bytes (record contract, section 10).
    static let maxLineBytes = 16 * 1024 * 1024

    /// Reads an export file as bytes: a line ends at `0x0A` and nowhere else, a carriage return
    /// belongs to its line, and nothing is repaired. Empty lines are passed over, and the last
    /// line may lack its end. The keys in the file are its own claim; the person compares their
    /// ids with `aviary log keys`.
    static func read(_ data: Data, policy: SealPolicy) throws(Failure) -> Contents {
        let rows = data.split(separator: 0x0A, omittingEmptySubsequences: true)
        guard let first = rows.first, let header = object(first),
            header["schema"] == .string(schema),
            let runId = text(header["run_id"]), let deviceId = text(header["device_id"]),
            let count = whole(header["records"]).flatMap({ Int(exactly: $0) }), count >= 0
        else { throw .notAnExport("the first line is not an export header") }
        guard rows.count - 1 >= count else {
            throw .notAnExport("the header counts \(count) records and the file has fewer")
        }
        let records = rows.dropFirst().prefix(count).map {
            LogVerifier.Record(bytes: Data($0), hash: CanonicalEvent.hash(Data($0)))
        }
        var keys: [LogKey] = []
        var seals: [Data] = []
        var entries: [LogVerifier.InstallEntry] = []
        for line in rows.dropFirst(count + 1) {
            guard let item = object(line), let kind = text(item["schema"]) else {
                throw .notAnExport("a line after the records is not an export entry")
            }
            switch kind {
            case keySchema:
                guard let alg = text(item["alg"]), let id = text(item["key_id"]),
                    let key = text(item["public_key"]), base64(item["public_key"]) != nil
                else { throw .notAnExport("a key line is incomplete") }
                keys.append(LogKey(alg: alg, keyId: id, publicKey: key))
            case sealSchema:
                guard let bytes = base64(item["bytes"]) else {
                    throw .notAnExport("a seal line is incomplete")
                }
                seals.append(bytes)
            case installSchema:
                guard let id = whole(item["id"]).flatMap({ Int(exactly: $0) }),
                    let entryKind = text(item["kind"]), let ts = whole(item["ts"]),
                    let body = base64(item["body"]), let hash = text(item["hash"]),
                    let prev = text(item["prev_hash"]),
                    item["run_id"] == nil || text(item["run_id"]) != nil
                else { throw .notAnExport("an installation log line is incomplete") }
                entries.append(
                    LogVerifier.InstallEntry(
                        id: id, kind: entryKind, runId: text(item["run_id"]), ts: ts,
                        body: body, hash: hash, prevHash: prev))
            default:
                throw .notAnExport("an unknown line: \(ShownText.quoted(kind))")
            }
        }
        // The file names its own keys; a key whose id is not its bytes' is left out.
        let trusted = LogKeysReply(keys: keys).trustedKeys()
        let input = LogVerifier.Input(
            runId: runId, records: Array(records), seals: seals, installLog: entries,
            installLogComplete: false, keys: trusted, live: false, now: nil, existingRuns: nil,
            policy: policy, deviceId: deviceId)
        return Contents(
            input: input, keyIds: once(trusted.map(\.keyId)), deviceId: deviceId,
            liveAtExport: header["live"] == .bool(true), claims: claims(header))
    }

    private static func once(_ ids: [String]) -> [String] {
        var seen = Set<String>()
        return ids.filter { seen.insert($0).inserted }
    }

    private static func claims(_ header: [String: JSONValue]) -> [String] {
        var out: [String] = []
        for name in ["verified_at", "warning"] {
            if let said = text(header[name]) {
                out.append("  the header says: \(name) \(ShownText.quoted(said))")
            }
        }
        for name in ["faults", "damaged_records"] {
            if case .array(let list)? = header[name] {
                out.append("  the header says: \(name), \(list.count) in the list")
            }
        }
        return out
    }

    /// One line that is no record, under the strict rules (record contract, section 2).
    private static func object(_ line: Data) -> [String: JSONValue]? {
        guard line.count <= maxLineBytes,
            case .object(let members)? = try? CanonicalJSON.parseStrict(Data(line))
        else { return nil }
        return members
    }

    private static func text(_ value: JSONValue?) -> String? {
        if case .string(let text)? = value { return text }
        return nil
    }

    private static func whole(_ value: JSONValue?) -> Int64? {
        if case .number(let number)? = value { return Int64(exactly: number) }
        return nil
    }

    /// The bytes of a base64 text that is the one text for them. A lenient reader takes several.
    private static func base64(_ value: JSONValue?) -> Data? {
        guard let text = text(value), let bytes = Data(base64Encoded: text),
            bytes.base64EncodedString() == text
        else { return nil }
        return bytes
    }

    // MARK: Report

    /// The most entries of a list whose length somebody else chose.
    static let shownEntries = 20

    /// `items`, or the first of them and a count of the rest.
    static func cut(_ items: [String], rest: (Int) -> String) -> [String] {
        let more = items.count - shownEntries
        return more > 0 ? items.prefix(shownEntries) + [rest(more)] : items
    }

    static func recordCount(_ count: Int) -> String { count == 1 ? "1 record" : "\(count) records" }

    /// The list of the keys of a file. The ones that signed come first: anybody can write more
    /// keys into a file, and they must not push away the ones that matter.
    static func keyLines(_ ids: [String], signedBy: Set<String>) -> [String] {
        guard !ids.isEmpty else { return ["  none"] }
        let signed = ids.filter(signedBy.contains).map { "  \($0) (signed a valid seal)" }
        let others = ids.filter { !signedBy.contains($0) }.map {
            "  \($0) (signed no valid seal)"
        }
        return cut(signed + others) { "  and \($0) more keys" }
    }

    /// The lines that report one verification, for the person. The verdict is the last line, so
    /// nothing that the log holds can push it away or stand after it. `notes` go before it.
    static func report(
        runId: String, _ result: LogVerification, okText: String = "ok", notes: [String] = []
    ) -> [String] {
        let shown = ShownText.quoted(runId)
        // A deleted run is never `ok`: nobody can say any more what was in it.
        let passed: String
        if result.deletionUnproven {
            // Nothing sealed says that it was deleted, so not even the word stands here.
            let rest = okText.hasPrefix("ok, ") ? String(okText.dropFirst(4)) : okText
            passed = "deleted, not proven" + (rest == "ok" ? "" : " (\(rest))")
        } else {
            passed = result.deleted ? "deleted, its records are gone (\(okText))" : okText
        }
        var out = ["Run \(shown)"]
        // The contract writes an id in capitals; `RunID` reads small letters too.
        let id = runId.dropFirst(RunIDPrefix.prefix.count)
        if RunID(rawValue: runId) == nil || id != id.uppercased() {
            out.append("  note: this is not the id of a run")
        }
        out.append(
            "  \(recordCount(result.records)), sealed through "
                + (result.sealedThrough.map { "record \($0)" } ?? "no record"))
        for fault in result.faults { out.append("  fault: " + describe(fault)) }
        for warning in result.warnings { out.append("  warning: " + describe(warning)) }
        let losses = result.lossCounts.sorted { $0.key < $1.key }
        out += cut(losses.map { "  loss: \(ShownText.quoted($0.key)) x \($0.value)" }) {
            "  loss: and \($0) more kinds"
        }
        if result.legacy { out.append("  note: the run was made before the local log (legacy)") }
        if result.failClosedOff {
            out.append("  note: the log was set to fail open (failClosed: false)")
        }
        if let note = restoreNote(result) { out.append(note) }
        return out + notes + ["Run \(shown): " + (result.passed ? passed : "FAILED")]
    }

    /// The log goes on from an older state.
    static func restoreNote(_ result: LogVerification) -> String? {
        result.restores.last.map {
            "  note: a person accepted an older log after a restore (installation entry \($0)). "
                + "Records before that are lost, and older copies of this log may disagree"
        }
    }

    static func describe(_ fault: LogFault) -> String {
        var text = fault.kind.rawValue
        if let seq = fault.seq { text += " at record \(seq)" }
        if let id = fault.installId { text += " at installation entry \(id)" }
        text += ": " + SafeText.clean(fault.detail, keepNewlines: false)
        if fault.count > 1 { text += " (\(fault.count) times)" }
        return text
    }
}
