import AviaryKit
import Foundation

/// Projections of a run's canonical records: one JSON
/// line per record, as OpenTelemetry log records or as OCSF events. The canonical bytes stay the
/// format of record; a projection only reads them. Every row carries `device_id`, `run_id`, `seq`
/// and the record's `hash`. A field longer than 8 KB is cut, and the row lists its name in
/// `aviary.truncated` (never a silent cut).
enum ExportProjections {
    enum Format: String, CaseIterable {
        case otel
        case ocsf
    }

    enum Failure: Error, Equatable {
        /// The record at this index (from 0) is not a JSON object with an integer `seq`.
        case invalidRecord(index: Int)
    }

    /// A field is cut to at most this many UTF-8 bytes, on a character boundary.
    static let maxFieldBytes = 8 * 1024

    static let truncatedKey = "aviary.truncated"

    /// One JSON line (no trailing newline) for each record, in the order given. `records` are the
    /// canonical bytes of each event as stored; the hash is computed from them as stored.
    static func rows(
        records: [Data], format: Format, deviceId: String, runId: String
    ) throws -> [String] {
        try records.enumerated().map { index, bytes in
            guard !CanonicalJSON.isTooDeep(bytes),
                let parsed = try? JSONSerialization.jsonObject(with: bytes),
                let record = parsed as? [String: Any], let seq = record["seq"] as? Int
            else { throw Failure.invalidRecord(index: index) }
            var cutter = Cutter()
            var row: [String: Any]
            switch format {
            case .otel: row = otel(record, cutter: &cutter)
            case .ocsf: row = ocsf(record, cutter: &cutter)
            }
            row["device_id"] = deviceId
            row["run_id"] = runId
            row["seq"] = seq
            row["hash"] = CanonicalEvent.hash(bytes)
            if !cutter.names.isEmpty { row[truncatedKey] = cutter.names }
            return text(row)
        }
    }

    // MARK: OpenTelemetry

    private static func otel(_ record: [String: Any], cutter: inout Cutter) -> [String: Any] {
        let level = severity(record)
        var attributes = baseAttributes(record, cutter: &cutter)
        for (key, value) in flatAttributes(record, cutter: &cutter) { attributes[key] = value }
        var row: [String: Any] = [
            "timeUnixNano": String(nanoseconds(record["ts"])),
            "severityText": level.text,
            "severityNumber": level.otel,
            "attributes": attributes,
        ]
        if let summary = record["summary"] as? String {
            row["body"] = cutter.cut(summary, name: "body")
        } else {
            row["body"] = ""
        }
        return row
    }

    // MARK: OCSF

    /// How an event kind maps to an OCSF class. `process` and `tool` are Process
    /// Activity (1007, category System Activity). `dns` is Network Activity (4001). `net` is HTTP
    /// Activity (4002) when it has a `method` or `url` attribute, else Network Activity (4001).
    /// `browser` is HTTP Activity (4002). Every other kind is a base event (class 0). The activity
    /// is 99 (Other) for a mapped class, since the kinds carry no OCSF activity.
    static func ocsfClass(kind: String, attrs: [String: Any]) -> (
        uid: Int, name: String, category: Int
    ) {
        switch kind {
        case "process", "tool": return (1007, "Process Activity", 1)
        case "dns": return (4001, "Network Activity", 4)
        case "browser": return (4002, "HTTP Activity", 4)
        case "net":
            if attrs["method"] != nil || attrs["url"] != nil { return (4002, "HTTP Activity", 4) }
            return (4001, "Network Activity", 4)
        default: return (0, "Base Event", 0)
        }
    }

