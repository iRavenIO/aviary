import AviaryGateway
import AviaryImages
import AviaryKit
import AviaryStorage
import AviaryTestSupport
import Foundation
import GRDB
import Synchronization
import Testing

@testable import AviaryRuns

/// Gateways that keep the plan they were given.
private final class PlanGateways: RunGateways {
    let plan = Mutex<RunNetworkPlan?>(nil)
    private let base = NoRunGateways()

    func prepare(
        _ plan: RunNetworkPlan, run: RunID, agentCredentials: [RunAgentCredential],
        signIn: String?, handlers: RunGatewayHandlers
    ) async throws(AviaryError) -> [String: String] {
        self.plan.withLock { $0 = plan }
        return [:]
    }
    func caCertificate(run: RunID) throws(AviaryError) -> String? { nil }
    func signInStart(run: RunID) -> RunSignInStart { base.signInStart(run: run) }
    func stoppedMessage(run: RunID) -> String? { nil }
    func push(allowRule: GatewayRule, run: RunID) async throws(AviaryError) {
        try await base.push(allowRule: allowRule, run: run)
    }
    func release(run: RunID) async {}
}

/// Through the coordinator.
@Suite(.ownThreads) struct HeadlessRunTests {
    static let headless = AgentDefinition.Launch.Headless(
        argv: ["claude", "-p", "--output-format", "json"], result: .claudeCodeJson,
        refusesWithoutAnswer: true)

    private func world(
        headless: AgentDefinition.Launch.Headless? = HeadlessRunTests.headless,
        clock: StandbyTestClock? = nil
    ) -> World {
        World(
            resumeArgs: ["--resume", "{session}"], continueArgs: ["--continue"],
            standbyClock: clock, promptArgs: ["--", "{prompt}"], headless: headless)
    }

    private func request(_ w: World, _ change: (inout StartRunRequest) -> Void = { _ in })
        -> StartRunRequest
    {
        var request = w.request(arguments: ["--user"])
        request.interaction = .nobody
        request.life = .task
        request.prompt = RunPrompt("-fix it")
        request.detached = true
        change(&request)
        return request
    }

    /// What the guest sends on the terminal channel, to whoever the run attached there.
    private func say(_ w: World, _ text: String, error: Bool = false) {
        let bytes = Array(text.utf8)
        w.vms.firstChannels?.receiver.withLock { $0 }?.receive(
            error ? .stderr(bytes) : .data(bytes))
    }

    private func channels(_ w: World) throws -> FakeChannels { try #require(w.vms.firstChannels) }

    // MARK: The start

    @Test func theProgramStartsOnPipesWithItsInputClosed() async throws {
        let w = world()
        w.config.set(FrozenRunConfig(skipPermissions: true, configHash: "h"))
        let started = try await w.coordinator.start(request(w))
        #expect(started.terminal == nil)
        let channels = try channels(w)
        #expect(
            try RunResumeTests.argv(w, started.runId) == [
                "claude", "-p", "--output-format", "json", "--dangerously-skip-permissions",
                "--user", "--", "-fix it",
            ])
        let agent = channels.sent.compactMap { message -> StartAgent? in
            if case .startAgent(let agent) = message { agent } else { nil }
        }
        #expect(agent.count == 1)
        #expect(agent.first?.stdin == .pipe)
        #expect(agent.first?.stdout == .pipe)
        #expect(agent.first?.stderr == .pipe)
        #expect(channels.terminalFrames.withLock { $0 } == [.endOfInput])
        w.agentExits()
        _ = await w.coordinator.end(of: started.runId)
    }

