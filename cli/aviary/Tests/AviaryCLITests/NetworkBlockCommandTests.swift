import AviaryKit
import Foundation
import Testing

@testable import aviary

@Suite(.serialized) struct NetworkBlockCommandTests {
    private func perform(_ words: [String], world: RunWorld) async throws -> Int32 {
        let command = try AviaryCommand.parseAsRoot(["network"] + words)
        let services = world.services()
        switch command {
        case let block as NetworkCommand.Block:
            return await block.perform(in: world.context, services: services)
        case let unblock as NetworkCommand.Unblock:
            return await unblock.perform(in: world.context, services: services)
        default:
            Issue.record("not a block command")
            return -1
        }
    }

    private func rows(_ deny: [String]?) -> [RunSettingRow] {
        [
            RunSettingRow(
                key: "run.network.deny", value: deny?.joined(separator: ", "), values: deny,
                level: .project, savable: true, projectValues: deny)
        ]
    }

    @Test func blockAddsTheHostToTheProjectList() async throws {
        let world = try RunWorld()
        world.daemon.settings.withLock { $0.rows["r1"] = rows(["a.example"]) }
        let status = try await perform(["block", "r1", "*.tracker.example"], world: world)
        #expect(status == 0)
        let saved = world.daemon.settings.withLock { $0.saved }
        #expect(saved.count == 1)
        #expect(saved.first?.key == "run.network.deny")
        #expect(saved.first?.values == ["a.example", "*.tracker.example"])
        #expect(world.stdout.contains("from the next start"))
    }

    @Test func blockRefusesAWrongHostBeforeTheCall() async throws {
        let world = try RunWorld()
        world.daemon.settings.withLock { $0.rows["r1"] = rows(nil) }
        let status = try await perform(["block", "r1", "not a host"], world: world)
        #expect(status == ExitStatus.usage)
        #expect(world.daemon.settings.withLock { $0.saved }.isEmpty)
    }

    @Test func blockOfAKnownHostSavesNothing() async throws {
        let world = try RunWorld()
        world.daemon.settings.withLock { $0.rows["r1"] = rows(["a.example"]) }
        let status = try await perform(["block", "r1", "a.example"], world: world)
        #expect(status == 0)
        #expect(world.daemon.settings.withLock { $0.saved }.isEmpty)
    }

    @Test func unblockRemovesTheHostAndTheLastOneRemovesTheKey() async throws {
        let world = try RunWorld()
        world.daemon.settings.withLock { $0.rows["r1"] = rows(["a.example"]) }
        let status = try await perform(["unblock", "r1", "a.example"], world: world)
        #expect(status == 0)
        let saved = world.daemon.settings.withLock { $0.saved }
        #expect(saved.first?.values == nil)
        #expect(saved.first?.value == nil)
    }

    @Test func listFormStillParses() throws {
        #expect(try AviaryCommand.parseAsRoot(["network", "--blocked"]) is NetworkCommand)
    }
}
