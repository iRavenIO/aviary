import AviaryKit
import AviaryStorage
import Foundation
import GRDB
import Testing

@testable import AviaryGateway

/// `tests/fixtures/event-vectors`: the rows the record sink writes for the frames of `cases.json`,
/// for `go/events` to give the same. `AVIARY_WRITE_VECTORS=1` writes `rows.json` in place of
/// comparing it. The loss rows of the sink's own timer carry the clock and are left out.
@Suite struct EventVectorTests {
    static var folder: URL {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 { url.deleteLastPathComponent() }
        return url.appendingPathComponent("tests/fixtures/event-vectors")
    }

    struct Case: Decodable {
        struct Record: Decodable {
            var helper: String
            var frame: String
        }
        var name: String
        var keepBodies: Bool
        var records: [Record]
    }

    private func rows(_ one: Case) async throws -> [String: Any] {
        let f = try RecordSinkTests.Fixture(
            limits: RecordSink.Limits(
                commitFloor: .milliseconds(5), commitCeiling: .milliseconds(250),
                maxQueuedRecordsPerVM: 1000, maxQueuedAlertsPerVM: 100, maxDropKindsPerVM: 4,
                overflowLogInterval: .seconds(3600)))
        let run = RecordSinkTests.runA
        let vm = RecordSinkTests.vmA
        f.sink.bind(vm: vm, run: run, recordBodies: one.keepBodies)
        for record in one.records {
            let helper: GatewayHelper =
                switch record.helper {
                case "netstack": .netstack
                case "proxy": .proxy
                default: .injector
                }
            let message = try GatewayWire.decodeRecord(Array(record.frame.utf8))
            f.sink.receive(vm: vm, record: GatewayRecord(helper: helper, message: message))
        }
        await f.sink.flush()
        let dropped = f.sink.counters.captureDrops
        let rows: [String] = try await f.database.read { db in
            try Row.fetchAll(
                db,
                sql: """
                    SELECT ts, endTs, kind, source, trust, toolUseId, summary, status, attrs, blobs
                    FROM events WHERE runId = ? AND summary NOT LIKE 'Records lost:%' ORDER BY id
                    """, arguments: [run.rawValue]
            ).map { row in
                var object: [String: Any] = [:]
                for (name, value) in row {
                    switch value.storage {
                    case .int64(let number): object[name] = number
                    case .string(let text):
                        object[name] =
                            name == "attrs" || name == "blobs"
                            ? try JSONSerialization.jsonObject(with: Data(text.utf8)) : text
                    default: break
                    }
                }
                let data = try JSONSerialization.data(
                    withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
                return String(decoding: data, as: UTF8.self)
            }
        }
        await f.remove()
        return ["name": one.name, "dropped": dropped, "rows": rows]
    }

    @Test func theCodeStillWritesTheVectors() async throws {
        let cases = try JSONDecoder().decode(
            [Case].self,
            from: Data(contentsOf: Self.folder.appendingPathComponent("cases.json")))
        var answers: [[String: Any]] = []
        for one in cases { answers.append(try await rows(one)) }
        let data =
            try JSONSerialization.data(
                withJSONObject: answers,
                options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            + Data("\n".utf8)
        let file = Self.folder.appendingPathComponent("rows.json")
        if ProcessInfo.processInfo.environment["AVIARY_WRITE_VECTORS"] == "1" {
            try data.write(to: file)
            return
        }
        #expect(try Data(contentsOf: file) == data, "run make vectors-write and review")
    }
}
