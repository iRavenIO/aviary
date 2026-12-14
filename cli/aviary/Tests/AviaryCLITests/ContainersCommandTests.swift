import AviaryKit
import Foundation
import Synchronization
import Testing

@testable import aviary

private let runId = "run_01ARZ3NDEKTSV4RRFFQ69G5FAV"

private func row(_ name: String, id: String = "abc123def4567890", state: ContainerState = .running)
    -> ContainerRow
{
    ContainerRow(
        id: id, name: name, image: "docker.io/library/redis:7", ports: "0.0.0.0:6379->6379/tcp",
        project: "shop", state: state, exitCode: state == .exited ? 2 : -1, startedAt: 0)
}

/// K8: `aviary containers` and `aviary containers logs`.
@Suite(.serialized) struct ContainersCommandTests {
    private func services(_ world: RunWorld) -> ListServices {
        ListServices(
            launcher: world.launcher(), now: { Date(timeIntervalSince1970: 1_780_000_000) },
            timeZone: TimeZone(identifier: "UTC")!)
    }

    private func list(_ world: RunWorld, _ arguments: [String]) async throws -> Int32 {
        let command = try #require(
            try AviaryCommand.parseAsRoot(arguments) as? ContainersCommand.List)
        return await command.perform(in: world.context, services: services(world))
    }

    private func logs(
        _ world: RunWorld, _ arguments: [String],
        pause: @escaping @Sendable () async -> Void = {},
        wait: @escaping @Sendable () async -> Void = {}
    ) async throws -> Int32 {
        let command = try #require(
            try AviaryCommand.parseAsRoot(arguments) as? ContainersCommand.Logs)
        return await command.perform(
            in: world.context, services: services(world), pause: pause, wait: wait)
    }

    @Test func theListIsATableWithCleanedNames() async throws {
        let world = try RunWorld()
        world.daemon.containerFake {
            $0 = ContainerFake()
            $0.containers = [row("web\u{1B}]0;owned\u{07}\u{202E}x"), row("db", state: .exited)]
        }
        #expect(try await list(world, ["containers", runId]) == ExitStatus.valid)
        let out = world.stdout
        #expect(out.contains("NAME"))
        #expect(out.contains("webx"))
        #expect(!out.contains("\u{1B}"))
        #expect(!out.contains("\u{202E}"))
        #expect(out.contains("exited (2)"))
        #expect(out.contains("abc123def456 "))
    }

    @Test func theListAsJSONKeepsTheValuesEscaped() async throws {
        let world = try RunWorld()
        world.daemon.containerFake {
            $0 = ContainerFake()
            $0.containers = [row("we\u{202E}b")]
        }
        #expect(try await list(world, ["containers", "list", runId, "--json"]) == 0)
        #expect(world.stdout.contains("\"supported\" : true"))
        #expect(world.stdout.contains("we\\u202eb"))
        #expect(!world.stdout.contains("\u{202E}"))
    }

    @Test func anEmptyListSaysSo() async throws {
        let world = try RunWorld()
        world.daemon.containerFake { $0 = ContainerFake() }
        #expect(try await list(world, ["containers", runId]) == 0)
        #expect(world.stdout == "No containers.\n")
    }

    @Test func anOlderImagePrintsOneLine() async throws {
        let world = try RunWorld()
        world.daemon.containerFake {
            $0 = ContainerFake()
            $0.supported = false
        }
        #expect(try await list(world, ["containers", runId]) == 0)
        #expect(world.stdout == ContainersCommand.unsupportedLine + "\n")
        let second = try RunWorld()
        second.daemon.containerFake {
            $0 = ContainerFake()
            $0.supported = false
        }
        #expect(try await logs(second, ["containers", "logs", runId, "web"]) == 0)
        #expect(second.stdout == ContainersCommand.unsupportedLine + "\n")
    }

    @Test func theLogIsPrintedLineByLineAndCleaned() async throws {
        let world = try RunWorld()
        world.daemon.containerFake {
            $0 = ContainerFake()
            $0.containers = [row("web")]
            $0.logs["abc123def4567890"] = Data("ready\n\u{1B}[2Jcleared\nlast".utf8)
        }
        #expect(try await logs(world, ["containers", "logs", runId, "web"]) == 0)
        #expect(world.stdout == "ready\ncleared\nlast\n")
        #expect(world.daemon.containerFake { $0.logAfters } == [0, 22, 22])
    }

    /// The VM run of K9: the daemon asks the VM for a log on the first call, so the first
    /// reads are empty. Without --follow the CLI waits for the log.
    @Test func withoutFollowTheFirstEmptyReadsAreWaitedOut() async throws {
        let world = try RunWorld()
        world.daemon.containerFake {
            $0 = ContainerFake()
            $0.containers = [row("web")]
            $0.logs["abc123def4567890"] = Data("GET / 200\n".utf8)
            $0.emptyReads = 3
        }
        let waits = Mutex(0)
        let status = try await logs(world, ["containers", "logs", runId, "web"]) {
        } wait: {
            waits.withLock { $0 += 1 }
        }
        #expect(status == 0)
        #expect(world.stdout == "GET / 200\n")
        // Three empty reads, the log, then one more wait for the rest.
        #expect(waits.withLock { $0 } == 4)
        #expect(world.daemon.containerFake { $0.logAfters } == [0, 0, 0, 0, 10, 10])
    }

    @Test func withoutFollowAnEmptyLogEndsAfterFiveSeconds() async throws {
        let world = try RunWorld()
        world.daemon.containerFake {
            $0 = ContainerFake()
            $0.containers = [row("web")]
        }
        let waits = Mutex(0)
        let status = try await logs(world, ["containers", "logs", runId, "web"]) {
        } wait: {
            waits.withLock { $0 += 1 }
        }
        #expect(status == 0)
        #expect(world.stdout.isEmpty)
        #expect(waits.withLock { $0 } == ContainersCommand.maxWaits)
    }

    @Test func aContainerIsFoundByTheStartOfItsId() async throws {
        let world = try RunWorld()
        world.daemon.containerFake {
            $0 = ContainerFake()
            $0.containers = [row("web")]
            $0.logs["abc123def4567890"] = Data("hi\n".utf8)
        }
        #expect(try await logs(world, ["containers", "logs", runId, "abc1"]) == 0)
        #expect(world.stdout == "hi\n")
    }

    @Test func anUnknownContainerIsRefused() async throws {
        let world = try RunWorld()
        world.daemon.containerFake {
            $0 = ContainerFake()
            $0.containers = [row("web")]
        }
        #expect(
            try await logs(world, ["containers", "logs", runId, "no\u{1B}[31mpe"])
                == ExitStatus.failure)
        #expect(world.stderr.contains("has no container nope."))
        #expect(world.stdout.isEmpty)
    }

    @Test func followPollsTheLogAndKeepsTheListAskedUntilTheContainerIsGone() async throws {
        let world = try RunWorld()
        let daemon = world.daemon
        daemon.containerFake {
            $0 = ContainerFake()
            $0.containers = [row("web")]
            $0.logs["abc123def4567890"] = Data("one\n".utf8)
        }
        let pauses = Mutex(0)
        let status = try await logs(world, ["containers", "logs", runId, "web", "--follow"]) {
            let count = pauses.withLock { n -> Int in
                n += 1
                return n
            }
            daemon.containerFake {
                if count == 1 { $0.logs["abc123def4567890"]?.append(Data("two\n".utf8)) }
                if count == 2 {
                    // The log began again: the daemon answers from the start, with `missed`.
                    $0.logs["abc123def4567890"] = Data("again\n".utf8)
                    $0.missOnce = ["abc123def4567890"]
                }
                if count == 9 { $0.containers = [] }
            }
        }
        #expect(status == 0)
        #expect(world.stdout == "one\ntwo\n" + ContainersCommand.gapLine + "\nagain\n")
        #expect(world.stderr.contains("the container web is gone."))
        // Ten pauses: the list is asked at the start and after the fifth and tenth.
        #expect(pauses.withLock { $0 } == 10)
        #expect(daemon.containerFake { $0.listCalls } == 3)
    }
}
