import AviaryKit
import AviaryTestSupport
import Foundation
import Synchronization
import Testing

@testable import aviary

/// What `run --task` says and does when something on the way goes wrong.
@Suite(.ownThreads) struct TaskRunEndTests {
    private typealias Base = TaskRunTests

    /// Records when the command stopped catching signals.
    private final class WatchedSignals: SessionSignalSource, @unchecked Sendable {
        let stops = Mutex(0)
        func start(_ deliver: @escaping @Sendable (SessionSignal) -> Void) {}
        func stop() { stops.withLock { $0 += 1 } }
    }

    // MARK: A signal and a limit while the result is printed

    @Test(arguments: [("changeSets", "json"), ("changeSets", "patch"), ("fileDiff", "patch")])
    func aSilentDaemonDoesNotHoldTheOutput(silent: String, form: String) async throws {
        let world = try Base.world(Base.done())
        try Base.setChanges(world, [PatchWriterTests.row("a", .added)])
        world.daemon.changes.withLock { $0.silent = [silent] }
        let signals = WatchedSignals()
        let status = try await Base.run(world, ["run", "--task", "x", "--output", form]) {
            $0.changesTimeout = 0.3
            $0.signals = { signals }
        }
        #expect(status == ExitStatus.failure)
        #expect(world.stderr.contains("aviary review run_01"), "\(world.stderr)")
        // Control-C had its default action before the first question about the changes.
        #expect(signals.stops.withLock { $0 } >= 1)
    }

