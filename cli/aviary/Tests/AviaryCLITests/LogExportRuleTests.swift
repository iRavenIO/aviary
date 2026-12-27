import AviaryKit
import Foundation
import Testing

@testable import aviary

/// The export file as `docs/record-contract.md` has it (sections 2, 10 and 15): it is read and
/// written as bytes, and a changed file never passes. The honest file is one that version 0.11.1
/// wrote (`Fixtures/log-v0.11.1.jsonl`), beside files made here.
@Suite struct LogExportRuleTests {
    private static let fixtures = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("shared/AviaryKit/Tests/AviaryKitTests/Fixtures")

    private static func old(_ version: String) throws -> Data {
        try Data(contentsOf: fixtures.appendingPathComponent("log-\(version).jsonl"))
    }

    private static func lines(_ data: Data) -> [Data] {
        data.split(separator: 0x0A).map { Data($0) }
    }

    private static func file(_ lines: [Data]) -> Data {
        lines.reduce(into: Data()) { $0 += $1 + Data([0x0A]) }
    }

    /// `line` with the first `one` replaced by `other`; the test fails when it is not there.
    private static func replaced(_ line: Data, _ one: String, _ other: String) throws -> Data {
        let range = try #require(line.range(of: Data(one.utf8)))
        var out = line
        out.replaceSubrange(range, with: Data(other.utf8))
        return out
    }

