import AviaryKit
import AviaryTestSupport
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

@Suite(.serialized, .ownThreads) struct AttachCommandTests {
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

    /// At a terminal, `attach` and `run -i` print the detach key once. Ctrl-] then closes
    /// only this terminal: no frame for it, no stop, exit 0, and the run id with the commands to
    /// attach again and to stop.
    @Test(arguments: [["attach", "run-1"], ["run", "-i", "--prompt", "hello"]])
    func theDetachKeyLeavesTheRunGoing(arguments: [String]) async throws {
        let world = try RunWorld()
        let received = Mutex<[UInt8]>([])
        world.daemon.state.withLock {
            $0.finalState = .running
            $0.script = { fd in
                var buffer = [UInt8](repeating: 0, count: 4096)
                while true {
                    let count = read(fd, &buffer, buffer.count)
                    if count <= 0 { break }
                    received.withLock { $0 += buffer[0..<count] }
                }
                close(fd)
            }
        }
        let tty = Pair.pty()
        defer { closeAll([tty.a, tty.b]) }
        var services = world.services()
        services.standard.input = tty.b
        let master = tty.a
        let slave = tty.b
        Thread.detachNewThread {
            // Raw mode first: a terminal in line mode would hold the byte for a newline.
            _ = waitFor {
                var t = termios()
                tcgetattr(slave, &t)
                return t.c_lflag & tcflag_t(ICANON) == 0
            }
            _ = TerminalSession.writeAll(master, [0x03, 0x1D])
        }
        let command = try AviaryCommand.parseAsRoot(arguments)
        let status: Int32
        switch command {
        case let attach as AttachCommand:
            status = await attach.perform(in: world.context, services: services)
        case let run as RunCommand:
            status = await run.perform(in: world.context, services: services)
        default:
            Issue.record("not a run command")
            return
        }
        #expect(status == 0)
        let hint = world.stderr.components(separatedBy: "press Ctrl-] to detach").count - 1
        #expect(hint == 1)
        #expect(world.stderr.contains("goes on"))
        // The fake daemon starts every run as `run_01`.
        let id = arguments[0] == "attach" ? "run-1" : "run_01"
        #expect(world.stderr.contains("run " + id + " goes on"))
        #expect(world.stderr.contains("aviary attach " + id))
        #expect(world.stderr.contains("aviary stop " + id))
        #expect(world.daemon.state.withLock { $0.stopped }.isEmpty)
        usleep(200_000)
        let sent = frames(received.withLock { $0 }, .toGuest)
        let data = sent.flatMap { (f: TerminalFrame) -> [UInt8] in
            if case .data(let d) = f { d } else { [] }
        }
        #expect(data == [0x03])
        #expect(!sent.contains(.endOfInput))
        #expect(!sent.contains { if case .signal = $0 { true } else { false } })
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