    /// T.13: at the limit the connection is closed too, which ends the call with an error of its own.
    /// The limit must be what is reported, or the person is not told that the changes are kept.
    @Test func theLimitIsReportedAndNotTheClosedConnection() async throws {
        let world = try Base.world(Base.done())
        world.daemon.changes.withLock { $0.silent = ["changeSets"] }
        for _ in 0..<200 {
            let connection = world.daemon.connection()
            await #expect(throws: DaemonCall.timedOut) {
                try await DaemonCall.within(0.001, closing: connection) {
                    try await connection.changeSets(runId: "run_01")
                }
            }
        }
    }

    /// Half a patch applies like a whole one, and a pipe hides the status: all of it or nothing.
    @Test(arguments: ["fails", "silent", "too large", "whole"])
    func aPatchIsPrintedWholeOrNotAtAll(second: String) async throws {
        let world = try Base.world(Base.done())
        var diffs = ["a": PatchWriterTests.added("a", ["x\n"])]
        if second != "fails" { diffs["b"] = PatchWriterTests.added("b", ["y\n"]) }
        try Base.setChanges(
            world, [PatchWriterTests.row("a", .added), PatchWriterTests.row("b", .added)], diffs)
        if second == "silent" { world.daemon.changes.withLock { $0.silentPaths = ["b"] } }
        let status = try await Base.run(world, ["run", "--task", "x", "--output", "patch"]) {
            if second == "silent" { $0.changesTimeout = 1 }
            // Room for the first file and not for both.
            if second == "too large" { $0.maxPatchBytes = 120 }
        }
        if second == "whole" {
            #expect(status == 0)
            #expect(world.stdout.contains("+++ b/a\n") && world.stdout.contains("+++ b/b\n"))
        } else {
            #expect(status == ExitStatus.failure)
            #expect(world.stdout.isEmpty)
            #expect(world.stderr.contains("aviary review run_01"))
        }
    }

    /// The catching of signals ends before anything of the result is asked for or printed.
    @Test func signalsAreLeftAloneWhileTheResultIsPrinted() async throws {
        final class Order: SessionSignalSource, @unchecked Sendable {
            let world: RunWorld
            let askedAtStop = Mutex<Int?>(nil)
            init(_ world: RunWorld) { self.world = world }
            func start(_ deliver: @escaping @Sendable (SessionSignal) -> Void) {}
            func stop() {
                let asked = world.daemon.changes.withLock { $0.asked.count }
                askedAtStop.withLock { $0 = $0 ?? asked }
            }
        }
        let world = try Base.world(Base.done())
        try Base.setChanges(world, [])
        let order = Order(world)
        #expect(
            try await Base.run(world, ["run", "--task", "x", "--output", "json"]) {
                $0.signals = { order }
            } == 0)
        #expect(order.askedAtStop.withLock { $0 } == 0)
        #expect(world.daemon.changes.withLock { $0.asked.count } == 1)
    }

    // MARK: Why it ended

    /// Security: notes and reason can hold words of the guest, so no escape sequence passes.
    @Test func theNotesAndTheReasonAreTold() async throws {
        for form in ["text", "json"] {
            let world = try Base.world(RunResult(endReason: .failed), state: .failed)
            world.daemon.state.withLock {
                $0.taskResult?.failureReason =
                    "The VM stopped\u{1B}[2J while the agent was running."
                $0.notes = ["The agent's state was not saved\u{9B}."]
            }
            #expect(
                try await Base.run(world, ["run", "--task", "x", "--output", form])
                    == ExitStatus.failure)
            #expect(world.stderr.contains("reason: The VM stopped while the agent was running."))
            #expect(world.stderr.contains("The agent's state was not saved."))
            #expect(!world.stderr.unicodeScalars.contains { $0 == "\u{1B}" || $0 == "\u{9B}" })
            guard form == "json" else { continue }
            let members = try Base.json(world)
            #expect((members["failureReason"] as? String)?.contains("The VM stopped") == true)
            #expect((members["notes"] as? [String])?.count == 1)
            #expect(!world.stdout.unicodeScalars.contains { $0 == "\u{1B}" || $0 == "\u{9B}" })
        }
    }

    // MARK: A paused run

    @Test func aPauseIsToldOnceAndSoIsItsEnd() async throws {
        let world = try Base.world(Base.done(), running: 0)
        world.daemon.state.withLock {
            $0.states = [.running, .paused, .paused, .running, .running]
            $0.pauseReason = .lowDisk
        }
        #expect(try await Base.run(world, ["run", "--task", "x"]) == 0)
        let lines = world.stderr.split(separator: "\n").filter { $0.contains("run_01") }
        #expect(lines.filter { $0.contains("is paused") }.count == 1)
        #expect(lines.filter { $0.hasSuffix("run run_01 goes on") }.count == 1)
        #expect(world.stderr.contains("the Mac has too little free disk space"))

        #expect(world.stderr.contains("Its time limit goes on counting."))

        // Time the Mac sleeps does not count.
        let asleep = try Base.world(Base.done(), running: 0)
        asleep.daemon.state.withLock {
            $0.states = [.paused]
            $0.pauseReason = .macSleep
        }
        #expect(try await Base.run(asleep, ["run", "--task", "x"]) == 0)
        #expect(asleep.stderr.contains("is paused: the Mac sleeps.\n"))
        #expect(!asleep.stderr.contains("counting"))

        let quiet = try Base.world(Base.done(), running: 3)
        #expect(try await Base.run(quiet, ["run", "--task", "x"]) == 0)
        #expect(!quiet.stderr.contains("paused") && !quiet.stderr.contains("goes on"))
    }

    // MARK: The connection

    /// The connection breaks while the task goes on, and a new one finds the run again.
    @Test func aBrokenConnectionFindsTheRunAgain() async throws {
        let world = try Base.world(Base.done(), running: 2)
        world.daemon.state.withLock { $0.failingGetRuns = TaskRun.maxFailures - 1 }
        #expect(try await Base.run(world, ["run", "--task", "x"]) == 0)
        #expect(world.stdout == "All done\n")
        #expect(world.connections.withLock { $0 } == TaskRun.maxFailures)
        #expect(world.daemon.state.withLock { $0.requests }.count == 1)
    }

    /// Negative: the person quit Aviary, so a waiting task does not open it again.
    @Test func theAppIsNotOpenedAgain() async throws {
        let world = try Base.world(Base.done())
        world.daemon.state.withLock { $0.failingGetRuns = .max }
        let gone = world.launcher(reachable: false, mode: .openApp)
        var launcher = world.launcher(mode: .openApp)
        let first = launcher.makeConnection
        let made = Mutex(0)
        let opened = Mutex(0)
        // The daemon is there until the run has started, so a slow machine changes nothing.
        let started = { @Sendable in !world.daemon.state.withLock { $0.requests }.isEmpty }
        launcher.openApp = { if started() { opened.withLock { $0 += 1 } } }
        launcher.makeConnection = { () throws(AviaryError) -> DaemonConnection in
            guard started() else { return try first() }
            made.withLock { $0 += 1 }
            let closed = try gone.makeConnection()
            // Closed at once, so its `hello` fails without a wait.
            closed.close()
            return closed
        }
        launcher.wait = 5
        let given = launcher
        #expect(
            try await Base.run(world, ["run", "--task", "x"]) { $0.launcher = given }
                == RunExit.unavailable)
        #expect(started())
        #expect(opened.withLock { $0 } == 0)
        #expect(made.withLock { $0 } > 1)
    }

    // MARK: A cut output

    @Test func whatWasCutIsTold() async throws {
        let cut = try Base.world(
            RunResult(
                exitStatus: 0, endReason: .exited, lastMessage: "start", droppedOutputBytes: 12,
                messageCut: true))
        #expect(try await Base.run(cut, ["run", "--task", "x"]) == 0)
        #expect(cut.stderr.contains("longer than 256 KiB") && cut.stderr.contains("12 bytes"))

        let unknown = RunResult(
            exitStatus: 0, endReason: .exited, droppedOutputBytes: 99, isUnknown: true)
        let world = try Base.world(unknown)
        try Base.setChanges(world, [])
        #expect(try await Base.run(world, ["run", "--task", "x", "--output", "json"]) == 1)
        #expect(world.stderr.contains("not known whether the task succeeded"))
        #expect(world.stderr.contains("ended with an unknown result"))
        let members = try Base.json(world)
        #expect(members["isError"] is NSNull)
        #expect(members["droppedOutputBytes"] as? Int == 99)

        let lost = try Base.world(RunResult(exitStatus: 0, endReason: .exited, isUnknown: true))
        #expect(try await Base.run(lost, ["run", "--task", "x"]) == 1)
        #expect(lost.stderr.contains("was not stored"))
    }

    // MARK: attach

    /// Security negative test: no byte, size or signal goes from this terminal to a task.
    @Test(arguments: [(SessionSignal.interrupt, Int32(0)), (.terminate, 143)])
    func attachToATaskShowsItsOutputOnly(signal: SessionSignal, status: Int32) async throws {
        let world = try RunWorld()
        let received = Mutex<[UInt8]>([])
        let ended = Mutex(false)
        world.daemon.state.withLock {
            $0.finalState = .running
            $0.interaction = .nobody
            $0.script = { fd in
                _ = TerminalSession.writeAll(fd, encode(.data(Array("{}\n".utf8))))
                var buffer = [UInt8](repeating: 0, count: 64)
                while true {
                    let count = read(fd, &buffer, buffer.count)
                    if count <= 0 { break }
                    received.withLock { $0 += buffer[..<count] }
                }
                close(fd)
                ended.withLock { $0 = true }
            }
        }
        let attach = try #require(
            try AviaryCommand.parseAsRoot(["attach", "run_01"]) as? AttachCommand)
        let input = Pair.pipePair()
        _ = "rm -rf\n".withCString { write(input.b, $0, strlen($0)) }
        close(input.b)
        defer { close(input.a) }
        let source = FakeSignalSource()
        var services = world.services()
        services.standard.input = input.a
        services.signals = { source }
        let sender = Task.detached {
            await source.sendWhenStarted(.windowChange)
            // The person leaves once the output is there.
            var shown = pollfd(fd: world.stdoutPipe.a, events: Int16(POLLIN), revents: 0)
            while poll(&shown, 1, 0) == 0, !Task.isCancelled {
                await steadyPause(.milliseconds(5))
            }
            await source.sendWhenStarted(signal)
        }
        #expect(await attach.perform(in: world.context, services: services) == status)
        await sender.value
        for _ in 0..<500 where !ended.withLock({ $0 }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(received.withLock { $0 }.isEmpty)
        #expect(world.daemon.state.withLock { $0.stopped }.isEmpty)
        #expect(String(decoding: world.sessionOutput(), as: UTF8.self) == "{}\n")
        #expect(world.stderr.contains("a task: nobody can type here."))
    }
}
