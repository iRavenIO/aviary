import AviaryKit
import Foundation
import Testing

/// The logs that the writers of version 0.5.4 and 0.11.1 made (`Fixtures/log-v*.json`) keep the
/// verdict that the verifier of those versions gave. A stricter rule must never
/// turn against a log that exists.
@Suite struct OldLogTests {
    struct Verdict: Equatable, CustomStringConvertible {
        /// `kind/record/installation entry/count`; 0 stands for none.
        var faults: [String]
        var sealedThrough: Int64?
        var losses: [String: Int] = [:]
        var description: String { "\(faults) \(sealedThrough ?? 0) \(losses)" }
    }

    /// Printed by the verifier of version 0.11.1 over both samples, before this change.
    static let before: [String: Verdict] = [
        "crashed": Verdict(faults: ["not-ended/3/0/1"], sealedThrough: 3, losses: ["batch": 1]),
        "deleted": Verdict(faults: [], sealedThrough: 2),
        "failed": Verdict(faults: [], sealedThrough: 1),
        "full": Verdict(faults: [], sealedThrough: 11, losses: ["queue": 1]),
        "unsealed": Verdict(faults: ["seal-unavailable/1/0/2"], sealedThrough: nil),
    ]

    static func samples(_ version: String) throws -> [String: ExportRunReply] {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/log-\(version).json")
        return try JSONDecoder().decode(
            [String: ExportRunReply].self, from: Data(contentsOf: url))
    }

    static func input(_ reply: ExportRunReply) -> LogVerifier.Input {
        LogVerifier.Input(
            runId: reply.runId,
            records: reply.records.map {
                LogVerifier.Record(bytes: $0.bytes, hash: $0.hash, columns: $0.columns)
            }, seals: reply.seals,
            installLog: reply.installLog.map {
                LogVerifier.InstallEntry(
                    id: $0.id, kind: $0.kind, runId: $0.runId, ts: $0.ts, body: $0.body,
                    hash: $0.hash, prevHash: $0.prevHash)
            }, installLogComplete: true, keys: reply.keys.trustedKeys(), live: reply.live,
            now: reply.now, existingRuns: Set(reply.existingRuns),
            deviceId: reply.deviceId.isEmpty ? nil : reply.deviceId)
    }

    static func verdict(_ result: LogVerification) -> Verdict {
        Verdict(
            faults: result.faults.map {
                "\($0.kind.rawValue)/\($0.seq ?? 0)/\($0.installId ?? 0)/\($0.count)"
            }, sealedThrough: result.sealedThrough, losses: result.lossCounts)
    }

    /// No difference at all: none of the faults that C128 names is in these logs.
    @Test(arguments: ["v0.5.4", "v0.11.1"])
    func everySampleKeepsItsVerdict(version: String) throws {
        let samples = try Self.samples(version)
        #expect(Set(samples.keys) == Set(Self.before.keys))
        for (name, reply) in samples {
            let result = LogVerifier.verify(Self.input(reply))
            #expect(Self.verdict(result) == Self.before[name], "\(version) \(name)")
            #expect(result.deleted == (name == "deleted"))
        }
    }

    /// Every line of the installation log is read by the strict reader, the first three too,
    /// which are of the older form with no `prev_hash` in the body.
    @Test(arguments: ["v0.5.4", "v0.11.1"])
    func everyInstallationEntryIsRead(version: String) throws {
        let entries = try #require(try Self.samples(version)["full"]).installLog
        let bodies = entries.map { InstallLogBody($0.body) }
        #expect(bodies.allSatisfy { $0 != nil })
        #expect(bodies.prefix(3).allSatisfy { $0?.prevHash == nil })
        #expect(bodies.dropFirst(3).allSatisfy { $0?.prevHash != nil })
    }

    /// The samples are honest, not ignored: one changed letter in any record of a run is found.
    @Test(arguments: ["v0.5.4", "v0.11.1"])
    func aChangeInAnOldLogIsFound(version: String) throws {
        let reply = try #require(try Self.samples(version)["full"])
        for index in reply.records.indices {
            var changed = reply
            let bytes = try #require(changed.records[index].bytes)
            let text = String(decoding: bytes, as: UTF8.self)
            let made = Data(
                text.replacingOccurrences(of: "\"summary\":\"", with: "\"summary\":\"x").utf8)
            #expect(made != bytes)
            changed.records[index].bytes = made
            changed.records[index].hash = CanonicalEvent.hash(made)
            #expect(!LogVerifier.verify(Self.input(changed)).passed, "record \(index + 1)")
        }
    }
}
