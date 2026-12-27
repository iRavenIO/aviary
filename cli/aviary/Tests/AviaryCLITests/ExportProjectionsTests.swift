import AviaryKit
import Foundation
import Testing

@testable import aviary

@Suite struct ExportProjectionsTests {
    private let device = "0190a000-0000-7000-8000-000000000001"
    private let run = "run_01ARZ3NDEKTSV4RRFFQ69G5FAV"

    private func record(
        seq: Int, kind: String, outcome: String = "ok", summary: String = "step",
        attrs: [String: Any]? = nil
    ) -> Data {
        var object: [String: Any] = [
            "schema": "aviary-event/v1", "device_id": device, "run_id": run, "seq": seq,
            "ts": 1_779_999_000_000_000 + seq, "kind": kind, "origin": "host.gateway",
            "trust": "host", "outcome": outcome, "summary": summary,
        ]
        if let attrs { object["attrs"] = attrs }
        return try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    private func decode(_ line: String) -> [String: Any] {
        try! JSONSerialization.jsonObject(with: Data(line.utf8)) as! [String: Any]
    }

    private func rows(_ records: [Data], _ format: ExportProjections.Format) -> [[String: Any]] {
        try! ExportProjections.rows(
            records: records, format: format, deviceId: device, runId: run
        ).map(decode)
    }

    @Test(arguments: ExportProjections.Format.allCases)
    func everyRowCarriesTheFourKeys(format: ExportProjections.Format) {
        let records = [
            record(seq: 1, kind: "lifecycle"), record(seq: 2, kind: "tool"),
            record(seq: 3, kind: "net", attrs: ["host": "example.org"]),
        ]
        let out = rows(records, format)
        #expect(out.count == 3)
        for (index, row) in out.enumerated() {
            #expect(row["device_id"] as? String == device)
            #expect(row["run_id"] as? String == run)
            #expect(row["seq"] as? Int == index + 1)
            #expect(row["hash"] as? String == CanonicalEvent.hash(records[index]))
            #expect(row[ExportProjections.truncatedKey] == nil)
        }
    }

    @Test func otelShape() {
        let row = rows(
            [record(seq: 1, kind: "tool", outcome: "error", attrs: ["n": 3, "a": "b"])], .otel)[0]
        #expect(row["timeUnixNano"] as? String == "1779999000000001000")
        #expect(row["severityText"] as? String == "ERROR")
        #expect(row["body"] as? String == "step")
        let attributes = row["attributes"] as? [String: Any]
        #expect(attributes?["attrs.a"] as? String == "b")
        #expect(attributes?["attrs.n"] as? Int == 3)
        #expect(attributes?["aviary.kind"] as? String == "tool")
    }

    @Test func ocsfClassByKind() {
        let kinds = [
            "process": 1007, "tool": 1007, "dns": 4001, "browser": 4002, "net": 4001,
            "file": 0, "lifecycle": 0,
        ]
        for (kind, uid) in kinds {
            let row = rows([record(seq: 1, kind: kind)], .ocsf)[0]
            #expect(row["class_uid"] as? Int == uid, "\(kind)")
        }
        let http = rows([record(seq: 1, kind: "net", attrs: ["method": "GET"])], .ocsf)[0]
        #expect(http["class_uid"] as? Int == 4002)
        #expect(http["type_uid"] as? Int == 400299)
        #expect(http["time"] as? Int == 1_779_999_000_000)
    }

    @Test(arguments: ExportProjections.Format.allCases)
    func longFieldIsCutAndNamed(format: ExportProjections.Format) {
        let long = String(repeating: "é", count: 6000)  // 12000 bytes
        let short = "ok"
        let out = rows(
            [record(seq: 1, kind: "tool", summary: long, attrs: ["big": long, "small": short])],
            format)[0]
        let names = out[ExportProjections.truncatedKey] as? [String] ?? []
        let bodyName = format == .otel ? "body" : "message"
        #expect(names.contains(bodyName))
        #expect(names.contains("attrs.big"))
        #expect(!names.contains("attrs.small"))
        let body = (format == .otel ? out["body"] : out["message"]) as? String ?? ""
        #expect(body.utf8.count <= ExportProjections.maxFieldBytes)
        #expect(!body.isEmpty)
    }

    @Test func fieldAtTheLimitIsNotCut() {
        let exact = String(repeating: "a", count: ExportProjections.maxFieldBytes)
        let row = rows([record(seq: 1, kind: "tool", summary: exact)], .otel)[0]
        #expect(row["body"] as? String == exact)
        #expect(row[ExportProjections.truncatedKey] == nil)
    }

    @Test func invalidRecordIsRefused() {
        #expect(throws: ExportProjections.Failure.invalidRecord(index: 1)) {
            _ = try ExportProjections.rows(
                records: [record(seq: 1, kind: "tool"), Data("nope".utf8)], format: .otel,
                deviceId: device, runId: run)
        }
    }

    // Tool_use_id and blobs over the limit are cut and named, never silent.
    @Test(arguments: ExportProjections.Format.allCases)
    func longToolUseIdAndBlobsAreCutAndNamed(format: ExportProjections.Format) throws {
        var object =
            try JSONSerialization.jsonObject(with: record(seq: 1, kind: "tool")) as! [String: Any]
        object["tool_use_id"] = String(repeating: "t", count: 9000)
        object["blobs"] = ["a": String(repeating: "b", count: 9000)]
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        let row = rows([data], format)[0]
        let names = try #require(row[ExportProjections.truncatedKey] as? [String])
        #expect(names.contains("aviary.tool_use_id") && names.contains("aviary.blobs"))
    }
}