    /// Verifies `data` as a file with no daemon, and returns the status and what was printed.
    private func verify(_ data: Data) async throws -> (status: Int32, out: String, err: String) {
        let world = try RunWorld()
        try data.write(to: URL(fileURLWithPath: world.working + "/in.jsonl"))
        let command = try #require(
            try AviaryCommand.parseAsRoot(["verify", "--file", "in.jsonl"]) as? VerifyCommand)
        let status = await command.perform(
            in: world.context, services: world.services(world.launcher(reachable: false)))
        return (status, world.stdout, world.stderr)
    }

    private func export(
        _ reply: ExportRunReply, force: Bool
    ) async throws -> (status: Int32, data: Data?, err: String) {
        let world = try RunWorld()
        world.daemon.logFake.withLock { $0.custom = reply }
        let command = try #require(
            try AviaryCommand.parseAsRoot(
                ["run", "export", reply.runId, "-o", "out.jsonl"] + (force ? ["--force"] : []))
                as? RunCommand.Export)
        let status = await command.perform(in: world.context, services: world.services())
        return (
            status, FileManager.default.contents(atPath: world.working + "/out.jsonl"), world.stderr
        )
    }

    /// A row in `seals` that is no valid seal may name any `seq`. The export under
    /// `--force` ends, and takes no memory for the numbers up to it.
    @Test func aFalseSealWithAHugeSeqIsNoBurden() async throws {
        var reply = try FakeLogRun.reply(tamper: false)
        reply.seals = [
            Data(#"{"schema":"aviary-seal/v1","scope":"install","seq":9007199254740992}"#.utf8)
        ]
        let result = try await export(reply, force: true)
        #expect(result.status == 0, "\(result.err)")
        #expect(result.data != nil)
    }

    /// A deletion that no seal reaches is never `ok`, and no fault.
    @Test func anUnprovenDeletionIsSaidInWords() {
        var result = LogVerification()
        result.deleted = true
        #expect(
            LogExportFile.report(runId: "r", result).last
                == "Run \"r\": deleted, its records are gone (ok)")
        result.warnings = [
            LogFault(kind: .unprovenDeletion, installId: 3, detail: "no seal covers that yet")
        ]
        let report = LogExportFile.report(runId: "r", result)
        #expect(report.last == "Run \"r\": deleted, not proven")
        #expect(
            report.contains(
                "  warning: unproven-deletion at installation entry 3: no seal covers that yet"))
        #expect(
            LogExportFile.report(runId: "r", result, okText: "ok, the keys match this Mac").last
                == "Run \"r\": deleted, not proven (the keys match this Mac)")
    }

    // MARK: Honest files

    @Test(arguments: ["v0.5.4", "v0.11.1"])
    func aFileOfAnOlderVersionStillPasses(version: String) async throws {
        let result = try await verify(Self.old(version))
        #expect(result.status == 0, "\(result.out)\(result.err)")
        #expect(result.out.contains(": no fault, but nobody has compared the keys"))
    }

    /// The last line may lack its end, and `records` may be written as `11.0`.
    @Test func aLastLineWithoutAnEndIsAccepted() async throws {
        let data = try Self.old("v0.11.1")
        #expect(data.last == 0x0A)
        #expect(try await verify(data.dropLast()).status == 0)
        var lines = Self.lines(data)
        lines[0] = try Self.replaced(lines[0], "\"records\":11,", "\"records\":11.0,")
        #expect(try await verify(Self.file(lines)).status == 0)
        lines[0] = try Self.replaced(lines[0], "\"records\":11.0,", "\"records\":10.5,")
        #expect(try await verify(Self.file(lines)).err.contains("not an export file"))
    }

    /// A deleted run passes under the install seal, and the command says so in words.
    @Test func aDeletedRunIsNamedDeletedAndNeverOk() async throws {
        let samples = try JSONDecoder().decode(
            [String: ExportRunReply].self,
            from: Data(contentsOf: Self.fixtures.appendingPathComponent("log-v0.11.1.json")))
        let made = try await export(try #require(samples["deleted"]), force: false)
        #expect(made.status == 0, "\(made.err)")
        let result = try await verify(try #require(made.data))
        #expect(result.status == 0, "\(result.out)")
        #expect(result.out.contains("deleted"))
        #expect(!result.out.contains(": ok"))
    }

    // MARK: Changed files

    /// The records and the run's seals are taken out, and a tombstone made by hand explains it.
    @Test func anEmptiedExportFails() async throws {
        let lines = Self.lines(try Self.old("v0.11.1"))
        let text = lines.map { String(decoding: $0, as: UTF8.self) }
        let last = try #require(text.lastIndex { $0.contains("\"schema\":\"aviary-install/v1\"") })
        let entry = try #require(
            try JSONSerialization.jsonObject(with: lines[last]) as? [String: Any])
        let runId = try #require(
            (try JSONSerialization.jsonObject(with: lines[0]) as? [String: Any])?["run_id"]
                as? String)
        let zero = LogVerifier.installGenesis
        let body = Data(
            """
            {"authorisedBy":"x","kind":"tombstone","prev_hash":"\(zero)",\
            "run_id":"\(runId)","ts":5}
            """.utf8)
        let handmade: [String: Any] = [
            "schema": "aviary-install/v1", "id": entry["id"] ?? 9, "kind": "tombstone", "ts": 5,
            "run_id": runId, "body": body.base64EncodedString(),
            "hash": CanonicalEvent.hash(body), "prev_hash": zero,
        ]
        let header = try Self.replaced(lines[0], "\"records\":11", "\"records\":0")
        let keys = zip(lines, text).filter { $0.1.contains("\"aviary-key/v1\"") }.map(\.0)
        let made = Self.file(
            [header] + keys + [try JSONSerialization.data(withJSONObject: handmade)])
        let result = try await verify(made)
        #expect(result.status != 0)
        #expect(result.out.contains("no-start"))
    }

    @Test func aHeaderWithANameTwiceIsRefused() async throws {
        var lines = Self.lines(try Self.old("v0.11.1"))
        lines[0] = try Self.replaced(lines[0], "{", "{\"records\":3,")
        let result = try await verify(Self.file(lines))
        #expect(result.status != 0 && result.err.contains("not an export file"))
    }

    /// `QQ==` and `QR==` are one byte to a lenient reader. Two texts for one value are two files.
    @Test func base64ThatDoesNotEncodeBackIsRefused() async throws {
        var lines = Self.lines(try Self.old("v0.11.1"))
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/")
        var changed = false
        for (index, line) in lines.enumerated().dropFirst(12) where !changed {
            let text = String(decoding: line, as: UTF8.self)
            guard let mark = text.range(of: "=\"") else { continue }
            var at = mark.lowerBound
            while text[text.index(before: at)] == "=" { at = text.index(before: at) }
            let place = text.index(before: at)
            let value = try #require(alphabet.firstIndex(of: text[place]))
            let other = String(alphabet[value + 1])
            lines[index] = Data(
                text.replacingCharacters(in: place...place, with: other).utf8)
            changed = true
        }
        #expect(changed)
        let result = try await verify(Self.file(lines))
        #expect(result.status != 0 && result.err.contains("not an export file"))
    }

    /// A reader that turns bytes into text writes U+FFFD for `FF`, and the hash fits again.
    @Test func anInvalidByteOverAReplacementCharacterIsFound() async throws {
        let honest = try await export(
            FakeLogRun.reply(tamper: false, secondSummary: "a\u{FFFD}b"), force: false)
        let data = try #require(honest.data)
        #expect(try await verify(data).status == 0)
        var changed = data
        let range = try #require(data.range(of: Data("a\u{FFFD}b".utf8)))
        changed.replaceSubrange(range, with: Data([0x61, 0xFF, 0x62]))
        let result = try await verify(changed)
        #expect(result.status != 0)
        #expect(result.out.contains("columns at record 2"))
    }

    /// A carriage return is a byte of the record: the file is read, and every hash differs.
    @Test func aFileWithCRLFIsReadAndFails() async throws {
        let lines = Self.lines(try Self.old("v0.11.1")).map { $0 + Data([0x0D]) }
        let result = try await verify(Self.file(lines))
        #expect(result.status != 0)
        #expect(result.out.contains("FAILED") && result.out.contains("link at record 2"))
    }

    // MARK: What `--force` writes

    @Test func aForcedExportKeepsDamagedBytes() async throws {
        var reply = try FakeLogRun.reply(tamper: false)
        var bytes = try #require(reply.records[1].bytes)
        bytes[bytes.count - 3] = 0xFF
        reply.records[1].bytes = bytes
        #expect(try await export(reply, force: false).status != 0)
        let made = try await export(reply, force: true)
        #expect(made.status == 0)
        #expect(Self.lines(try #require(made.data))[2] == bytes)
    }

    /// A line feed inside a record would be two lines, so the record cannot be written.
    @Test func aRecordWithALineFeedIsAMarkerUnderForce() async throws {
        var reply = try FakeLogRun.reply(tamper: false)
        var bytes = try #require(reply.records[1].bytes)
        bytes.insert(0x0A, at: 1)
        reply.records[1].bytes = bytes
        let refused = try await export(reply, force: false)
        #expect(refused.status != 0 && refused.data == nil)
        let made = try await export(reply, force: true)
        #expect(made.status == 0, "\(made.err)")
        let data = try #require(made.data)
        let lines = Self.lines(data)
        #expect(String(decoding: lines[0], as: UTF8.self).contains("\"damaged_records\":[2]"))
        #expect(lines[2] == Data("{\"schema\":\"aviary-missing/v1\",\"seq\":2}".utf8))
        let result = try await verify(data)
        #expect(result.status != 0 && result.out.contains("columns at record 2"))
    }
}
