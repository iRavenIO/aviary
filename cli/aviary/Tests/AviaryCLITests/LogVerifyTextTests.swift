import AviaryKit
import CryptoKit
import Foundation
import Testing

@testable import aviary

/// What `aviary verify` prints and with which status it ends, for files that a stranger wrote. The
/// file chooses names, and none of them may read as an answer.
@Suite struct LogVerifyTextTests {
    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()

    private static func vector(_ path: String) throws -> Data {
        try Data(
            contentsOf: root.appendingPathComponent("tests/fixtures/record-vectors/" + path))
    }

    private func verify(
        _ data: Data, keys: [String] = []
    ) async throws -> (status: Int32, lines: [String]) {
        let world = try RunWorld()
        try data.write(to: URL(fileURLWithPath: world.working + "/in.jsonl"))
        let command = try #require(
            try AviaryCommand.parseAsRoot(
                ["verify", "--file", "in.jsonl"] + keys.flatMap { ["--key", $0] })
                as? VerifyCommand)
        let status = await command.perform(
            in: world.context, services: world.services(world.launcher(reachable: false)))
        return (status, lines(world.stdout))
    }

    private func lines(_ text: String) -> [String] {
        text.split(separator: "\n").map(String.init)
    }

    private static func line(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(
            withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]) + [0x0A]
    }

    private static func file(run: String, losses: [String] = [], more: Data = Data()) throws -> Data
    {
        let header: [String: Any] = [
            "schema": "aviary-export/v1", "run_id": run, "device_id": "", "records": losses.count,
        ]
        return try losses.reduce(into: line(header)) {
            $0 += try line(["kind": "loss", "trust": "host", "attrs": ["what": $1]])
        } + more
    }

    /// A log that goes on from an older state says so, and it is no fault.
    @Test func anAcceptedRestoreIsSaid() {
        var result = LogVerification()
        result.restores = [4, 9]
        let text = LogExportFile.report(runId: "run_x", result).joined(separator: "\n")
        #expect(text.contains("a person accepted an older log") && text.contains("entry 9"))
        #expect(!text.contains("FAILED"))
    }

    /// Security negative (review of 12.4): a file that names no run and holds nothing.
    @Test func anEmptyFileWithNoRunIsRefused() async throws {
        let bare = try await verify(try Self.file(run: ""))
        #expect(bare.status == ExitStatus.failure)
        #expect(bare.lines.contains { $0.contains("no-start") })
        let base = try Self.vector("chain/base.jsonl").split(separator: 0x0A)
        let keys = base.filter { $0.range(of: Data("\"aviary-key/v1\"".utf8)) != nil }
        #expect(keys.count == 2)
        let ids = try keys.map {
            try #require(
                (try JSONSerialization.jsonObject(with: Data($0)) as? [String: Any])?["key_id"]
                    as? String)
        }
        let more = keys.reduce(into: Data()) { $0 += $1 + [0x0A] }
        for named in [[], ids] {
            let result = try await verify(try Self.file(run: "", more: more), keys: named)
            #expect(result.status == ExitStatus.failure)
            #expect(result.lines.last == "Run \"\": FAILED")
        }
    }

    /// Security negative: names that look like an answer, or that move the text.
    @Test func aNameInTheFileCannotWriteAVerdict() async throws {
        let forged = "run_01HZ0000000000000000000000: ok, the keys are the ones you named"
        let losses = [
            String(repeating: " ", count: 400) + "Run \(forged)", "a\" x 1\nRun r: ok",
            "\u{1B}[2J\u{202E}\u{200B}\u{2028}\u{2029}\u{85}Run r: ok", "back\\slash",
        ]
        let result = try await verify(try Self.file(run: forged, losses: losses))
        #expect(result.status == ExitStatus.failure)
        let first = "Run \"" + forged.prefix(64) + "\" and \(forged.count - 64) more characters"
        #expect(result.lines.first == first)
        #expect(result.lines.last == first + ": FAILED")
        #expect(result.lines.allSatisfy { !$0.contains("Run r: ok") || $0.hasPrefix("  loss: \"") })
        #expect(result.lines.contains(#"  loss: "a\" x 1\u{A}Run r: ok" x 1"#))
        #expect(result.lines.contains(#"  loss: "back\\slash" x 1"#))
        #expect(
            result.lines.contains(
                #"  loss: "\u{1B}[2J\u{202E}\u{200B}\u{2028}\u{2029}\u{85}Run r: ok" x 1"#))
        for line in result.lines {
            #expect(line.unicodeScalars.allSatisfy { $0.isASCII && $0.value >= 0x20 })
            #expect(line.count < 200)
        }
    }

    /// Without `--key` and without a daemon the word "ok" does not stand in the verdict.
    @Test func keysNobodyComparedAreSaid() async throws {
        let result = try await verify(try Self.vector("chain/base.jsonl"))
        let last = try #require(result.lines.last)
        #expect(
            last.hasSuffix(
                ": no fault, but nobody has compared the keys: they must be the sender's"))
        #expect(!result.lines.contains("  note: this is not the id of a run"))
    }

    @Test func anIdInSmallLettersIsNoted() {
        let id = "run_01HZ0000000000000000000000"
        let note = "  note: this is not the id of a run"
        let small = "run_" + id.dropFirst(4).lowercased()
        #expect(!LogExportFile.report(runId: id, LogVerification()).contains(note))
        #expect(LogExportFile.report(runId: small, LogVerification()).contains(note))
        #expect(LogExportFile.recordCount(1) == "1 record")
        #expect(LogExportFile.recordCount(0) == "0 records")
    }

    @Test func aLongListIsCutAndCounted() async throws {
        let result = try await verify(
            try Self.file(run: "r", losses: (100..<130).map { "kind \($0)" }))
        #expect(result.lines.count { $0.hasPrefix("  loss: \"") } == 20)
        #expect(result.lines.contains("  loss: and 10 more kinds"))
        #expect(result.lines.last == "Run \"r\": FAILED")
    }

    /// What the header says of the run is shown as its claim, and a wrong name of a run is named.
    @Test func theClaimsOfTheHeaderAreShownAsClaims() async throws {
        let result = try await verify(
            try Self.line([
                "schema": "aviary-export/v1", "run_id": "r", "device_id": "", "records": 0,
                "verified_at": "today\nRun r: ok", "warning": "none", "faults": [1, 2],
                "damaged_records": [3],
            ]))
        #expect(result.lines.contains("  note: this is not the id of a run"))
        #expect(
            result.lines.contains(#"  the header says: verified_at "today\u{A}Run r: ok""#))
        #expect(result.lines.contains("  the header says: warning \"none\""))
        #expect(result.lines.contains("  the header says: faults, 2 in the list"))
        #expect(result.lines.contains("  the header says: damaged_records, 1 in the list"))
        #expect(result.lines.last == "Run \"r\": FAILED")
        let honest = try await verify(try Self.vector("chain/base.jsonl"))
        #expect(honest.status == 0)
        #expect(!honest.lines.contains { $0.contains("not the id") })
    }

    @Test func anUnknownLineIsNamedInQuotes() async throws {
        let world = try RunWorld()
        let more = try Self.line(["schema": "x\u{2028}y" + String(repeating: "z", count: 99)])
        try Self.file(run: "r", more: more)
            .write(to: URL(fileURLWithPath: world.working + "/in.jsonl"))
        let command = try #require(
            try AviaryCommand.parseAsRoot(["verify", "--file", "in.jsonl"]) as? VerifyCommand)
        #expect(
            await command.perform(in: world.context, services: world.services())
                == ExitStatus.failure)
        #expect(world.stderr.contains(#"an unknown line: "x\u{2028}yzz"#))
        #expect(world.stderr.contains("z\" and 38 more characters"))
    }

    /// Security negative: what nothing proves is no success for a program that asks.
    @Test func anUnprovenDeletionInAFileHasItsOwnStatus() async throws {
        let data = try Self.vector("install-log/deleted-in-the-old-form.jsonl")
        let result = try await verify(data)
        #expect(result.status == 65)
        #expect(result.lines.last?.contains("deleted, not proven") == true)
        let ids = result.lines.filter { $0.hasPrefix("  sha384:") }.compactMap {
            $0.split(separator: " ").first.map(String.init)
        }
        #expect(ids.count == 2)
        #expect(try await verify(data, keys: ids).status == 65)
        // Wrong keys are the worse news.
        #expect(try await verify(data, keys: ["sha384:00"]).status == ExitStatus.failure)
    }

    /// The title of the keys, then the keys and at last the result.
    private static func shownKeys(_ lines: [String]) throws -> [String] {
        let title = try #require(
            lines.firstIndex(of: "Keys in this file (compare with `aviary log keys`):"))
        return Array(lines[(title + 1)...].dropLast())
    }

    /// The lines of a vector that hold a key, and the others.
    private static func keyLines(_ path: String) throws -> (keys: Data, others: Data) {
        var out = (keys: Data(), others: Data())
        for line in try vector(path).split(separator: 0x0A) {
            if line.range(of: Data("\"aviary-key/v1\"".utf8)) != nil {
                out.keys += line + [0x0A]
            } else {
                out.others += line + [0x0A]
            }
        }
        return out
    }

    private static let signed = " (signed a valid seal)"
    private static let unsigned = " (signed no valid seal)"

    /// Security negative: whoever signs with keys of his own puts the ones of the sender in
    /// front, many times.
    @Test func repeatedKeysCannotHideTheKeyThatSigned() async throws {
        let foreign = "exports/signed-by-somebody-else.jsonl"
        let sender = try Self.keyLines("chain/base.jsonl").keys
        let own = try Self.keyLines(foreign)
        let theirs = try Self.shownKeys(try await verify(try Self.vector(foreign)).lines)
        #expect(theirs.count == 2 && theirs.allSatisfy { $0.hasSuffix(Self.signed) })
        let honest = try Self.shownKeys(
            try await verify(try Self.vector("chain/base.jsonl")).lines)
        #expect(honest.count == 2 && honest.allSatisfy { $0.hasSuffix(Self.signed) })
        let unused = honest.map {
            $0.replacingOccurrences(of: Self.signed, with: Self.unsigned)
        }
        let repeated = (0..<10).reduce(into: Data()) { all, _ in all += sender }
        let result = try await verify(own.others + repeated + own.keys)
        #expect(result.status == 0)
        #expect(try Self.shownKeys(result.lines) == theirs + unused)
        #expect(
            result.lines.last?.hasSuffix(
                ": no fault, but nobody has compared the keys: they must be the sender's") == true)
    }

    @Test(arguments: [18, 19, 30])
    func manyKeysAreCountedAndTheResultSaysSo(others: Int) async throws {
        let base = try Self.keyLines("chain/base.jsonl")
        let strangers = try (0..<others).reduce(into: Data()) { all, _ in
            let raw = P384.Signing.PrivateKey().publicKey.rawRepresentation
            let key = try SealVerifyingKey(algorithm: .ecdsaP384, rawRepresentation: raw)
            all += try Self.line([
                "schema": "aviary-key/v1", "alg": key.algorithm.rawValue, "key_id": key.keyId,
                "public_key": raw.base64EncodedString(),
            ])
        }
        let data = base.others + strangers + base.keys
        let result = try await verify(data)
        let shown = try Self.shownKeys(result.lines)
        #expect(result.status == 0)
        try #require(shown.count >= 20)
        #expect(shown[0].hasSuffix(Self.signed) && shown[1].hasSuffix(Self.signed))
        #expect(shown[2..<20].allSatisfy { $0.hasSuffix(Self.unsigned) })
        #expect(Array(shown[20...]) == (others > 18 ? ["  and \(others - 18) more keys"] : []))
        let more = others > 18 ? ", and not all of them are shown" : ""
        #expect(
            result.lines.last?.hasSuffix(
                ": no fault, but nobody has compared the keys\(more): they must be the sender's")
                == true)
        // Named keys were compared, all of them.
        let ids = shown.prefix(2).compactMap { $0.split(separator: " ").first.map(String.init) }
        let named = try await verify(data, keys: ids)
        #expect(named.status == ExitStatus.failure)
        #expect(named.lines.last?.hasSuffix("the keys are NOT the ones you named") == true)
    }

    /// On this Mac an honest deletion a moment ago looks the same, so it stays a warning.
    @Test func anUnprovenDeletionInTheDatabaseIsAWarning() async throws {
        let fixtures = Self.root.appendingPathComponent("shared/AviaryKit/Tests/AviaryKitTests")
        let samples = try JSONDecoder().decode(
            [String: ExportRunReply].self,
            from: Data(contentsOf: fixtures.appendingPathComponent("Fixtures/log-v0.11.1.json")))
        var reply = try #require(samples["deleted"])
        reply.seals = []
        reply.keysNote = "a note"
        let world = try RunWorld()
        world.daemon.logFake.withLock { [reply] in $0.custom = reply }
        let command = try #require(
            try AviaryCommand.parseAsRoot(["verify", reply.runId]) as? VerifyCommand)
        #expect(await command.perform(in: world.context, services: world.services()) == 0)
        let printed = lines(world.stdout)
        #expect(printed.contains { $0.hasPrefix("  warning: unproven-deletion") })
        #expect(printed.last == "Run \"\(reply.runId)\": deleted, not proven")
    }

    @Test func everyRunEndsWithOneVerdict() async throws {
        let world = try RunWorld()
        let command = try #require(try AviaryCommand.parseAsRoot(["verify"]) as? VerifyCommand)
        #expect(await command.perform(in: world.context, services: world.services()) == 0)
        #expect(lines(world.stdout).last == "All: ok (runs: 1)")
        world.daemon.logFake.withLock { $0.tamper = true }
        #expect(await command.perform(in: world.context, services: world.services()) == 70)
        #expect(
            lines(world.stdout).last
                == "All: FAILED (runs: 1, with faults: 1; installation log: ok)")
    }
}
