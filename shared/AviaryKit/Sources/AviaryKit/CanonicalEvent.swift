import CryptoKit
import Foundation

/// The canonical record of an event: the
/// exact bytes that are stored and hashed.
///
/// Keys, snake case: `schema`, `device_id`, `run_id`, `seq`, `event_id`, `ts`, `end_ts`, `kind`,
/// `origin` (the event's source), `trust`, `outcome` (its status), `parent_seq`, `tool_use_id`,
/// `summary`, `attrs`, `blobs`, `actor`. An absent value is left out, and so is a `null` inside `attrs`
/// with its key. `blobs` maps each name to `{"sha256": hex, "sha384": hex}`. When `attrs` was
/// moved to a blob, the record has `attrs_blob` with both digests and no `attrs`.
public enum CanonicalEvent {
    public static let schema = "aviary-event/v1"

    /// A record is at most 32 KB.
    public static let maxBytes = 32 * 1024

    public enum Failure: Error, Equatable, Sendable {
        /// The record is longer than `maxBytes`: `attrs` must move to a blob.
        case tooLarge(bytes: Int)
        /// A value beyond 2^53 or not finite, at this path.
        case number(path: String)
        /// A `null` inside an array (inside an object it is left out).
        case nullInArray(path: String)
        /// `blobs` is not a map of names to SHA-256 hex strings.
        case badBlobs
        /// No SHA-384 digest is known for this blob.
        case missingDigest(String)
        /// An actor on an event that the host did not observe: only a host record has one.
        case actorNotFromHost
    }

    /// How a record that does not fit the strict rules or the size limit is made. Each
    /// step moves a field out of the record; none refuses the event.
    public struct Overflow: Sendable, Equatable {
        /// `attrs` moved to a blob: both digests of its bytes. `attrsForm` is `"raw"` when the
        /// bytes are the attributes as JSON text that broke the strict rules, and nil when they
        /// are the strict canonical bytes (a record that was only too large).
        public var attrsBlob: BlobPair?
        public var attrsForm: String?
        /// `blobs` moved to a blob (its canonical map of names to digests).
        public var blobsBlob: BlobPair?
        /// `summary` and `tool_use_id` cut, with `summary_cut` and `tool_use_id_cut`.
        public var cut = false
        /// `attrs` could not be stored in a blob either: the record says so (`attrs_omitted`).
        public var attrsOmitted = false

        public init() {}
    }

    public struct BlobPair: Sendable, Equatable {
        public var sha256: String
        public var sha384: String

        public init(sha256: String, sha384: String) {
            self.sha256 = sha256
            self.sha384 = sha384
        }
    }

    public static let cutSummaryScalars = 64
    public static let cutToolUseIdScalars = 128

    /// The canonical bytes of `event`. `blobDigests` is keyed by the SHA-256 hex of each blob the
    /// event names; an empty SHA-384 means none is known, and `blobFaults` may say why (the entry
    /// then carries `fault`). `prevHash` is the hash of the run's previous record and is part of
    /// the record, so each hash covers its link; it is nil for the first event.
    public static func bytes(
        of event: Event, deviceId: String, eventId: String, prevHash: String? = nil,
        blobDigests: [String: (sha256: String, sha384: String)],
        blobFaults: [String: String] = [:], overflow: Overflow = Overflow()
    ) throws -> Data {
        var summary = event.summary
        var toolUseId = event.toolUseId
        var record: [String: JSONValue] = [
            "schema": .string(schema), "device_id": .string(deviceId),
            "run_id": .string(event.runId.rawValue), "seq": try whole(event.id, "$.seq"),
            "event_id": .string(eventId), "ts": try whole(event.ts, "$.ts"),
            "kind": .string(event.kind.rawValue), "origin": .string(event.source.rawValue),
            "trust": .string(event.trust.rawValue), "outcome": .string(event.status.rawValue),
        ]
        if overflow.cut {
            if summary.unicodeScalars.count > cutSummaryScalars {
                summary = String(
                    String.UnicodeScalarView(summary.unicodeScalars.prefix(cutSummaryScalars)))
                record["summary_cut"] = .bool(true)
            }
            if let text = toolUseId, text.unicodeScalars.count > cutToolUseIdScalars {
                toolUseId = String(
                    String.UnicodeScalarView(text.unicodeScalars.prefix(cutToolUseIdScalars)))
                record["tool_use_id_cut"] = .bool(true)
            }
        }
        record["summary"] = .string(summary)
        if let actor = event.actor {
            guard event.trust == .host else { throw Failure.actorNotFromHost }
            record["actor"] = actor.json
        }
        if let prevHash { record["prev_hash"] = .string(prevHash) }
        if let endTs = event.endTs { record["end_ts"] = try whole(endTs, "$.end_ts") }
        if let parent = event.parentId { record["parent_seq"] = try whole(parent, "$.parent_seq") }
        if let toolUseId { record["tool_use_id"] = .string(toolUseId) }
        if let moved = overflow.attrsBlob {
            record["attrs_blob"] = .object([
                "sha256": .string(moved.sha256), "sha384": .string(moved.sha384),
            ])
            if let form = overflow.attrsForm { record["attrs_form"] = .string(form) }
        } else if overflow.attrsOmitted {
            record["attrs_omitted"] = .bool(true)
        } else if let attrs = event.attrs, let value = try convert(attrs, path: "$.attrs") {
            record["attrs"] = value
        }
        if let moved = overflow.blobsBlob {
            record["blobs_blob"] = .object([
                "sha256": .string(moved.sha256), "sha384": .string(moved.sha384),
            ])
        } else if let blobs = event.blobs {
            record["blobs"] = try blobMap(blobs, digests: blobDigests, faults: blobFaults)
        }
        let bytes: Data
        do {
            bytes = try CanonicalJSON.encodeStrict(.object(record))
        } catch let violation as CanonicalJSON.StrictViolation {
            throw Failure.number(path: String(describing: violation))
        }
        guard bytes.count <= maxBytes else { throw Failure.tooLarge(bytes: bytes.count) }
        return bytes
    }

