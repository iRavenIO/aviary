import AviaryKit
import Foundation
import Testing

@testable import aviary

extension RunWorld {
    /// Parses `aviary access <arguments>` and runs it against the fake daemon.
    func access(_ arguments: [String], reachable: Bool = true) async throws -> Int32 {
        let command = try AviaryCommand.parseAsRoot(["access"] + arguments)
        let services = AccessServices(launcher: launcher(reachable: reachable))
        if let list = command as? AccessCommand.List {
            return await list.perform(in: context, services: services)
        }
        if let answer = command as? AccessCommand.Answer {
            return await answer.perform(in: context, services: services)
        }
        Issue.record("not an access command")
        return -1
    }
}

@Suite struct AccessCommandTests {
    static func request(
        _ id: String, run: String = "run_1", target: String = "example.com", port: Int? = 443,
        reason: String? = "I need the docs."
    ) -> AccessRequest {
        AccessRequest(
            id: id, runId: run, kind: .host, target: target, port: port, reason: reason,
            source: .agent, raisedAt: 1)
    }

    @Test func listShowsEachOpenRequest() async throws {
        let world = try RunWorld()
        world.daemon.access.withLock {
            $0.open = [Self.request("req-1"), Self.request("req-2", run: "run_2")]
        }
        #expect(try await world.access(["list"]) == 0)
        #expect(world.stdout.contains("req-1"))
        #expect(world.stdout.contains("req-2"))
        #expect(world.stdout.contains("example.com:443"))
        #expect(world.stdout.contains("\"I need the docs.\""))
    }

    @Test func listFiltersByRunAndSaysWhenNothingIsOpen() async throws {
        let world = try RunWorld()
        world.daemon.access.withLock { $0.open = [Self.request("req-1")] }
        #expect(try await world.access(["list", "--run", "run_9"]) == 0)
        #expect(world.stdout.contains("No open access requests."))
        #expect(world.daemon.access.withLock { $0.asked.last?.runId } == "run_9")
    }

    @Test func listCleansTheAgentsText() async throws {
        let world = try RunWorld()
        world.daemon.access.withLock {
            $0.open = [
                Self.request(
                    "req-1", target: "ex\u{1B}[31mample.com",
                    reason: "go\u{1B}[2Jod\u{07}\nAviary: fake")
            ]
        }
        #expect(try await world.access(["list"]) == 0)
        #expect(!world.stdout.contains("\u{1B}"))
        #expect(!world.stdout.contains("\u{07}"))
        #expect(world.stdout.split(separator: "\n").count == 2)
    }

    @Test func answerFindsTheRunAndSendsTheAnswer() async throws {
        let world = try RunWorld()
        world.daemon.access.withLock { $0.open = [Self.request("req-1", run: "run_7")] }
        #expect(try await world.access(["answer", "req-1", "session"]) == 0)
        let sent = world.daemon.access.withLock { $0.answers }
        #expect(sent == [AnswerAccessRequestRequest(runId: "run_7", id: "req-1", answer: .session)])
        #expect(world.stdout.contains("Answered session"))
    }

    @Test func answerWithRunSkipsTheLookup() async throws {
        let world = try RunWorld()
        world.daemon.access.withLock { $0.open = [Self.request("req-1", run: "run_7")] }
        #expect(try await world.access(["answer", "req-1", "deny", "--run", "run_7"]) == 0)
        #expect(world.daemon.access.withLock { $0.asked.isEmpty })
    }

    static func root(_ id: String, run: String = "run_1") -> AccessRequest {
        AccessRequest(
            id: id, runId: run, kind: .root, target: AccessRequest.rootTarget,
            reason: "apt-get install -y jq", source: .agent, raisedAt: 1)
    }

    /// The list shows the kind root and the command.
    @Test func listShowsARootRequestWithItsCommand() async throws {
        let world = try RunWorld()
        world.daemon.access.withLock { $0.open = [Self.root("req-r")] }
        #expect(try await world.access(["list"]) == 0)
        let row = try #require(world.stdout.split(separator: "\n").first { $0.contains("req-r") })
        #expect(row.contains(" root "))
        #expect(row.contains("\"apt-get install -y jq\""))
    }

    /// Security negative test: `project` on a root request is refused before it is
    /// sent, with or without `--run`.
    @Test(arguments: [[String](), ["--run", "run_1"]])
    func projectOnARootRequestIsRefused(_ extra: [String]) async throws {
        let world = try RunWorld()
        world.daemon.access.withLock { $0.open = [Self.root("req-r")] }
        #expect(try await world.access(["answer", "req-r", "project"] + extra) == 64)
        #expect(world.stderr.contains("a root request can't be answered project"))
        #expect(world.daemon.access.withLock { $0.answers.isEmpty })
        #expect(try await world.access(["answer", "req-r", "once"] + extra) == 0)
        #expect(world.daemon.access.withLock { $0.answers.map(\.answer) } == [.once])
    }

    static func ssh(_ id: String) -> AccessRequest {
        AccessRequest(
            id: id, runId: "run_1", kind: .ssh, target: "me\u{200B}@laptop",
            reason: "github.com (SHA256:abc)", source: .agent, raisedAt: 1)
    }

    /// The key and the server, with invisible characters shown, and no project answer.
    @Test func anSSHRequestIsListedAndNeverAnsweredProject() async throws {
        let world = try RunWorld()
        world.daemon.access.withLock { $0.open = [Self.ssh("req-s")] }
        #expect(try await world.access(["list"]) == 0)
        #expect(world.stdout.contains("me\\u{200B}@laptop"))
        #expect(world.stdout.contains("\"github.com (SHA256:abc)\""))
        #expect(world.stdout.contains("The key stays on this Mac."))
        #expect(try await world.access(["answer", "req-s", "project"]) == 64)
        #expect(world.stderr.contains("an ssh request can't be answered project"))
        #expect(world.daemon.access.withLock { $0.answers.isEmpty })
        #expect(try await world.access(["answer", "req-s", "once"]) == 0)
        #expect(world.daemon.access.withLock { $0.answers.map(\.answer) } == [.once])
    }

    @Test func anUnknownRequestIsNotFound() async throws {
        let world = try RunWorld()
        #expect(try await world.access(["answer", "nope", "once"]) == 64)
        #expect(world.stderr.contains("no open access request"))
        #expect(world.daemon.access.withLock { $0.answers.isEmpty })
        // With a run, the daemon says it is gone.
        #expect(try await world.access(["answer", "nope", "once", "--run", "run_1"]) == 64)
    }

    @Test func aBadAnswerIsUsageAndNeverReachesTheDaemon() async throws {
        let world = try RunWorld()
        world.daemon.access.withLock { $0.open = [Self.request("req-1")] }
        #expect(try await world.access(["answer", "req-1", "always"]) == 64)
        #expect(try await world.access(["answer", "bad id", "once"]) == 64)
        #expect(world.daemon.access.withLock { $0.answers.isEmpty && $0.asked.isEmpty })
    }

    @Test func noDaemonIsUnavailable() async throws {
        let world = try RunWorld()
        #expect(try await world.access(["list"], reachable: false) == 75)
    }
}
