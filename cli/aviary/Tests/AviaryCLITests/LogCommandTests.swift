import AviaryKit
import Foundation
import Testing

@testable import aviary

/// L4-3: `aviary log reseal` prints how many seals it wrote.
@Suite struct LogCommandTests {
    @Test func resealPrintsTheCount() async throws {
        let world = try RunWorld()
        let command = try #require(
            try AviaryCommand.parseAsRoot(["log", "reseal"]) as? LogCommand.Reseal)
        // The fake skipped one run, so the command names it and fails.
        #expect(await command.perform(in: world.context, services: world.services()) != 0)
        #expect(world.stdout.contains("Wrote 3 seals."))
        #expect(world.stderr.contains("Not sealed: run run-bad: history changed: missing"))
    }

    // Security negative: `log keys` prints the daemon's key, and never an entry whose
    // key id is not its own key's.
    @Test func keysPrintsOnlyTrueKeyIds() async throws {
        let world = try RunWorld()
        let command = try #require(
            try AviaryCommand.parseAsRoot(["log", "keys"]) as? LogCommand.Keys)
        #expect(await command.perform(in: world.context, services: world.services()) == 0)
        #expect(world.stdout.contains("ecdsa-p384-sha384 \(FakeSealKeys.keyId)"))
        #expect(!world.stdout.contains("sha384:" + String(repeating: "0", count: 96)))
    }

    @Test func resealWithNoDaemonSaysSo() async throws {
        let world = try RunWorld()
        let command = try #require(
            try AviaryCommand.parseAsRoot(["log", "reseal"]) as? LogCommand.Reseal)
        let status = await command.perform(
            in: world.context, services: world.services(world.launcher(reachable: false)))
        #expect(status != 0)
        #expect(world.stderr.contains("not available"))
    }
}
