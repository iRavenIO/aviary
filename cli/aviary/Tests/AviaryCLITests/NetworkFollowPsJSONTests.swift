import AviaryKit
import Foundation
import Testing

@testable import aviary

private let runA = "run_01ARZ3NDEKTSV4RRFFQ69G5FAV"
private let baseTs: EpochMicroseconds = 1_779_999_000 * 1_000_000

private func netEvent(_ id: Int, kind: EventKind = .net, host: String = "a.example") -> Event {
    Event(
        runId: RunID(rawValue: runA)!, id: id, ts: baseTs + EpochMicroseconds(id),
        kind: kind, source: .hostGateway, trust: .host, summary: "GET \(host)\u{1B}[31m",
        status: .ok, attrs: .object(["host": .string(host)]))
}

extension RunWorld {
    /// Runs `aviary network ...` with a one millisecond poll.
    fileprivate func follow(_ arguments: [String]) async throws -> Int32 {
        let command = try AviaryCommand.parseAsRoot(arguments)
        guard let network = command as? NetworkCommand else {
            Issue.record("not the network command")
            return -1
        }
        let services = ListServices(
            launcher: launcher(), now: { Date(timeIntervalSince1970: 1_780_000_000) },
            timeZone: TimeZone(identifier: "UTC")!)
        return await network.perform(
            in: context, services: services, pollInterval: .milliseconds(1))
    }
}

@Suite struct NetworkFollowPsJSONTests {
    @Test func followPrintsOneLinePerEventInOrderWithoutDuplicates() async throws {
        let world = try RunWorld()
        // 1200 events: three pages of at most 500, one flush per event, ids ascending.
        let events = (1...1200).map { netEvent($0) }
        world.daemon.eventsFake.withLock {
            $0.events[runA] = events
            $0.runState = .completed
        }
        #expect(try await world.follow(["network", "--run", runA, "--json", "--follow"]) == 0)
        let lines = world.stdout.split(separator: "\n").map(String.init)
        #expect(lines.count == 1200)
        let ids = try lines.map { line -> Int in
            let object = try JSONSerialization.jsonObject(with: Data(line.utf8)) as! [String: Any]
            return object["id"] as! Int
        }
        #expect(ids == Array(1...1200))
        #expect(!world.stdout.contains("\u{1B}"))
        let asked = world.daemon.eventsFake.withLock { $0.asked }
        #expect(asked.count == 3)
        #expect(asked.map(\.afterId) == [0, 500, 1000])
        #expect(asked.allSatisfy { $0.kinds == AllEventsRequest.networkKinds })
    }

    @Test func followOfAnUnknownRunFailsWithTheDaemonsStatus() async throws {
        let world = try RunWorld()
        #expect(try await world.follow(["network", "--run", runA, "--json", "--follow"]) != 0)
        #expect(world.stdout.isEmpty)
    }

    @Test func followWithoutJsonOrRunIsAUsageError() async throws {
        let world = try RunWorld()
        #expect(try await world.follow(["network", "--run", runA, "--follow"]) == 64)
        #expect(try await world.follow(["network", "--json", "--follow"]) == 64)
        #expect(try await world.follow(["network", "--json", "--run", runA]) == 64)
        #expect(world.stdout.isEmpty)
        #expect(world.daemon.eventsFake.withLock { $0.asked.isEmpty })
    }

    @Test func psJsonPrintsOneObjectPerRun() async throws {
        let world = try RunWorld()
        world.daemon.state.withLock {
            var run = RunSummary(
                id: "run_01", projectId: "p", agentId: "claude-code", state: .running,
                cwd: "/x\u{1B}[2J", profile: "balanced")
            run.title = "Fix"
            run.startedAt = 1_779_999_000_000_000
            $0.runs = [run]
        }
        #expect(try await world.run(["ps", "--json"]) == 0)
        #expect(!world.stdout.contains("\u{1B}"))
        let list =
            try JSONSerialization.jsonObject(with: Data(world.stdout.utf8)) as! [[String: Any]]
        #expect(list.count == 1)
        #expect(list[0]["id"] as? String == "run_01")
        #expect(list[0]["name"] as? String == "Fix")
        #expect(list[0]["agent"] as? String == "claude-code")
        #expect(list[0]["project"] as? String == "p")
        #expect(list[0]["state"] as? String == "running")
        #expect(list[0]["started"] as? Int == 1_779_999_000_000_000)
    }

    @Test func psJsonWithNoRunsIsAnEmptyList() async throws {
        let world = try RunWorld()
        #expect(try await world.run(["ps", "--json"]) == 0)
        #expect(
            world.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "[\n\n]"
                || world.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "[]")
    }
}
