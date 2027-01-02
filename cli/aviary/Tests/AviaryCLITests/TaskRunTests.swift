import AviaryKit
import Darwin
import Foundation
import Synchronization
import Testing

@testable import aviary

/// `aviary <agent> run --task`, with the fake daemon.
@Suite struct TaskRunTests {
    static func world(
        _ result: RunResult, state: RunState = .completed, running: Int = 1
    ) throws -> RunWorld {
        let world = try RunWorld()
        world.daemon.state.withLock {
            $0.finalState = state
            $0.runningAnswers = running
            $0.taskResult = RunResultReply(runId: "run_01", state: state, result: result)
        }
        return world
    }

    static func run(
        _ world: RunWorld, _ arguments: [String],
        change: (inout RunServices) -> Void = { _ in }
    ) async throws -> Int32 {
        var words = arguments
        if case .rewritten(let form) = AgentForm.rewrite(
            arguments, catalog: AgentCatalog.load(world.context))
        {
            words = form
        }
        let command = try #require(try AviaryCommand.parseAsRoot(words) as? RunCommand)
        var services = world.services()
        services.taskPoll = 0.01
        change(&services)
        return await command.perform(in: world.context, services: services)
    }

    static func done(_ message: String? = "All done") -> RunResult {
        RunResult(exitStatus: 0, endReason: .exited, lastMessage: message)
    }

    /// A change set of the run with `rows`.
    static func setChanges(
        _ world: RunWorld, _ rows: [ChangeRow], _ diffs: [String: FileDiffReply] = [:],
        incomplete: Bool = false
    ) throws {
        let id = RunID(ulid: ULID(value: 7))
        let set = ChangeSet(
            id: "c1", runId: id, checkpointN: 1, state: .pending,
            incomplete: incomplete, createdAt: 1)
        world.daemon.changes.withLock {
            $0.sets["run_01"] = [
                ChangeSetSummary(
                    changeSet: set, total: rows.count,
                    warning: incomplete ? ChangeSetWarning.incomplete : nil)
            ]
            $0.rows = rows
            $0.diffs = diffs
        }
    }

    // MARK: The request