    /// The definition's own arguments for a task take the place of the others.
    @Test func aTaskTakesItsOwnSkipArguments() async throws {
        let headless = AgentDefinition.Launch.Headless(
            argv: ["codex", "exec"], result: .codexEvents,
            skipPermissionsArgs: ["-c", "approval_policy=never"])
        for (skip, interaction, wanted) in [
            (true, RunInteraction.nobody, ["codex", "exec", "-c", "approval_policy=never"]),
            (false, .nobody, ["codex", "exec"]),
            (true, .terminal, ["claude", "--dangerously-skip-permissions"]),
        ] {
            let w = world(headless: headless)
            w.config.set(FrozenRunConfig(skipPermissions: skip, configHash: "h"))
            let started = try await w.coordinator.start(
                request(w) { $0.interaction = interaction })
            let argv = try RunResumeTests.argv(w, started.runId)
            #expect(argv == wanted + ["--user", "--", "-fix it"])
            w.agentExits()
            _ = await w.coordinator.end(of: started.runId)
        }
    }

    /// A program that runs its commands when nobody answers. A policy that forces asking
    /// would hold nothing, so its task does not start; the person's own setting only warns.
    @Test(arguments: [false, true], [false, true])
    func aTaskThatCannotAskIsRefusedUnderThePolicy(refuses: Bool, barred: Bool) async throws {
        let headless = AgentDefinition.Launch.Headless(
            argv: ["a"], result: .codexEvents, refusesWithoutAnswer: refuses)
        var config = FrozenRunConfig(configHash: "h")
        if barred {
            config.policy = try ManagedPolicyPinsTests.policy(
                #""allow": {"run.agent.skipPermissions": [false]}"#)
        }
        let w = world(headless: headless)
        w.config.set(config)
        if !refuses, barred {
            let error = await #expect(throws: AviaryError.self) {
                _ = try await w.coordinator.start(self.request(w) { $0.arguments = [] })
            }
            #expect(error?.code == .configInvalid)
            #expect(error?.message.contains("The policy does not allow Allow all") == true)
            #expect(w.records.runs.isEmpty)
        } else {
            let started = try await w.coordinator.start(request(w) { $0.arguments = [] })
            #expect(
                started.warnings.contains { $0.contains("runs its commands without asking") }
                    == !refuses)
            w.agentExits()
            _ = await w.coordinator.end(of: started.runId)
        }
        // Negative: a session has a person who answers, so it starts and gets no such warning.
        let session = world(headless: headless)
        session.config.set(config)
        let started = try await session.coordinator.start(
            request(session) {
                $0.interaction = .terminal
                $0.arguments = []
            })
        #expect(!started.warnings.contains { $0.contains("without asking") })
        session.agentExits()
        _ = await session.coordinator.end(of: started.runId)
    }

    /// The row says that the run has nobody, and only for such a run.
    @Test(arguments: [RunInteraction.terminal, .nobody])
    func theRowSaysWhetherAnybodyCanAnswer(interaction: RunInteraction) async throws {
        let w = world()
        let started = try await w.coordinator.start(request(w) { $0.interaction = interaction })
        let row = try #require(w.records.run(started.runId))
        #expect(HeadlessRun.hasNobody(row) == (interaction == .nobody))
        w.agentExits()
        _ = await w.coordinator.end(of: started.runId)
    }

    /// The rules of the configuration reach the gateway as for any run, so a host that
    /// is allowed needs no request, and one that is denied stays denied.
    @Test func theRulesOfARunWithNobodyThereAreThoseOfAnyRun() async throws {
        var plans: [RunNetworkPlan] = []
        for interaction in [RunInteraction.terminal, .nobody] {
            let gateways = PlanGateways()
            let w = World(
                gateways: gateways, promptArgs: ["--", "{prompt}"], headless: Self.headless)
            w.config.set(
                FrozenRunConfig(
                    configHash: "h",
                    network: ConfigRun.Network(
                        allow: [ConfigRule(host: "ok.example.com", id: "ok")],
                        deny: ["bad.example.com"], mode: .allowlist)))
            let started = try await w.coordinator.start(
                request(w) { $0.interaction = interaction })
            plans.append(try #require(gateways.plan.withLock { $0 }))
            w.agentExits()
            _ = await w.coordinator.end(of: started.runId)
        }
        #expect(plans.first == plans.last)
        #expect(plans.last?.rules.contains { $0.host == "ok.example.com" } == true)
        #expect(plans.last?.deny == ["bad.example.com"])
    }

    /// A request of an older client, and a task with a terminal, start as before.
    @Test func aRunWithATerminalKeepsItsProgramAndItsInput() async throws {
        for life in [nil, RunLife.session, .task] {
            let w = world()
            let started = try await w.coordinator.start(
                request(w) {
                    $0.interaction = life == nil ? nil : .terminal
                    $0.life = life
                })
            let argv = try RunResumeTests.argv(w, started.runId)
            #expect(argv == ["claude", "--user", "--", "-fix it"])
            #expect(try channels(w).terminalFrames.withLock { $0 }.isEmpty)
            w.agentExits(code: 2)
            _ = await w.coordinator.end(of: started.runId)
            let results = w.records.results.withLock { $0 }
            #expect(results.count == (life == .task ? 1 : 0))
            if let result = results.first {
                #expect(result.result == RunResult(exitStatus: 2, endReason: .exited))
                #expect(!result.inTimeline)
            }
        }
    }

    // MARK: The refusals

    private func refusal(_ w: World, _ request: StartRunRequest) async -> AviaryError? {
        do {
            _ = try await w.coordinator.start(request)
            return nil
        } catch {
            return error
        }
    }

    @Test func aRequestThatDoesNotFitIsRefusedBeforeARunExists() async throws {
        let cases: [(String, (inout StartRunRequest) -> Void)] = [
            ("not offered on this Mac", { $0.life = .session }),
            ("not offered on this Mac", { $0.life = nil }),
            ("needs a prompt", { $0.prompt = nil }),
            ("no keepRunning", { $0.keepRunning = true }),
            ("no restart", { $0.restart = "always" }),
            ("no restart", { $0.restart = "a-later-rule" }),
            ("has no terminal", { $0.detached = nil }),
            (
                "has no terminal",
                {
                    $0.detached = false
                    $0.stdin = .pipe
                    $0.stdout = .pipe
                }
            ),
            (
                "no keepRunning",
                {
                    $0.interaction = .terminal
                    $0.keepRunning = true
                }
            ),
        ]
        for (text, change) in cases {
            let w = world()
            let error = await refusal(w, request(w, change))
            #expect(error?.code == .configInvalid)
            #expect(error?.message.contains(text) == true, "\(text): \(error?.message ?? "none")")
            #expect(w.records.runs.isEmpty)
        }
    }

    @Test func pipesNeedNoDetachedStart() async throws {
        let w = world()
        let started = try await w.coordinator.start(
            request(w) {
                $0.detached = nil
                $0.stdin = .pipe
                $0.stdout = .pipe
                $0.stderr = .pipe
            })
        #expect(started.terminal == nil)
        w.agentExits()
        _ = await w.coordinator.end(of: started.runId)
    }

    @Test func anAgentWithoutAHeadlessLaunchIsNamedInTheRefusal() async throws {
        let w = world(headless: nil)
        let error = await refusal(w, request(w))
        #expect(error?.code == .configInvalid)
        #expect(error?.message.contains("Claude Code") == true)
        #expect(w.records.runs.isEmpty)
    }

    // MARK: The result

    @Test func theResultIsStoredBeforeTheRunEnds() async throws {
        let w = world()
        let started = try await w.coordinator.start(request(w))
        say(w, #"{"result":"All "#)
        say(w, "noise", error: true)
        say(w, #"done","is_error":false,"permission_denials":[{}]}"#)
        w.agentExits()
        #expect(await w.coordinator.end(of: started.runId) == .completed(code: 0, signal: 0))
        let stored = try #require(w.records.results.withLock { $0 }.first)
        #expect(stored.id == started.runId && stored.inTimeline)
        #expect(
            stored.result
                == RunResult(
                    exitStatus: 0, endReason: .exited, lastMessage: "All done", refusedToolCalls: 1)
        )
        let lines = w.log.all
        let result = try #require(lines.firstIndex(of: "records.result"))
        let ended = try #require(lines.firstIndex(of: "records.completed"))
        #expect(result < ended)
    }

    @Test func aStoppedTaskSaysSoAndKeepsItsSignal() async throws {
        let w = world()
        let started = try await w.coordinator.start(request(w))
        say(w, #"{"result":"half"}"#)
        try await w.coordinator.stop(started.runId)
        let stored = try #require(w.records.results.withLock { $0 }.first)
        #expect(
            stored.result
                == RunResult(
                    exitStatus: 143, signal: 15, endReason: .stopped, lastMessage: "half"))
    }

    // MARK: No standby and no keeping

    @Test(arguments: [RunInteraction.terminal, .nobody])
    func aTaskIsNeverPausedAndNeverKept(interaction: RunInteraction) async throws {
        let time = StandbyTestClock()
        let w = world(clock: time)
        var config = FrozenRunConfig(configHash: "h")
        config.keepRunning = true
        w.config.set(config)
        let started = try await w.coordinator.start(
            request(w) { $0.interaction = interaction })
        let id = started.runId
        // A mark taken off by hand does not let the clock count either.
        try await w.coordinator.keepRunningChanged(id, on: false)
        time.advance(by: .seconds(3600))
        #expect(time.sleeperCount == 0)
        #expect(!(await w.coordinator.isStandby(id)))
        do {
            try await w.coordinator.pause(id)
            Issue.record("a task was paused")
        } catch {
            #expect(error.code == .invalidState)
            #expect(error.message == "A task is not paused. Stop it instead.")
        }
        let row = try #require(w.records.run(id))
        #expect(!row.keepRunning)
        #expect(KeptRunLimits.neverComesBack(row)?.contains("task") == true)
        w.agentExits()
        _ = await w.coordinator.end(of: id)
        #expect(w.log.count("vms.pauseStandby") == 0)
    }

    /// What a failed program wrote on its error output is kept only when it left no message.
    @Test func theErrorOutputIsKeptOnlyWithoutAMessage() async {
        for (output, exit, tail) in [
            ("", 1, "key refused\n"), (#"{"result":"said"}"#, 1, nil), ("", 0, nil),
        ] as [(String, Int, String?)] {
            let kept = HeadlessOutput()
            kept.take(.data(Array(output.utf8)))
            kept.take(.stderr(Array("key refused\n".utf8)))
            let result = await HeadlessResult.make(
                kept, Self.headless, .completed(code: exit, signal: 0), (exit, 0))
            #expect(result.errorTail == tail)
        }
    }

    /// The program's own error message goes before its error output, which often says nothing.
    @Test func theErrorOfTheEventStreamGoesBeforeTheErrorOutput() async throws {
        let codex = AgentDefinition.Launch.Headless(argv: ["codex", "exec"], result: .codexEvents)
        for (line, tail) in [
            (#"{"type":"turn.failed","error":{"message":"key refused"}}"#, "key refused"),
            (#"{"type":"turn.failed","error":{}}"#, "Reading additional input\n"),
        ] {
            let kept = HeadlessOutput()
            kept.take(.data(Array((line + "\n").utf8)))
            kept.take(.stderr(Array("Reading additional input\n".utf8)))
            let result = await HeadlessResult.make(
                kept, codex, .completed(code: 1, signal: 0), (1, 0))
            #expect(result.errorTail == tail)
            #expect(result.isError && result.exitStatus == 1 && result.lastMessage == nil)
        }
    }

    /// The daemon's own end is not the person's stop, unless the person was first.
    @Test func aStopByTheDaemonHasItsOwnReason() async throws {
        for (byDaemon, reason) in [(true, RunEndReason.daemonStopped), (false, .stopped)] {
            let w = World(promptArgs: ["--", "{prompt}"], headless: Self.headless)
            let id = try await w.coordinator.start(request(w)).runId
            if byDaemon {
                try await w.coordinator.stopForShutdown(id)
            } else {
                try await w.coordinator.stop(id)
            }
            #expect(w.records.results.withLock { $0 }.map(\.result.endReason) == [reason])
        }
    }

    // MARK: An end the store does not take

    /// The first write fails, the second goes without the result, which the daemon then keeps.
    @Test func anEndIsWrittenAgainWithoutTheResult() async throws {
        let w = world()
        let id = try await w.coordinator.start(request(w)).runId
        say(w, #"{"result":"said","is_error":true}"#)
        w.records.failEnds.withLock { $0 = 1 }
        w.agentExits()
        _ = await w.coordinator.end(of: id)
        #expect(w.records.endTries.withLock { $0 } == [true, false])
        let row = try #require(w.records.run(id))
        #expect(row.state == .completed)
        #expect(!w.daemonLogLines.contains { $0.contains("could not be stored") })
        let end = try #require(await w.coordinator.unwrittenEnd(id))
        let result = try HeadlessResult.reply(for: end.apply(to: row)).result
        #expect(result.lastMessage == "said" && result.isError && result.exitStatus == 0)
        // Negative: after a restart the row alone never reads as a success.
        let alone = try HeadlessResult.reply(for: row).result
        #expect(alone.exitStatus == 0 && alone.isUnknown == true)
    }

    @Test func anEndThatIsNeverWrittenIsRemembered() async throws {
        for fails in [false, true] {
            let w = world()
            let id = try await w.coordinator.start(request(w)).runId
            say(w, #"{"result":"said"}"#)
            w.records.failEnds.withLock { $0 = .max }
            if fails {
                w.workspaces.failFinish.withLock { $0 = AviaryError(.internal, message: "no room") }
            }
            w.agentExits()
            _ = await w.coordinator.end(of: id)
            let row = try #require(w.records.run(id))
            #expect(row.state == .running)
            let end = try #require(await w.coordinator.unwrittenEnd(id))
            let reply = try HeadlessResult.reply(for: end.apply(to: row))
            #expect(reply.state == (fails ? .failed : .completed))
            #expect(reply.result.lastMessage == "said" && reply.result.exitStatus == 0)
            #expect(reply.failureReason?.contains("no room") == (fails ? true : nil))
            #expect(w.daemonLogLines.filter { $0.contains("could not be stored") }.count == 1)
        }
    }

    /// The second write stores the end without the result, so the result is held before it.
    /// An end with no result to lose is dropped once it is written.
    @Test(arguments: [RunInteraction.nobody, .terminal])
    func theEndIsHeldBeforeTheSecondWrite(interaction: RunInteraction) async throws {
        let w = world()
        let id = try await w.coordinator.start(
            request(w) {
                $0.interaction = interaction
                if interaction == .terminal { $0.life = .session }
            }
        ).runId
        say(w, #"{"result":"said"}"#)
        w.records.failEnds.withLock { $0 = 1 }
        let held = CallLog()
        let coordinator = w.coordinator
        w.records.onEndTry.withLock {
            $0 = { id in
                held.add(await coordinator.unwrittenEnd(id) == nil ? "not held" : "held")
            }
        }
        w.agentExits()
        _ = await w.coordinator.end(of: id)
        #expect(held.all == ["not held", "held"])
        #expect(w.records.run(id)?.state == .completed)
        #expect(await (w.coordinator.unwrittenEnd(id) != nil) == (interaction == .nobody))
    }

    /// What a delete asks for first. A store that still refuses leaves all as it was; one
    /// that takes the end has it whole, with the result, and nothing is held any more.
    @Test func aHeldEndIsWrittenAgainWhenAsked() async throws {
        let w = world()
        let id = try await w.coordinator.start(request(w)).runId
        say(w, #"{"result":"said"}"#)
        w.records.failEnds.withLock { $0 = .max }
        w.agentExits()
        _ = await w.coordinator.end(of: id)
        let error = await #expect(throws: AviaryError.self) {
            try await w.coordinator.settleEnd(id)
        }
        #expect(error?.message.contains("its end could not be stored") == true)
        #expect(w.records.run(id)?.state == .running)
        #expect(await w.coordinator.unwrittenEnd(id) != nil)
        w.records.failEnds.withLock { $0 = 0 }
        try await w.coordinator.settleEnd(id)
        #expect(w.records.run(id)?.state == .completed)
        #expect(w.records.results.withLock { $0.map { $0.1.lastMessage } } == ["said"])
        #expect(await w.coordinator.unwrittenEnd(id) == nil)
    }

    /// Negative: a run whose end was written is not remembered, a session neither.
    @Test func anEndThatIsWrittenIsNotKeptInMemory() async throws {
        let w = world()
        let id = try await w.coordinator.start(request(w)).runId
        w.agentExits()
        _ = await w.coordinator.end(of: id)
        #expect(await w.coordinator.allUnwrittenEnds().isEmpty)
    }

    // MARK: A terminal at a task

    /// Security negative test: whatever a client sends, nothing reaches the program.
    /// The session next to it proves that the frames would arrive.
    @Test(arguments: [RunInteraction.nobody, .terminal])
    func whatATerminalSendsToATaskIsDropped(interaction: RunInteraction) async throws {
        let w = world()
        w.relays.real.withLock { $0 = LiveRunRelays() }
        let id = try await w.coordinator.start(request(w) { $0.interaction = interaction }).runId
        let before = try channels(w).terminalFrames.withLock { $0.count }
        let client = try await w.coordinator.attach(id)
        for frame in [
            TerminalFrame.data(Array("rm\r".utf8)), .signal(.int), .signal(.term),
            .resize(rows: 9, columns: 9), .endOfInput,
        ] {
            try client.write(contentsOf: Data(frame.frame(direction: .toGuest).encoded()))
        }
        // The output still reaches the client.
        say(w, "seen")
        #expect(try client.read(upToCount: 1)?.count == 1)
        let frames = {
            try self.channels(w).terminalFrames.withLock { Array($0.dropFirst(before)) }
        }
        if interaction == .terminal {
            for _ in 0..<500 where try !frames().contains(.data(Array("rm\r".utf8))) {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(try frames().contains(.data(Array("rm\r".utf8))))
        } else {
            try await Task.sleep(for: .milliseconds(300))
            #expect(try frames().isEmpty)
            #expect(try channels(w).terminalFrames.withLock { $0 } == [.endOfInput])
        }
        #expect(w.records.run(id)?.state == .running)
        try client.close()
        w.agentExits()
        _ = await w.coordinator.end(of: id)
    }

    @Test func theRowSaysWhatTheSummaryShows() async throws {
        for (interaction, life) in [
            (RunInteraction.nobody, RunLife.task), (.terminal, .task), (.terminal, .session),
        ] {
            let w = world()
            let id = try await w.coordinator.start(
                request(w) {
                    $0.interaction = interaction
                    $0.life = life
                }
            ).runId
            let row = try #require(w.records.run(id))
            #expect(HeadlessRun.interaction(row) == interaction && HeadlessRun.life(row) == life)
            w.agentExits()
            _ = await w.coordinator.end(of: id)
        }
    }

    // MARK: A cut output

    /// Negative: an output that lost its start and cannot be read is not a success.
    @Test func aCutOutputThatCannotBeReadIsUnknown() async throws {
        let codex = AgentDefinition.Launch.Headless(argv: ["codex", "exec"], result: .codexEvents)
        let big = [UInt8](repeating: 0x20, count: HeadlessOutput.outputLimit)
        let message = #"{"type":"item.completed","item":{"type":"agent_message","text":"last"}}"#
        for (form, tail, unknown, said) in [
            (Self.headless, #"","is_error":true}"#, true, nil),
            (codex, "{\"type\":\"turn.completed\"}\n", true, nil),
            // The newest bytes are kept, so the last message of the event stream is still there.
            (codex, message + "\n", nil, "last"),
        ] as [(AgentDefinition.Launch.Headless, String, Bool?, String?)] {
            let kept = HeadlessOutput()
            kept.take(.data(Array(#"{"result":"a"#.utf8)))
            kept.take(.data(big))
            kept.take(.data(Array(("\n" + tail).utf8)))
            let result = await HeadlessResult.make(
                kept, form, .completed(code: 0, signal: 0), (0, 0))
            #expect(result.isUnknown == unknown && result.lastMessage == said)
            #expect(result.droppedOutputBytes > 0)
        }
        // A whole output that says nothing is not cut.
        let whole = await HeadlessResult.make(
            HeadlessOutput(), Self.headless, .completed(code: 0, signal: 0), (0, 0))
        #expect(whole.isUnknown == nil && whole.messageCut == nil)
        let long = HeadlessOutput()
        let text = String(repeating: "a", count: RunResult.maxMessageBytes + 1)
        long.take(.data(Array(#"{"result":"\#(text)"}"#.utf8)))
        let cut = await HeadlessResult.make(
            long, Self.headless, .completed(code: 0, signal: 0), (0, 0))
        #expect(cut.messageCut == true && cut.isUnknown == nil)
    }

    // MARK: The database

    private static func task(_ state: RunState, _ result: RunResult?) throws -> Run {
        var stats: [String: RecordJSON] = ["start": .object(["task": .bool(true)])]
        if let result { stats[HeadlessResult.member] = try HeadlessResult.record(result) }
        return Run(
            id: RunID(generator: ULIDGenerator()), projectId: "p", agentId: "a", state: state,
            cwd: "/w", profile: "default", filesystemMode: .isolated, guestUser: .agent,
            networkMode: .allowlist, changeApply: .manual, stats: .object(stats))
    }

    @Test func theRowKeepsWhyTheRunEnded() throws {
        let person = EventActor.macPerson(uid: 501)
        for (finish, limit, by, reason) in [
            (RunFinish.interrupted(.stopped, exit: nil), nil, person, RunEndReason.stopped),
            (.interrupted(.stopped, exit: nil), nil, .macSystem, .daemonStopped),
            (.interrupted(.stopped, exit: nil), nil, nil, .daemonStopped),
            (.interrupted(.stopped, exit: nil), .timeLimit, .macSystem, .timeLimit),
            (.interrupted(.stopped, exit: nil), .modelCallLimit, .macSystem, .modelCallLimit),
            (.interrupted(.modelGatewayCeiling, exit: nil), nil, .macSystem, .modelGatewayCeiling),
            (.interrupted(.gatewayStopped, exit: nil), nil, .macSystem, .gatewayStopped),
        ] as [(RunFinish, RunEndReason?, EventActor?, RunEndReason)] {
            #expect(HeadlessResult.reason(finish, limit: limit, stoppedBy: by) == reason)
            var run = try Self.task(.interrupted, nil)
            #expect(HeadlessResult.storedReason(run) == nil)
            run.stats = .object(["endReason": .string(reason.rawValue)])
            #expect(HeadlessResult.storedReason(run) == reason)
            run.state = .completed
            #expect(HeadlessResult.storedReason(run) == nil)
        }
    }

    /// Negative: a stored result never makes a run that did not complete look like one that did.
    @Test func theStateOfTheRunBeatsAStoredEnd() throws {
        for (state, stored, reason) in [
            (RunState.interrupted, RunEndReason.exited, RunEndReason.daemonRestarted),
            (.failed, .exited, .failed), (.completed, .timeLimit, .exited),
            (.interrupted, .failed, .daemonRestarted), (.failed, .timeLimit, .timeLimit),
            (.interrupted, .daemonStopped, .daemonStopped), (.completed, .exited, .exited),
        ] {
            let run = try Self.task(
                state, RunResult(exitStatus: 0, endReason: stored, lastMessage: "half"))
            let result = try HeadlessResult.reply(for: run).result
            #expect(result.endReason == reason, "\(state) \(stored)")
            #expect(result.lastMessage == "half")
        }
    }

    /// The result is read from the database after it was closed and opened again, as after a
    /// restart of the daemon. The trace has one row, before the end marker.
    @Test func theResultSurvivesARestartOfTheDaemon() async throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("aviary-task-result-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let id = RunID(generator: ULIDGenerator())
        let lost = RunID(generator: ULIDGenerator())
        let result = RunResult(
            exitStatus: 137, signal: 9, endReason: .exited, lastMessage: "One \"line\"\nÜ\u{0}",
            isError: true, refusedToolCalls: 3, droppedOutputBytes: 1 << 40, droppedErrorBytes: 7)

        let first = try AviaryDatabase(folder: DataFolder.open(home: home))
        try await first.write { db in
            try db.execute(
                sql: """
                    INSERT INTO projects (id, path, name, configValid, createdAt)
                    VALUES ('p-abc123', '/work/p', 'p', 1, 5)
                    """)
            for run in [id, lost] {
                try db.insertRun(
                    Run(
                        id: run, projectId: "p-abc123", agentId: "claude-code", state: .starting,
                        cwd: "/work/p", profile: "default", filesystemMode: .isolated,
                        guestUser: .agent, networkMode: .allowlist, changeApply: .manual,
                        stats: .object(["start": .object(["task": .bool(true)])])))
            }
        }
        let records = StoredRunRecords(database: first, now: { 7 })
        try await records.move(id, to: .running, startedAt: 1, endedAt: nil)
        try await records.setExit(id, code: 137, endedAt: 9)
        try await records.moveToEnd(
            id, .completed, endedAt: 9, task: RunTaskEnd(result: result, inTimeline: true))
        // A move that is refused leaves no result behind: it is one transaction.
        do {
            try await records.moveToEnd(
                lost, .completed, endedAt: 9, task: RunTaskEnd(result: result, inTimeline: true))
            Issue.record("a run that never ran was completed")
        } catch {}
        #expect(
            try await first.read { try $0.run(id: lost) }?.stats
                == .object(["start": .object(["task": .bool(true)])]))
        try await records.move(lost, to: .running, startedAt: 1, endedAt: nil)
        try await first.close()

        let second = try AviaryDatabase(folder: DataFolder.open(home: home))
        let run = try #require(try await second.read { try $0.run(id: id) })
        let reply = try HeadlessResult.reply(for: run)
        #expect(reply == RunResultReply(runId: id.rawValue, state: .completed, result: result))
        // The other members of `runs.stats` stay.
        #expect(RunStartFacts.isTask(run))
        let events = try await second.read {
            try Event.fetchAll(
                $0, sql: "SELECT * FROM events WHERE runId = ? ORDER BY id",
                arguments: [id.rawValue])
        }
        let rows = events.indices.filter { events[$0].kind == .system }
        #expect(rows.count == 1 && rows.first == events.count - 2)
        let row = try #require(rows.first.map { events[$0] })
        #expect(row.summary == "Task ended with an error: One \"line\"")
        #expect(row.source == .guestTerminal && row.trust == .agent && row.status == .error)
        #expect(
            row.attrs
                == .object([
                    "note": .string("task-result"), "reason": .string("exited"),
                    "error": .bool(true), "refused": .int(3),
                ]))

        // The task a crash cut off has no stored result; the recovery's state answers.
        let live = try #require(try await second.read { try $0.run(id: lost) })
        #expect(throws: AviaryError.self) { try HeadlessResult.reply(for: live) }
        let recovered = StoredRunRecords(database: second, now: { 8 })
        try await recovered.moveRecovered(lost, endedAt: 9)
        let after = try #require(try await second.read { try $0.run(id: lost) })
        #expect(
            try HeadlessResult.reply(for: after).result == RunResult(endReason: .daemonRestarted))
        #expect(HeadlessResult.storedReason(after) == .daemonRestarted)
        try await recovered.setEndReason(lost, .stopped)
        let changed = try #require(try await second.read { try $0.run(id: lost) })
        #expect(HeadlessResult.storedReason(changed) == .stopped)
        try await second.close()
    }
}