    /// The canonical bytes of the `blobs` map of an event, as `blobs` holds it in a record. Used
    /// when `blobs` moves to a blob.
    public static func blobsBytes(
        of blobs: RecordJSON, blobDigests: [String: (sha256: String, sha384: String)],
        blobFaults: [String: String] = [:]
    ) throws -> Data {
        try CanonicalJSON.encodeStrict(
            try blobMap(blobs, digests: blobDigests, faults: blobFaults))
    }

    /// The attributes as plain JSON text, for the blob of a record whose `attrs` break the strict
    /// rules (`attrs_form` = `raw`). Integers keep every digit. Nil when the text cannot be made.
    public static func rawAttrsBytes(of attrs: RecordJSON) -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try? encoder.encode(attrs)
    }

    /// The name of the first field of `event` that the canonical `bytes` do not say the same of,
    /// or nil when they agree. This compares parsed values; it never serialises again.
    /// A field the record moved or cut (`attrs_blob`, `blobs_blob`, `summary_cut`) is compared as
    /// far as the record carries it. Texts are compared by their bytes. An actor has no column,
    /// so it is compared only when the event names one.
    public static func mismatch(of event: Event, in bytes: Data) -> String? {
        guard let r = members(of: bytes) else { return "record" }
        func int(_ v: Int64) -> JSONValue? { JSONValue(exactly: v) }
        if r["seq"] != int(Int64(event.id)) { return "seq" }
        if !CanonicalJSON.identical(r["run_id"], .string(event.runId.rawValue)) { return "run_id" }
        if r["ts"] != int(event.ts) { return "ts" }
        if r["end_ts"] != event.endTs.flatMap({ int($0) }) { return "end_ts" }
        if r["kind"] != .string(event.kind.rawValue) { return "kind" }
        if r["origin"] != .string(event.source.rawValue) { return "origin" }
        if r["trust"] != .string(event.trust.rawValue) { return "trust" }
        if r["outcome"] != .string(event.status.rawValue) { return "outcome" }
        if r["parent_seq"] != event.parentId.flatMap({ int(Int64($0)) }) { return "parent_seq" }
        if !cutEqual(r["tool_use_id"], event.toolUseId, cut: r["tool_use_id_cut"] == .bool(true)) {
            return "tool_use_id"
        }
        if !cutEqual(r["summary"], event.summary, cut: r["summary_cut"] == .bool(true)) {
            return "summary"
        }
        if r["attrs_blob"] == nil && r["attrs_omitted"] == nil {
            let expected = event.attrs.flatMap { try? convert($0, path: "$.attrs") }
            if !CanonicalJSON.identical(r["attrs"], expected) { return "attrs" }
        }
        if r["blobs_blob"] == nil && !blobsAgree(r["blobs"], event.blobs) { return "blobs" }
        if let actor = event.actor, !CanonicalJSON.identical(r["actor"], actor.json) {
            return "actor"
        }
        return nil
    }

    /// The members of a stored record, or nil when a reader must refuse it: it is longer than a
    /// record may be, it holds a line feed (a file of records has one record a line), or it is
    /// not one strict JSON object (record contract, sections 2 and 10). The daemon's own check
    /// and the verifier both read a record through here.
    public static func members(of bytes: Data) -> [String: JSONValue]? {
        guard bytes.count <= maxBytes, !bytes.contains(0x0A),
            case .object(let members)? = try? CanonicalJSON.parseStrict(bytes)
        else { return nil }
        return members
    }

    /// The cut is made between two Unicode scalars, which can be inside one Swift character, so
    /// the bytes are compared and not the characters.
    private static func cutEqual(_ record: JSONValue?, _ column: String?, cut: Bool) -> Bool {
        guard let column else { return record == nil }
        guard case .string(let text)? = record else { return false }
        return cut
            ? column.utf8.starts(with: text.utf8) : column.utf8.elementsEqual(text.utf8)
    }

    /// The record's `blobs` names the same blobs as the column: the same names, and for each the
    /// `sha256` (or, for a name that is no digest, the `name`) of the column's value.
    private static func blobsAgree(_ record: JSONValue?, _ column: RecordJSON?) -> Bool {
        guard let column else { return record == nil }
        guard case .object(let wanted) = column, case .object(let have)? = record,
            Set(wanted.keys) == Set(have.keys)
        else { return false }
        for (name, value) in wanted {
            guard case .string(let text) = value, case .object(let entry)? = have[name] else {
                return false
            }
            if !CanonicalJSON.identical(entry["sha256"], .string(text))
                && !CanonicalJSON.identical(entry["name"], .string(text))
            {
                return false
            }
        }
        return true
    }

    /// The strict canonical bytes of `attrs` (nulls left out), which is what is stored in the
    /// blob when `attrs` moves out of a record that is over 32 KB.
    public static func attrsBytes(of attrs: RecordJSON) throws -> Data {
        guard let value = try convert(attrs, path: "$.attrs") else { return Data("{}".utf8) }
        do {
            return try CanonicalJSON.encodeStrict(value)
        } catch let violation as CanonicalJSON.StrictViolation {
            throw Failure.number(path: String(describing: violation))
        }
    }

    /// `sha384:` and the lower-case hex of SHA-384 of `0x00 || bytes`.
    public static func hash(_ bytes: Data) -> String {
        var input = Data([0x00])
        input.append(bytes)
        return "sha384:" + SHA384.hash(data: input).map { String(format: "%02x", $0) }.joined()
    }

    private static func whole(_ value: some BinaryInteger, _ path: String) throws -> JSONValue {
        guard let number = JSONValue(exactly: value),
            abs(Double(value)) <= CanonicalJSON.maxStrictInteger
        else { throw Failure.number(path: path) }
        return number
    }

    /// `nil` for a `null` (the caller leaves the key out).
    private static func convert(_ value: RecordJSON, path: String) throws -> JSONValue? {
        switch value {
        case .null: return nil
        case .bool(let flag): return .bool(flag)
        case .int(let number): return try whole(number, path)
        case .double(let number):
            guard number.isFinite else { throw Failure.number(path: path) }
            if number == number.rounded(), abs(number) > CanonicalJSON.maxStrictInteger {
                throw Failure.number(path: path)
            }
            return .number(number)
        case .string(let text): return .string(text)
        case .array(let elements):
            var out: [JSONValue] = []
            for (index, element) in elements.enumerated() {
                guard let item = try convert(element, path: "\(path)[\(index)]") else {
                    throw Failure.nullInArray(path: "\(path)[\(index)]")
                }
                out.append(item)
            }
            return .array(out)
        case .object(let members):
            var out: [String: JSONValue] = [:]
            for (name, member) in members {
                if let item = try convert(member, path: "\(path).\(name)") { out[name] = item }
            }
            return .object(out)
        }
    }

    private static func blobMap(
        _ blobs: RecordJSON, digests: [String: (sha256: String, sha384: String)],
        faults: [String: String]
    ) throws -> JSONValue {
        guard case .object(let members) = blobs else { throw Failure.badBlobs }
        var out: [String: JSONValue] = [:]
        for (name, member) in members {
            guard case .string(let value) = member else { throw Failure.badBlobs }
            // A value that is not a SHA-256 is kept under `name`, not under `sha256`.
            guard value.utf8.count == 64,
                value.utf8.allSatisfy({ ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) })
            else {
                out[name] = .object(["name": .string(value), "fault": .string("not-a-digest")])
                continue
            }
            var entry: [String: JSONValue] = ["sha256": .string(value)]
            if let pair = digests[value], !pair.sha384.isEmpty {
                entry["sha384"] = .string(pair.sha384)
            } else {
                entry["fault"] = .string(faults[value] ?? "no-digest")
            }
            out[name] = .object(entry)
        }
        return .object(out)
    }
}
