import AviaryKit
import Foundation
import Synchronization
import Testing

@testable import aviary

private let runId = "run_01ARZ3NDEKTSV4RRFFQ69G5FAV"

private func event(_ id: Int, summary: String = "step") -> Event {
    Event(
        runId: RunID(rawValue: runId)!, id: id, ts: 1_779_999_000 * 1_000_000, kind: .tool,
        source: .hostGateway, trust: .host, summary: summary, status: .ok, attrs: nil)
}

@Suite(.serialized) struct ActivityFollowTests {
    private func run(
        _ world: RunWorld, _ arguments: [String], pageSize: Int = 2,
        pause: @escaping @Sendable () async -> Void = {}
    ) async throws -> Int32 {
        let command = try #require(
            try AviaryCommand.parseAsRoot(arguments) as? ActivityCommand)
        let services = ListServices(
            launcher: world.launcher(), now: { Date(timeIntervalSince1970: 1_780_000_000) },
            timeZone: TimeZone(identifier: "UTC")!)
        return await command.perform(
            in: world.context, services: services, pageSize: pageSize, pause: pause)
    }

    @Test func threePagesGiveThreeFlushesInOrderWithoutADuplicate() async throws {
        let world = try RunWorld()
        world.daemon.eventsFake.withLock {
            $0.events[runId] = (1...6).map { event($0) }
            $0.runState = .completed
        }
        let status = try await run(world, ["activity", "--run", runId, "--json", "--follow"])
        #expect(status == 0)
        let lines = world.stdout.split(separator: "\n").map(String.init)
        #expect(lines.count == 6)
        let ids = try lines.map {
            try #require(
                try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])["id"]
                as? Int
        }
        #expect(ids == [1, 2, 3, 4, 5, 6])
        let asked = world.daemon.eventsFake.withLock { $0.asked.map(\.afterId) }
        #expect(asked == [0, 2, 4, 6])
    }

    @Test func aRunningRunIsPolledUntilItEnds() async throws {
        let world = try RunWorld()
        world.daemon.eventsFake.withLock {
            $0.events[runId] = [event(1)]
            $0.runState = .running
        }
        let pauses = Mutex(0)
        let daemon = world.daemon
        let status = try await run(world, ["activity", "--run", runId, "--json", "--follow"]) {
            let count = pauses.withLock { n -> Int in
                n += 1
                return n
            }
            daemon.eventsFake.withLock {
                if count == 1 { $0.events[runId, default: []].append(event(2)) }
                if count == 2 { $0.runState = .completed }
            }
        }
        #expect(status == 0)
        #expect(world.stdout.split(separator: "\n").count == 2)
        #expect(pauses.withLock { $0 } == 2)
    }

    @Test func followNeedsRunAndJson() async throws {
        for arguments in [
            ["activity", "--follow", "--json"], ["activity", "--run", runId, "--follow"],
        ] {
            let world = try RunWorld()
            #expect(try await run(world, arguments) == ExitStatus.usage)
            #expect(world.stderr == "aviary: --follow needs --run and --json.\n")
            #expect(world.stdout.isEmpty)
        }
    }
}
