import AviaryKit
import Foundation
import Synchronization
import Testing

@testable import aviary

extension RunWorld {
    func attach(_ id: String = "run-1") async throws -> Int32 {
        let command = try AviaryCommand.parseAsRoot(["attach", id])
        let attach = try #require(command as? AttachCommand)
        // An attached terminal leaves when its input ends, so the input stays open here.
        let input = Pair.pipePair()
        defer { closeAll([input.a, input.b]) }
        var services = services()
        services.standard.input = input.a
        return await attach.perform(in: context, services: services)
    }
}

@Suite(.serialized) struct AttachCommandTests {
    @Test func parsesTheRunId() throws {
        let command = try AviaryCommand.parseAsRoot(["attach", "run-7"])
        #expect((command as? AttachCommand)?.runId == "run-7")
    }

    @Test func noRunIdIsAUsageError() {
        #expect(throws: (any Error).self) { try AviaryCommand.parseAsRoot(["attach"]) }
    }

    @Test func anImplausibleIdIsRefusedBeforeTheDaemon() async throws {
        let world = try RunWorld()
        #expect(try await world.attach("a b") == 64)
        #expect(world.daemon.state.withLock { $0.attached }.isEmpty)
    }

    @Test func theAgentsCodeIsTheExitStatus() async throws {
        let world = try RunWorld()
        world.daemon.state.withLock {
            $0.finalState = .completed
            $0.script = { fd in
                _ = TerminalSession.writeAll(fd, encode(.data(Array("hi\n".utf8))))
                _ = TerminalSession.writeAll(fd, encode(.exit(code: 3, signal: 0)))
                close(fd)
            }
        }
        #expect(try await world.attach() == 3)
        #expect(world.daemon.state.withLock { $0.attached } == ["run-1"])
        #expect(String(decoding: world.sessionOutput(), as: UTF8.self) == "hi\n")
        #expect(world.stderr.contains("finished in"))
    }

    @Test func theEndOfInputDetachesWithoutEndingTheRun() async throws {
        let world = try RunWorld()
        let command = try AviaryCommand.parseAsRoot(["attach", "run-1"])
        let attach = try #require(command as? AttachCommand)
        let received = Mutex<[UInt8]>([])
        world.daemon.state.withLock {
            $0.finalState = .running
            $0.script = { fd in
                // The agent's side stays open; collect what the terminal sends until it closes.
                var buffer = [UInt8](repeating: 0, count: 4096)
                while true {
                    let count = read(fd, &buffer, buffer.count)
                    if count <= 0 { break }
                    received.withLock { $0 += buffer[0..<count] }
                }
                close(fd)
            }
        }
        // stdin of the world is already at its end.
        let status = await attach.perform(in: world.context, services: world.services())
        #expect(status == 0)
        #expect(world.stderr.contains("detached"))
        #expect(world.stderr.contains("the run goes on"))
        #expect(!world.stderr.contains("went away"))
        #expect(waitFor { world.daemon.state.withLock { $0.attached } == ["run-1"] })
        // Give the script time to see the close, then check that no frame arrived.
        usleep(200_000)
        #expect(frames(received.withLock { $0 }, .toGuest).isEmpty)
    }

    @Test func aStoppedRunExits130() async throws {
        let world = try RunWorld()
        world.daemon.state.withLock {
            $0.finalState = .interrupted
            $0.script = { close($0) }
        }
        #expect(try await world.attach() == 130)
        #expect(world.stderr.contains("stopped after"))
    }

    @Test(arguments: [
        (AviaryError.Code.invalidState, Int32(70)), (.capacity, 69), (.notFound, 64),
    ])
    func aRefusalIsASentenceWithTheRightStatus(code: AviaryError.Code, status: Int32) async throws {
        let world = try RunWorld()
        world.daemon.state.withLock { $0.attachError = AviaryError(code, message: "No can do.") }
        #expect(try await world.attach() == status)
        #expect(world.stderr.contains("No can do."))
    }

    @Test func aRefusalIsPrintedMadeSafe() async throws {
        let world = try RunWorld()
        world.daemon.state.withLock {
            $0.attachError = AviaryError(.invalidState, message: "bad\u{1B}[31m news")
        }
        _ = try await world.attach()
        #expect(!world.stderr.contains("\u{1B}"))
    }

    @Test func noDaemonGives75() async throws {
        let world = try RunWorld()
        let command = try AviaryCommand.parseAsRoot(["attach", "run-1"])
        let attach = try #require(command as? AttachCommand)
        let status = await attach.perform(
            in: world.context, services: world.services(world.launcher(reachable: false)))
        #expect(status == 75)
    }
}