    @Test func theRequestSaysThatNobodyIsThere() async throws {
        let world = try Self.world(Self.done())
        #expect(
            try await Self.run(world, ["claude-code", "run", "--task", "fix it", "--", "--x"]) == 0)
        let request = try #require(world.daemon.state.withLock { $0.requests }.first)
        #expect(request.interaction == .nobody)
        #expect(request.life == .task)
        #expect(request.prompt?.text == "fix it")
        #expect(request.arguments == ["--x"])
        #expect(request.detached == true)
        #expect(request.keepRunning == nil && request.restart == nil)
        // A run without the option is as before.
        let other = try Self.world(Self.done())
        _ = try await Self.run(other, ["run"])
        let plain = try #require(other.daemon.state.withLock { $0.requests }.first)
        #expect(plain.interaction == nil && plain.life == nil)
    }

    /// The option takes the next word, so a text may start with a dash.
    @Test(arguments: [["--task", "-fix it"], ["--task=-fix it"], ["--task", "--fix the build"]])
    func aTaskMayStartWithADash(arguments: [String]) async throws {
        let world = try Self.world(Self.done())
        #expect(try await Self.run(world, ["run"] + arguments + ["--output", "text"]) == 0)
        let request = try #require(world.daemon.state.withLock { $0.requests }.first)
        #expect(request.prompt?.text == (arguments.last ?? "").replacing("--task=", with: ""))
    }

    @Test func theTaskComesFromStandardInput() async throws {
        let world = try Self.world(Self.done())
        let pipe = Pair.pipePair()
        _ = "line one\n-two\n".withCString { write(pipe.b, $0, strlen($0)) }
        close(pipe.b)
        defer { close(pipe.a) }
        #expect(
            try await Self.run(
                world, ["run", "--task", "-"], change: { $0.standard.input = pipe.a })
                == 0)
        let request = try #require(world.daemon.state.withLock { $0.requests }.first)
        #expect(request.prompt?.text == "line one\n-two\n")
    }

    /// Security negative test: what stands on standard input is bounded and checked.
    @Test func aBadTaskIsRefusedBeforeTheDaemonIsAsked() async throws {
        let long = Data(repeating: 0x61, count: RunPrompt.maxBytes + 1)
        for (input, text) in [
            (Data(), "at least one word"), (Data(" \n".utf8), "at least one word"),
            (long, "longer than"), (Data([0x61, 0xFF]), "not UTF-8"),
            (Data("a\u{1B}[2J".utf8), "control character"),
        ] {
            let world = try Self.world(Self.done())
            let file = URL(fileURLWithPath: world.base + "/task")
            try input.write(to: file)
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            let status = try await Self.run(
                world, ["run", "--task", "-"],
                change: { $0.standard.input = handle.fileDescriptor })
            #expect(status == 64)
            #expect(world.stderr.contains(text), "\(world.stderr)")
            #expect(world.stdout.isEmpty)
            #expect(world.connections.withLock { $0 } == 0)
        }
    }

    @Test(arguments: [
        (["--task", "x", "--prompt", "y"], "--prompt"), (["--task", "x", "-i"], "-i"),
        (["--task", "x", "--keep-running"], "--keep-running"),
        (["--task", "x", "--restart", "always"], "--restart"),
        (["--task", "x", "--output", "xml"], "--output must be text, patch or json"),
        (["--output", "json"], "--output needs --task"),
        (["--task", "  "], "--task needs at least one word"),
        (["--task", "--output=json"], "--task needs a text, not the option \"--output=json\""),
        (["--task", "--no-banner"], "--task needs a text"),
    ])
    func aCombinationThatDoesNotFitIsAUsageError(arguments: [String], text: String) async throws {
        let world = try Self.world(Self.done())
        #expect(try await Self.run(world, ["run"] + arguments) == 64)
        #expect(world.stderr.contains(text), "\(world.stderr)")
        #expect(world.stdout.isEmpty)
        #expect(world.daemon.state.withLock { $0.requests }.isEmpty)
    }

    // MARK: The outputs

    @Test func textPrintsTheLastMessageAndNothingElse() async throws {
        for (message, printed) in [
            ("All done", "All done\n"), ("Two\nlines\n", "Two\nlines\n"), ("end\r\n", "end\r\n"),
            // Standard output is a pipe here: the bytes are as the program wrote them.
            ("\u{1B}[31mred\u{1B}[0m", "\u{1B}[31mred\u{1B}[0m\n"),
        ] {
            let world = try Self.world(Self.done(message), running: 3)
            #expect(try await Self.run(world, ["run", "--task", "x"]) == 0)
            #expect(Array(world.stdout.utf8) == Array(printed.utf8))
            #expect(world.stderr.contains("run run_01 finished"))
            #expect(world.daemon.state.withLock { $0.getRunCalls } == 4)
        }
        let silent = try Self.world(Self.done(nil))
        #expect(try await Self.run(silent, ["run", "--task", "x"]) == 0)
        #expect(silent.stdout.isEmpty)
        #expect(silent.stderr.contains("no message"))
    }

    /// Security negative test: an escape sequence of the model never reaches a terminal.
    @Test(arguments: ["text", "patch", "json"])
    func aTerminalGetsNoEscapeSequence(form: String) async throws {
        let world = try Self.world(Self.done("a\u{1B}]0;title\u{07}b\u{9B}2J\u{1B}[2Jc\u{8}\n\td"))
        try Self.setChanges(
            world, [PatchWriterTests.row("f", .added)],
            ["f": PatchWriterTests.added("f", ["x\u{1B}[2Jy\n"])])
        var main: Int32 = 0
        var side: Int32 = 0
        #expect(openpty(&main, &side, nil, nil, nil) == 0)
        defer {
            close(main)
            close(side)
        }
        let terminal = side
        let status = try await Self.run(
            world, ["run", "--task", "x", "--output", form],
            change: {
                $0.standard.output = terminal
                $0.standard.error = terminal
            })
        #expect(status == 0)
        for text in [world.stdout, world.stderr] {
            #expect(
                !text.unicodeScalars.contains {
                    ($0.value < 0x20 && $0 != "\n" && $0 != "\t")
                        || (0x7F...0x9F).contains($0.value)
                })
        }
        if form == "text" { #expect(world.stdout == "ab2Jc\n\td\n") }
    }

    @Test func patchPrintsTheDiffAndTheMessageApart() async throws {
        let world = try Self.world(Self.done("I did it"))
        // Three rows, two to a page.
        try Self.setChanges(
            world,
            [
                PatchWriterTests.row("a", .added), PatchWriterTests.row("b.png", .modified),
                PatchWriterTests.row("c", .deleted),
            ],
            [
                "a": PatchWriterTests.added("a", ["x\n"]),
                "b.png": FileDiffReply(path: "b.png", hunks: [], binary: true),
                "c": PatchWriterTests.deleted("c", ["y\n"]),
            ])
        #expect(try await Self.run(world, ["run", "--task", "x", "--output", "patch"]) == 0)
        #expect(
            world.stdout == """
                diff --git a/a b/a
                new file mode 100644
                --- /dev/null
                +++ b/a
                @@ -0,0 +1,1 @@
                +x
                # aviary: b.png: binary, not in this patch
                diff --git a/c b/c
                deleted file mode 100644
                --- a/c
                +++ /dev/null
                @@ -1,1 +0,0 @@
                -y

                """)
        #expect(world.stderr.contains("I did it\n"))
    }

    /// A patch with a file missing for a reason other than its content is not a success.
    @Test func aPatchThatIsNotCompleteSaysSo() async throws {
        let world = try Self.world(Self.done())
        try Self.setChanges(world, [PatchWriterTests.row("a", .added)])
        #expect(
            try await Self.run(world, ["run", "--task", "x", "--output", "patch"])
                == ExitStatus.failure)
        #expect(world.stdout.isEmpty)
        #expect(world.stderr.contains("not complete"))
        // `changeSets` fails for a run the fake does not know.
        let lost = try Self.world(Self.done())
        #expect(
            try await Self.run(lost, ["run", "--task", "x", "--output", "patch"])
                == ExitStatus.failure)
        #expect(lost.stdout.isEmpty)
    }

    @Test func jsonHoldsEveryMember() async throws {
        let world = try Self.world(
            RunResult(
                exitStatus: 137, signal: 9, endReason: .exited, lastMessage: "a/\"b\"\u{9B}",
                isError: true), state: .completed)
        try Self.setChanges(
            world, [PatchWriterTests.row("z\n", .added), PatchWriterTests.row("a", .deleted)])
        #expect(try await Self.run(world, ["run", "--task", "x", "--output", "json"]) == 137)
        #expect(
            world.stdout == #"""
                {
                  "changedPaths" : [
                    "z\n",
                    "a"
                  ],
                  "changes" : "complete",
                  "droppedOutputBytes" : 0,
                  "endReason" : "exited",
                  "errorTail" : null,
                  "exitStatus" : 137,
                  "failureReason" : null,
                  "isError" : true,
                  "lastMessage" : "a/\"b\"\u009b",
                  "messageCut" : false,
                  "notAppliablePaths" : [

                  ],
                  "notes" : [

                  ],
                  "refusedToolCalls" : null,
                  "run" : "run_01",
                  "signal" : 9,
                  "state" : "completed"
                }

                """#)
        let object = try JSONSerialization.jsonObject(with: Data(world.stdout.utf8))
        let members = try #require(object as? [String: Any])
        #expect(members["lastMessage"] as? String == "a/\"b\"\u{9B}")
    }

    static func json(_ world: RunWorld) throws -> [String: Any] {
        try #require(
            JSONSerialization.jsonObject(with: Data(world.stdout.utf8)) as? [String: Any])
    }

    /// No list of changes is not "no changes": a Direct mount run and a failed checkpoint have none.
    @Test func aRunWithoutAChangeSetSaysSo() async throws {
        for live in [false, true] {
            func world() throws -> RunWorld {
                let world = try Self.world(Self.done())
                try Self.setChanges(world, [PatchWriterTests.row("a", .added)])
                world.daemon.changes.withLock {
                    $0.sets["run_01"] = live ? $0.sets["run_01"] : []
                    if live {
                        $0.sets["run_01"]?[0].changeSet.checkpointN = ChangeSet.liveCheckpointN
                    }
                }
                return world
            }
            let patch = try world()
            #expect(
                try await Self.run(patch, ["run", "--task", "x", "--output", "patch"])
                    == ExitStatus.failure)
            #expect(patch.stdout.isEmpty)
            #expect(patch.stderr.contains("no list of its changed files"))
            let json = try world()
            #expect(try await Self.run(json, ["run", "--task", "x", "--output", "json"]) == 0)
            let members = try Self.json(json)
            #expect(members["changes"] as? String == "unavailable")
            #expect(members["changedPaths"] is NSNull && members["notAppliablePaths"] is NSNull)
            #expect(json.stderr.contains("no list of its changed files"))
            let text = try world()
            #expect(try await Self.run(text, ["run", "--task", "x"]) == 0)
            #expect(!text.stderr.contains("changed files"))
        }
    }

    @Test func anIncompleteChangeSetSaysSo() async throws {
        for form in ["patch", "json"] {
            let world = try Self.world(Self.done())
            try Self.setChanges(
                world, [PatchWriterTests.row("a", .added)],
                ["a": PatchWriterTests.added("a", ["x\n"])], incomplete: true)
            #expect(try await Self.run(world, ["run", "--task", "x", "--output", form]) == 0)
            #expect(world.stderr.contains(ChangeSetWarning.incomplete))
            if form == "json" {
                let members = try Self.json(world)
                #expect(members["changes"] as? String == "incomplete")
                #expect(members["changedPaths"] as? [String] == ["a"])
            }
        }
    }

    /// Security negative test: the content of an excluded file is neither asked for nor printed.
    @Test func anExcludedFileIsNamedApart() async throws {
        for form in ["patch", "json"] {
            let world = try Self.world(Self.done())
            try Self.setChanges(
                world,
                [
                    PatchWriterTests.row(".env", .added, flags: [.notAppliable]),
                    PatchWriterTests.row("a", .added),
                ],
                [
                    ".env": PatchWriterTests.added(".env", ["KEY=fake\n"]),
                    "a": PatchWriterTests.added("a", ["x\n"]),
                ])
            #expect(try await Self.run(world, ["run", "--task", "x", "--output", form]) == 0)
            #expect(!world.stdout.contains("KEY=fake"))
            if form == "patch" {
                #expect(
                    world.stdout.hasPrefix("# aviary: .env: not appliable, not in this patch\n"))
            } else {
                let members = try Self.json(world)
                #expect(members["changes"] as? String == "complete")
                #expect(members["changedPaths"] as? [String] == ["a"])
                #expect(members["notAppliablePaths"] as? [String] == [".env"])
            }
        }
    }

    /// The reason of a program that failed without a message. Security: cleaned here again.
    @Test func theProgramsErrorIsPrintedWithoutAMessage() async throws {
        let world = try Self.world(
            RunResult(exitStatus: 1, endReason: .exited, errorTail: "\u{1B}[2Jkey refused\u{9B}"))
        #expect(try await Self.run(world, ["run", "--task", "x"]) == 1)
        #expect(world.stdout.isEmpty)
        #expect(world.stderr.contains("program's error:\nkey refused\n"), "\(world.stderr)")
        #expect(!world.stderr.unicodeScalars.contains { $0 == "\u{1B}" || $0 == "\u{9B}" })
    }

    // MARK: The exit status

    @Test func eachEndHasItsStatus() async throws {
        let cases: [(RunResult, Int32)] = [
            (RunResult(exitStatus: 0, endReason: .exited), 0),
            (RunResult(exitStatus: 0, endReason: .exited, isError: true), 1),
            (RunResult(exitStatus: 3, endReason: .exited, isError: true), 3),
            (RunResult(exitStatus: 300, endReason: .exited), ExitStatus.failure),
            (RunResult(exitStatus: 143, signal: 15, endReason: .timeLimit), 124),
            (RunResult(endReason: .timeLimit), 124),
            (RunResult(exitStatus: 143, signal: 15, endReason: .modelCallLimit), 123),
            (RunResult(exitStatus: 143, signal: 15, endReason: .stopped), 130),
            (RunResult(exitStatus: 0, endReason: .stopped), 130),
            (RunResult(endReason: .failed), ExitStatus.failure),
            (RunResult(exitStatus: 0, endReason: .gatewayStopped), ExitStatus.failure),
            // The daemon started again: try again, unless the program's own status says it failed.
            (RunResult(endReason: .daemonRestarted), 75),
            (RunResult(exitStatus: 0, endReason: .daemonRestarted), 75),
            (RunResult(exitStatus: 3, endReason: .daemonRestarted), 3),
            (RunResult(exitStatus: 0, endReason: .exited, isUnknown: true), 1),
            (RunResult(exitStatus: 4, endReason: .exited, isUnknown: true), 4),
            (RunResult(exitStatus: 143, signal: 15, endReason: .daemonStopped), 75),
        ]
        for (result, status) in cases {
            let world = try Self.world(
                result, state: result.endReason == .exited ? .completed : .interrupted)
            #expect(try await Self.run(world, ["run", "--task", "x"]) == status, "\(result)")
        }
    }

    @Test func aRunThatCannotStartKeepsItsStatus() async throws {
        for (code, status) in [(AviaryError.Code.configInvalid, Int32(78)), (.capacity, 69)] {
            let world = try Self.world(Self.done())
            world.daemon.state.withLock { $0.startError = AviaryError(code, message: "no") }
            #expect(try await Self.run(world, ["run", "--task", "x"]) == status)
            #expect(world.stdout.isEmpty)
        }
        let away = try Self.world(Self.done())
        let launcher = away.launcher(reachable: false)
        #expect(
            try await Self.run(away, ["run", "--task", "x"], change: { $0.launcher = launcher })
                == RunExit.unavailable)
    }

    @Test func aDaemonThatStopsAnsweringIsNotAskedForEver() async throws {
        let world = try Self.world(Self.done())
        world.daemon.state.withLock {
            $0.finalState = nil
            $0.runningAnswers = 0
        }
        #expect(try await Self.run(world, ["run", "--task", "x"]) == RunExit.unavailable)
        #expect(world.daemon.state.withLock { $0.getRunCalls } == TaskRun.maxFailures)
        #expect(world.stderr.contains("aviary ps"))
        #expect(world.daemon.state.withLock { $0.stopped }.isEmpty)
    }

    @Test(arguments: [(SessionSignal.interrupt, Int32(130)), (.terminate, 143)])
    func aSignalStopsTheRun(signal: SessionSignal, status: Int32) async throws {
        let world = try Self.world(Self.done(), running: .max)
        let source = FakeSignalSource()
        let sender = Task.detached {
            await source.sendWhenStarted(.windowChange)
            await source.sendWhenStarted(signal)
        }
        #expect(
            try await Self.run(world, ["run", "--task", "x"], change: { $0.signals = { source } })
                == status)
        await sender.value
        #expect(world.daemon.state.withLock { $0.stopped } == ["run_01"])
        #expect(world.stdout.isEmpty)
    }
}
