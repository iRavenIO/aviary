import AviaryKit
import Foundation
import Testing

@testable import aviary

/// L5-B: `aviary run export` and `aviary verify`.
@Suite struct LogVerifyExportTests {
    private func export(
        _ world: RunWorld, _ extra: [String] = [], file: String = "out.jsonl"
    ) async throws -> Int32 {
        let command = try #require(
            try AviaryCommand.parseAsRoot(
                ["run", "export", FakeLogRun.runId, "-o", file] + extra) as? RunCommand.Export)
        return await command.perform(in: world.context, services: world.services())
    }

    private func verifyFile(_ world: RunWorld, _ file: String = "out.jsonl") async throws -> Int32 {
        let command = try #require(
            try AviaryCommand.parseAsRoot(["verify", "--file", file]) as? VerifyCommand)
        // No daemon at all: the file is the only source.
        return await command.perform(
            in: world.context, services: world.services(world.launcher(reachable: false)))
    }

    @Test func anExportedFileVerifiesWithNoDaemon() async throws {
        let world = try RunWorld()
        #expect(try await export(world) == 0)
        #expect(world.stdout.contains("Key ids in this file"))
        #expect(world.stdout.contains(FakeSealKeys.keyId))
        // The export wrote its installation log entry with the file's SHA-384.
        let noted = world.daemon.logFake.withLock { $0.noted }
        let data = try Data(contentsOf: URL(fileURLWithPath: world.working + "/out.jsonl"))
        #expect(noted.map(\.fileSha384) == [LogExportFile.sha384(data)])
        #expect(noted.map(\.runId) == [FakeLogRun.runId])
        #expect(try await verifyFile(world) == 0)
        #expect(world.stdout.contains("Run \"\(FakeLogRun.runId)\": no fault, but nobody"))
    }

    @Test func aChangedLineIsFound() async throws {
        let world = try RunWorld()
        #expect(try await export(world) == 0)
        let path = world.working + "/out.jsonl"
        var lines = try String(contentsOfFile: path, encoding: .utf8).components(separatedBy: "\n")
        lines[2] = lines[2].replacingOccurrences(of: "\"e\"", with: "\"changed\"")
        try lines.joined(separator: "\n").write(toFile: path, atomically: true, encoding: .utf8)
        #expect(try await verifyFile(world) != 0)
        #expect(world.stdout.contains("FAILED"))
        #expect(world.stdout.contains("fault: "))
    }

    @Test func aFaultyRunIsRefusedWithoutForce() async throws {
        let world = try RunWorld()
        world.daemon.logFake.withLock { $0.tamper = true }
        #expect(try await export(world) != 0)
        #expect(world.stderr.contains("nothing was written"))
        #expect(!FileManager.default.fileExists(atPath: world.working + "/out.jsonl"))
        #expect(world.daemon.logFake.withLock { $0.noted }.isEmpty)
    }

    @Test func forceWritesTheFaultsIntoTheHeader() async throws {
        let world = try RunWorld()
        world.daemon.logFake.withLock { $0.tamper = true }
        #expect(try await export(world, ["--force"]) == 0)
        let first = try String(contentsOfFile: world.working + "/out.jsonl", encoding: .utf8)
            .components(separatedBy: "\n")[0]
        #expect(first.contains("\"faults\""))
        #expect(world.daemon.logFake.withLock { $0.noted }.count == 1)
        #expect(try await verifyFile(world) != 0)
    }

    @Test func anExistingFileIsNeverReplaced() async throws {
        let world = try RunWorld()
        try "keep".write(toFile: world.working + "/out.jsonl", atomically: true, encoding: .utf8)
        #expect(try await export(world) != 0)
        #expect(try String(contentsOfFile: world.working + "/out.jsonl", encoding: .utf8) == "keep")
        #expect(world.daemon.logFake.withLock { $0.noted }.isEmpty)
    }

    @Test func otelProjectionRowsCarryTheKeys() async throws {
        let world = try RunWorld()
        #expect(try await export(world, ["--format", "otel"]) == 0)
        let rows = try String(contentsOfFile: world.working + "/out.jsonl", encoding: .utf8)
            .split(separator: "\n")
        #expect(rows.count == 4)
        #expect(rows[0].contains("\"run_id\""))
    }

    @Test func verifyAsksTheDaemonForARun() async throws {
        let world = try RunWorld()
        let command = try #require(
            try AviaryCommand.parseAsRoot(["verify", FakeLogRun.runId]) as? VerifyCommand)
        #expect(await command.perform(in: world.context, services: world.services()) == 0)
        #expect(world.stdout.contains("ok"))
        world.daemon.logFake.withLock { $0.tamper = true }
        #expect(await command.perform(in: world.context, services: world.services()) != 0)
        #expect(world.stdout.contains("FAILED"))
    }

    @Test func aFileThatIsNotAnExportIsRefused() async throws {
        let world = try RunWorld()
        try "{}\n".write(toFile: world.working + "/bad.jsonl", atomically: true, encoding: .utf8)
        #expect(try await verifyFile(world, "bad.jsonl") != 0)
        #expect(world.stderr.contains("not an export file"))
    }

    @Test func aWrongPolicyIsUsage() async throws {
        let world = try RunWorld()
        let command = try #require(
            try AviaryCommand.parseAsRoot(["verify", "--policy", "x"]) as? VerifyCommand)
        #expect(await command.perform(in: world.context, services: world.services()) == 64)
    }

    // A file cut after its third record, with its seals gone and the
    // header changed to "live", is not ok.
    @Test func aCutFileIsNotOkWhateverItsHeaderSays() async throws {
        let world = try RunWorld()
        #expect(try await export(world) == 0)
        let path = world.working + "/out.jsonl"
        let lines = try String(contentsOfFile: path, encoding: .utf8).components(separatedBy: "\n")
        let header = lines[0].replacingOccurrences(of: "\"records\":4", with: "\"records\":3")
            .replacingOccurrences(of: "\"live\":false", with: "\"live\":true")
        let keys = lines.filter { $0.contains("aviary-key/v1") }
        let cut = ([header] + lines[1...3] + keys).joined(separator: "\n") + "\n"
        try cut.write(toFile: path, atomically: true, encoding: .utf8)
        #expect(try await verifyFile(world) != 0)
        #expect(world.stdout.contains("FAILED"))
        #expect(world.stdout.contains("unsealed-tail"))
    }

    // A header with no records, or a wrong count, is a message, not a crash.
    @Test func aHeaderWithNoRecordsOrAWrongCountIsRefused() async throws {
        let world = try RunWorld()
        for count in [0, 9] {
            let text =
                "{\"schema\":\"aviary-export/v1\",\"device_id\":\"d\","
                + "\"run_id\":\"r\",\"records\":\(count)}\n"
            let name = "h\(count).jsonl"
            try text.write(toFile: world.working + "/" + name, atomically: true, encoding: .utf8)
            #expect(try await verifyFile(world, name) != 0)
        }
        #expect(world.stderr.contains("fewer"))
    }

    // The export asks the daemon for a fresh seal, and a live run needs --force.
    @Test func theExportAsksForASealAndALiveRunNeedsForce() async throws {
        let world = try RunWorld()
        #expect(try await export(world) == 0)
        #expect(world.daemon.logFake.withLock { $0.exportRequests }.last?.seal == true)
        world.daemon.logFake.withLock { $0.live = true }
        #expect(try await export(world, [], file: "live.jsonl") != 0)
        #expect(world.stderr.contains("still live"))
        #expect(try await export(world, ["--force"], file: "live2.jsonl") == 0)
        let first = try String(contentsOfFile: world.working + "/live2.jsonl", encoding: .utf8)
            .components(separatedBy: "\n")[0]
        #expect(first.contains("live at export"))
    }

    // With a daemon, the file's key ids are held against this Mac's.
    @Test func theFileKeysAreHeldAgainstTheMacsKeys() async throws {
        let world = try RunWorld()
        #expect(try await export(world) == 0)
        let command = try #require(
            try AviaryCommand.parseAsRoot(["verify", "--file", "out.jsonl"]) as? VerifyCommand)
        #expect(await command.perform(in: world.context, services: world.services()) == 0)
        #expect(world.stdout.contains("the keys match this Mac"))
        let pinned = try #require(
            try AviaryCommand.parseAsRoot(
                ["verify", "--file", "out.jsonl", "--key", "sha384:00"]) as? VerifyCommand)
        #expect(await pinned.perform(in: world.context, services: world.services()) != 0)
        #expect(world.stdout.contains("NOT the ones you named"))
    }

    // A damaged record travels as a marker under --force, and the file fails.
    @Test func aRecordWithoutBytesIsAMarkerUnderForce() async throws {
        let world = try RunWorld()
        world.daemon.logFake.withLock { $0.dropBytes = true }
        #expect(try await export(world) != 0)
        #expect(try await export(world, ["--force"]) == 0)
        let text = try String(contentsOfFile: world.working + "/out.jsonl", encoding: .utf8)
        #expect(text.contains("aviary-missing/v1") && text.contains("damaged_records"))
        #expect(try await verifyFile(world) != 0)
    }

    // With no runs, the installation log is still checked.
    @Test func theInstallLogIsCheckedWhenThereAreNoRuns() async throws {
        let world = try RunWorld()
        world.daemon.logFake.withLock { $0.brokenInstallNoRuns = true }
        let command = try #require(try AviaryCommand.parseAsRoot(["verify"]) as? VerifyCommand)
        #expect(await command.perform(in: world.context, services: world.services()) != 0)
        #expect(world.stdout.contains("Installation log: FAILED"))
    }
}