    private static func ocsf(_ record: [String: Any], cutter: inout Cutter) -> [String: Any] {
        let kind = record["kind"] as? String ?? ""
        let attrs = record["attrs"] as? [String: Any] ?? [:]
        let mapped = ocsfClass(kind: kind, attrs: attrs)
        let activity = mapped.uid == 0 ? 0 : 99
        let level = severity(record)
        let failed = ["error", "blocked"].contains(record["outcome"] as? String ?? "")
        var metadata: [String: Any] = [
            "version": "1.3.0",
            "product": ["name": "Aviary", "vendor_name": "Aviary"],
        ]
        if let seq = record["seq"] as? Int { metadata["sequence"] = seq }
        if let id = record["event_id"] as? String { metadata["uid"] = id }
        var unmapped = baseAttributes(record, cutter: &cutter)
        for (key, value) in flatAttributes(record, cutter: &cutter) { unmapped[key] = value }
        var row: [String: Any] = [
            "class_uid": mapped.uid,
            "class_name": mapped.name,
            "category_uid": mapped.category,
            "activity_id": activity,
            "type_uid": mapped.uid * 100 + activity,
            "time": microseconds(record["ts"]) / 1000,
            "severity_id": level.ocsf,
            "status_id": failed ? 2 : 1,
            "metadata": metadata,
            "unmapped": unmapped,
        ]
        if let summary = record["summary"] as? String {
            row["message"] = cutter.cut(summary, name: "message")
        }
        return row
    }

    // MARK: Shared

    private static func severity(_ record: [String: Any]) -> (text: String, otel: Int, ocsf: Int) {
        let outcome = record["outcome"] as? String ?? ""
        let kind = record["kind"] as? String ?? ""
        if outcome == "error" { return ("ERROR", 17, 4) }
        if outcome == "blocked" || kind == "alert" || kind == "loss" { return ("WARN", 13, 3) }
        return ("INFO", 9, 1)
    }

    private static func microseconds(_ value: Any?) -> Int { (value as? Int) ?? 0 }

    private static func nanoseconds(_ value: Any?) -> Int {
        let (product, overflow) = microseconds(value).multipliedReportingOverflow(by: 1000)
        return overflow ? Int.max : product
    }

    /// The record's own keys, as attributes under an `aviary.` prefix.
    private static func baseAttributes(
        _ record: [String: Any], cutter: inout Cutter
    ) -> [String: Any] {
        var out: [String: Any] = [:]
        for key in [
            "schema", "kind", "origin", "trust", "outcome", "event_id", "prev_hash", "parent_seq",
            "tool_use_id", "end_ts",
        ] {
            guard let value = record[key] else { continue }
            let name = "aviary." + key
            if let text = value as? String {
                out[name] = cutter.cut(text, name: name)
            } else {
                out[name] = value
            }
        }
        for key in ["blobs", "attrs_blob"] {
            guard let value = record[key] else { continue }
            let name = "aviary." + key
            let text = compact(value)
            // A value that cannot be written is a loss: it is named, never dropped silently.
            if text.isEmpty { cutter.names.append(name) }
            out[name] = cutter.cut(text, name: name)
        }
        return out
    }

    /// The event's attributes, flat: a scalar stays itself, an array or object becomes its
    /// compact JSON text. Each text over the limit is cut and named.
    private static func flatAttributes(
        _ record: [String: Any], cutter: inout Cutter
    ) -> [String: Any] {
        var out: [String: Any] = [:]
        for (key, value) in (record["attrs"] as? [String: Any]) ?? [:] {
            let name = "attrs." + key
            if let text = value as? String {
                out[name] = cutter.cut(text, name: name)
            } else if value is NSNumber {
                out[name] = value
            } else {
                out[name] = cutter.cut(compact(value), name: name)
            }
        }
        return out
    }

    private static func compact(_ value: Any) -> String {
        guard JSONSerialization.isValidJSONObject(value),
            let data = try? JSONSerialization.data(
                withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes]),
            let text = String(data: data, encoding: .utf8)
        else { return "" }
        return text
    }

    private static func text(_ row: [String: Any]) -> String {
        let data =
            (try? JSONSerialization.data(
                withJSONObject: row, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    /// Cuts a string to `maxFieldBytes` and remembers the field's name.
    private struct Cutter {
        var names: [String] = []

        mutating func cut(_ value: String, name: String) -> String {
            guard value.utf8.count > ExportProjections.maxFieldBytes else { return value }
            names.append(name)
            var kept = String.UnicodeScalarView()
            var bytes = 0
            for scalar in value.unicodeScalars {
                let width = String(scalar).utf8.count
                if bytes + width > ExportProjections.maxFieldBytes { break }
                kept.append(scalar)
                bytes += width
            }
            return String(kept)
        }
    }
}
