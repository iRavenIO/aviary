import AviaryImages
import AviaryKit
import Foundation
import Synchronization
import Testing

@testable import AviaryRuns
@testable import AviaryTelemetry

private func until(_ condition: @Sendable () async -> Bool) async -> Bool {
    for _ in 0..<6000 {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return await condition()
}

// MARK: The clock's claim (amendment C47)

/// The standby clock's claim for the daemon's typing: refused while a turn is open or busy, on
/// standby, after the end, and while input waits unsubmitted in the agent's box.
@Suite struct StandbyClockClaimTests {
    private func make() -> (StandbyTestClock, StandbyClock) {
        let time = StandbyTestClock()
        return (time, StandbyClock(clock: time) {})
    }

    @Test func aClosedTurnWithoutInputMayBeTypedInto() {
        let (_, clock) = make()
        defer { clock.end() }
        #expect(clock.claimTyping() == nil)
        // The typing is the start of work: the turn is open and busy, a second claim and a
        // Pause wait for its end.
        #expect(clock.isTurnOpen)
        #expect(clock.isTurnBusy)
        #expect(clock.claimTyping() == StandbyClock.ClaimRefusal.turnOpen)
        // The daemon's own typing did not set the input flag.
        #expect(!clock.hasUnsubmittedInput)
        clock.turnEnded()
        #expect(clock.claimTyping() == nil)
    }

    @Test func anOpenOrBusyTurnRefuses() {
        let (time, clock) = make()
        defer { clock.end() }
        clock.turnBegan()
        #expect(clock.claimTyping() == StandbyClock.ClaimRefusal.turnOpen)
        // A firm turn that is no longer busy is still open: still refused.
        time.advance(by: .seconds(3600))
        #expect(!clock.isTurnBusy)
        #expect(clock.claimTyping() == StandbyClock.ClaimRefusal.turnOpen)
        clock.turnEnded()
        // A submitted line opens a tentative turn.
        clock.lineSubmitted()
        #expect(clock.claimTyping() == StandbyClock.ClaimRefusal.turnOpen)
    }

    @Test func unsubmittedInputRefusesUntilALineIsSubmitted() {
        let (_, clock) = make()
        defer { clock.end() }
        clock.inputArrived(submitted: false)
        #expect(clock.hasUnsubmittedInput)
        #expect(clock.claimTyping() == StandbyClock.ClaimRefusal.input)
        clock.inputArrived(submitted: true)
        #expect(!clock.hasUnsubmittedInput)
        clock.turnBegan()
        clock.turnEnded()
        #expect(clock.claimTyping() == nil)
    }

    /// Security negative test (review N1, a): text typed during the turn and not sent stays in
    /// the agent's input box, so the turn end does not let the daemon type after it.
    @Test func textTypedDuringTheTurnAndNotSentRefusesAfterTheTurnEnd() {
        let (_, clock) = make()
        defer { clock.end() }
        clock.turnBegan()
        clock.inputArrived(submitted: false)
        clock.turnEnded()
        #expect(clock.claimTyping() == StandbyClock.ClaimRefusal.input)
        // Another turn end changes nothing while the text is still unsent.
        clock.turnBegan()
        clock.turnEnded()
        #expect(clock.claimTyping() == StandbyClock.ClaimRefusal.input)
    }

    /// Review N1, b: a line sent during the turn leaves nothing in the box.
    @Test func aLineSentDuringTheTurnAllowsTypingAfterTheTurnEnd() {
        let (_, clock) = make()
        defer { clock.end() }
        clock.turnBegan()
        clock.inputArrived(submitted: true)
        clock.turnEnded()
        #expect(clock.claimTyping() == nil)
    }

    /// Review N7: a released claim closes the turn it opened; a line since the claim keeps it.
    @Test func aReleasedClaimClosesOnlyItsOwnTurn() {
        let (_, clock) = make()
        defer { clock.end() }
        #expect(clock.claimTyping() == nil)
        #expect(clock.isTurnBusy)
        clock.releaseTyping()
        #expect(!clock.isTurnBusy)
        #expect(clock.claimTyping() == nil)
        clock.lineSubmitted()
        clock.releaseTyping()
        #expect(clock.isTurnBusy)
        clock.turnBegan()
        clock.releaseTyping()
        #expect(clock.isTurnOpen)
    }

    @Test func standbyAndTheEndRefuse() {
        let (_, clock) = make()
        #expect(clock.markStanding())
        #expect(clock.claimTyping() == StandbyClock.ClaimRefusal.standby)
        clock.woke()
        clock.end()
        #expect(clock.claimTyping() == StandbyClock.ClaimRefusal.ending)
    }
}

// MARK: The coordinator's typing (amendment C47)

/// `typeContextCommand` through the coordinator, the real fan-out and the real standby gate.
@Suite struct RunTypeContextCommandTests {
    private static let compact = Array("/compact".utf8)

    private func world(
        compact: String? = "/compact", clear: String? = "/clear"
    ) -> (World, StandbyTestClock) {
        let time = StandbyTestClock()
        let w = World(
            standbyClock: time,
            context: AgentDefinition.Context(compactCommand: compact, clearCommand: clear))
        w.relays.real.withLock { $0 = LiveRunRelays() }
        return (w, time)
    }

    private func sent(_ w: World) -> [TerminalFrame] {
        w.vms.firstChannels?.terminalFrames.withLock { $0 } ?? []
    }

    private func gate(_ w: World) throws -> any TerminalStandbyGate {
        try #require(w.relays.context.withLock { $0 }?.standby)
    }

    private func finish(_ w: World, _ id: RunID) async {
        w.agentExits()
        _ = await w.coordinator.end(of: id)
    }

    @Test func theCommandAndOneReturnAreTypedAsTwoFrames() async throws {
        let (w, _) = world()
        let started = try await w.startRunning()
        let reply = try await w.coordinator.typeContextCommand(started.runId, .compact)
        #expect(reply.typed)
        #expect(sent(w) == [.data(Self.compact), .data([0x0D])])
        let clear = try await w.coordinator.typeContextCommand(started.runId, .clear)
        // The compact command opened a turn: nothing more until it ends.
        #expect(!clear.typed)
        #expect(sent(w).count == 2)
        await finish(w, started.runId)
    }

    // MARK: Negative tests

    @Test func noTypingWhileATurnIsOpenOrBusy() async throws {
        let (w, _) = world()
        let started = try await w.startRunning()
        let clock = try #require((try gate(w) as? StandbyTerminalGate)?.clock)
        // A model request of the agent: a firm, busy turn.
        clock.turnBegan()
        var reply = try await w.coordinator.typeContextCommand(started.runId, .compact)
        #expect(!reply.typed)
        #expect(reply.reason == StandbyClock.ClaimRefusal.turnOpen)
        // A tentative turn after the end, without the input flag (a proxy's line).
        clock.turnEnded()
        clock.lineSubmitted()
        reply = try await w.coordinator.typeContextCommand(started.runId, .compact)
        #expect(reply.reason == StandbyClock.ClaimRefusal.turnOpen)
        #expect(sent(w).isEmpty)
        await finish(w, started.runId)
    }

    @Test func noTypingAfterUnsubmittedInput() async throws {
        let (w, _) = world()
        let started = try await w.startRunning()
        // One key, no return: no turn, but somebody is at the terminal.
        try await gate(w).beforeFrame(.data([0x61]))
        let reply = try await w.coordinator.typeContextCommand(started.runId, .compact)
        #expect(reply.reason == StandbyClock.ClaimRefusal.input)
        #expect(sent(w).isEmpty)
        await finish(w, started.runId)
    }

    /// Security negative test (review N1, c): a terminal sends `abc` while the turn is open and
    /// does not send it; after the turn ends the daemon still does not type after it.
    @Test func noTypingAfterTextTypedDuringTheTurn() async throws {
        let (w, _) = world()
        let started = try await w.startRunning()
        let clock = try #require((try gate(w) as? StandbyTerminalGate)?.clock)
        clock.turnBegan()
        try await gate(w).beforeFrame(.data(Array("abc".utf8)))
        clock.turnEnded()
        let reply = try await w.coordinator.typeContextCommand(started.runId, .compact)
        #expect(!reply.typed)
        #expect(reply.reason == StandbyClock.ClaimRefusal.input)
        #expect(sent(w).isEmpty)
        // A return sends the line: the box is empty again.
        try await gate(w).beforeFrame(.data([0x0D]))
        clock.turnBegan()
        clock.turnEnded()
        #expect(try await w.coordinator.typeContextCommand(started.runId, .compact).typed)
        await finish(w, started.runId)
    }

    @Test func noTypingOnStandby() async throws {
        let (w, _) = world()
        let started = try await w.startRunning()
        try await w.coordinator.pause(started.runId)
        let reply = try await w.coordinator.typeContextCommand(started.runId, .compact)
        #expect(!reply.typed)
        #expect(sent(w).isEmpty)
        await finish(w, started.runId)
    }

    @Test func noTypingForAnEndedOrUnknownRun() async throws {
        let (w, _) = world()
        let started = try await w.startRunning()
        // Another id: refused, and nothing reaches this run's terminal.
        let other = RunID(generator: ULIDGenerator())
        await #expect(throws: AviaryError.self) {
            _ = try await w.coordinator.typeContextCommand(other, .compact)
        }
        await finish(w, started.runId)
        let reply = try await w.coordinator.typeContextCommand(started.runId, .compact)
        #expect(!reply.typed)
        #expect(sent(w).isEmpty)
    }

    @Test(arguments: ["/compact now", "compact", "/compact\r", "/com\u{1B}[A", "/", "/c;rm"])
    func aCommandTextThatFailsTheFormCheckIsNeverTyped(_ text: String) async throws {
        let (w, _) = world(compact: text, clear: text)
        let started = try await w.startRunning()
        for command in [ContextCommand.compact, .clear] {
            let reply = try await w.coordinator.typeContextCommand(started.runId, command)
            #expect(!reply.typed)
        }
        #expect(sent(w).isEmpty)
        await finish(w, started.runId)
    }

    @Test func aDefinitionWithoutTheCommandTypesNothing() async throws {
        let (w, _) = world(compact: nil, clear: nil)
        let started = try await w.startRunning()
        let reply = try await w.coordinator.typeContextCommand(started.runId, .compact)
        #expect(!reply.typed)
        #expect(sent(w).isEmpty)
        await finish(w, started.runId)
    }

    // MARK: The Pause at the act mark

    @Test func thePauseAtTheMarkIsRecordedAsSuch() async throws {
        let (w, _) = world()
        let started = try await w.startRunning()
        try await w.coordinator.pauseAtActMark(started.runId)
        #expect(await w.coordinator.isStandby(started.runId))
        #expect(
            w.records.hostSummaries.withLock { $0 }
                == [RunHostEvent.standbyAtActMark.summary])
        await finish(w, started.runId)
    }

    /// Review N7: `/clear` sends no model request, so its typing does not block Pause.
    @Test func aTypedClearDoesNotBlockPause() async throws {
        let (w, _) = world()
        let started = try await w.startRunning()
        #expect(try await w.coordinator.typeContextCommand(started.runId, .clear).typed)
        try await w.coordinator.pauseAtActMark(started.runId)
        #expect(await w.coordinator.isStandby(started.runId))
        await finish(w, started.runId)
    }

    /// Negative: the Pause at the mark is refused by a busy turn, as Pause is; the daemon's
    /// own typing is such a turn.
    @Test func thePauseAtTheMarkIsRefusedByABusyTurn() async throws {
        let (w, _) = world()
        let started = try await w.startRunning()
        #expect(try await w.coordinator.typeContextCommand(started.runId, .compact).typed)
        do {
            try await w.coordinator.pauseAtActMark(started.runId)
            Issue.record("a run in a busy turn was paused at the act mark")
        } catch {
            #expect(error.message == "The agent is working. Pause when its turn ends.")
        }
        #expect(!(await w.coordinator.isStandby(started.runId)))
        #expect(!w.log.has("vms.pauseStandby"))
        await finish(w, started.runId)
    }
}

// MARK: The act at the act mark (amendment C47)

/// The parts of the act, driven by the test.
private final class FakeActParts: ActMarkParts {
    struct State {
        var inputs: ActMarkInputs?
        var typeRefusal: String?
        var pauseRefusal: String?
        var atCap = false
        var typed = 0
        var paused = 0
        var recorded: [AdviceResult] = []
    }
    let state = Mutex(State())

    func inputs(_ run: RunID) async -> ActMarkInputs? { state.withLock { $0.inputs } }

    func typeCompact(_ run: RunID) async -> String? {
        // A suspension point, so calls at the same time overlap here.
        await Task.yield()
        return state.withLock {
            $0.typed += 1
            return $0.typeRefusal
        }
    }

    func pause(_ run: RunID) async -> String? {
        state.withLock {
            $0.paused += 1
            return $0.pauseRefusal
        }
    }

    func recordAct(
        _ run: RunID, mark: ContextActMark, recordFellBack: Bool,
        _ act: @escaping @Sendable () async -> AdviceResult
    ) async -> AdviceResult? {
        guard !state.withLock({ $0.atCap }) else { return nil }
        let result = await act()
        if result == .fellBack, !recordFellBack { return result }
        state.withLock { $0.recorded.append(result) }
        return result
    }
}

@Suite struct ActMarkTests {
    private let run = RunID(generator: ULIDGenerator())

    private func context(
        _ id: Int, tokens: Int64, end: Bool = false, cls: String? = nil, side: Bool = false,
        turn: Int? = nil, unlabelled: Bool = false
    ) -> Event {
        var attrs: [String: RecordJSON] = [TraceKeys.contextTokens: .int(tokens)]
        attrs[TraceKeys.origin] = .string(end ? "response" : "request")
        if end { attrs[TraceKeys.stopReason] = .string("end_turn") }
        // A turn end is the main agent's unless a test labels it otherwise or leaves it out.
        if let cls = cls ?? (end && !unlabelled ? "main" : nil) {
            attrs[TraceKeys.requestClass] = .string(cls)
        }
        if side { attrs[TraceKeys.side] = .int(1) }
        if let turn { attrs["turn"] = .int(Int64(turn)) }
        return Event(
            runId: run, id: id, ts: Int64(id), kind: .context, source: .hostGateway,
            trust: .agent, summary: "", status: .ok, attrs: .object(attrs))
    }

    private func make(_ atAct: ActAtMark = .compact, _ events: [Event]) -> (FakeActParts, ActMark) {
        let parts = FakeActParts()
        set(parts, events, atAct)
        return (parts, ActMark(parts: parts))
    }

    private func set(_ parts: FakeActParts, _ events: [Event], _ atAct: ActAtMark = .compact) {
        parts.state.withLock {
            $0.inputs = ActMarkInputs(
                atAct: atAct, settings: ContextAdviceSettings(compactAt: 100_000, actAt: 90),
                events: events)
        }
    }

    private var overTheMark: [Event] { [context(1, tokens: 95_000, end: true)] }

    @Test func compactActsOncePerCrossing() async {
        let (parts, act) = make(.compact, overTheMark)
        #expect(await act.turnEnded(run: run, turn: nil) == .applied)
        #expect(await act.turnEnded(run: run, turn: nil) == .none)
        // The next turn end of the same crossing: nothing more.
        set(parts, overTheMark + [context(2, tokens: 96_000, end: true)])
        #expect(await act.turnEnded(run: run, turn: nil) == .none)
        #expect(parts.state.withLock { $0.typed } == 1)
        #expect(parts.state.withLock { $0.recorded } == [.applied])
    }

    @Test func belowTheMarkNothingHappens() async {
        let (parts, act) = make(.compact, [context(1, tokens: 89_999, end: true)])
        #expect(await act.turnEnded(run: run, turn: nil) == .none)
        #expect(parts.state.withLock { $0.typed + $0.paused } == 0)
    }

    /// Negative: `notify` types nothing and pauses nothing.
    @Test func notifyTypesAndPausesNothing() async {
        let (parts, act) = make(.notify, overTheMark)
        #expect(await act.turnEnded(run: run, turn: nil) == .none)
        #expect(parts.state.withLock { $0.typed + $0.paused } == 0)
        #expect(parts.state.withLock { $0.recorded }.isEmpty)
    }

    @Test func pauseCallsThePauseAndTypesNothing() async {
        let (parts, act) = make(.pause, overTheMark)
        #expect(await act.turnEnded(run: run, turn: nil) == .applied)
        #expect(parts.state.withLock { $0.paused } == 1)
        #expect(parts.state.withLock { $0.typed } == 0)
    }

    /// Negative: concurrent turn-end calls act once.
    @Test func concurrentTurnEndsActOnce() async {
        let (parts, act) = make(.compact, overTheMark)
        let run = run
        let outcomes = await withTaskGroup(of: ActMark.Outcome.self) { group in
            for _ in 0..<16 { group.addTask { await act.turnEnded(run: run, turn: nil) } }
            var all: [ActMark.Outcome] = []
            for await outcome in group { all.append(outcome) }
            return all
        }
        #expect(outcomes.filter { $0 == .applied }.count == 1)
        #expect(parts.state.withLock { $0.typed } == 1)
    }

    /// Negative: concurrent turn ends of two turns of the same crossing act once.
    @Test func concurrentTurnEndsOfOneCrossingActOnce() async {
        let (parts, act) = make(.compact, overTheMark)
        let run = run
        let later = overTheMark + [context(2, tokens: 97_000, end: true)]
        await withTaskGroup(of: Void.self) { group in
            for index in 0..<16 {
                group.addTask {
                    if index == 8 { self.set(parts, later) }
                    await act.turnEnded(run: run, turn: nil)
                }
            }
        }
        #expect(parts.state.withLock { $0.typed } == 1)
    }

    /// The mark resets after a compaction: a new crossing acts again.
    @Test func theMarkResetsAfterACompaction() async {
        let (parts, act) = make(.compact, overTheMark)
        #expect(await act.turnEnded(run: run, turn: nil) == .applied)
        let compacted = overTheMark + [context(2, tokens: 20_000, end: true)]
        set(parts, compacted)
        #expect(await act.turnEnded(run: run, turn: nil) == .none)
        set(parts, compacted + [context(3, tokens: 92_000, end: true)])
        #expect(await act.turnEnded(run: run, turn: nil) == .applied)
        #expect(parts.state.withLock { $0.typed } == 2)
    }

    /// Negative: a held-back act is recorded `fellBack`, is not retried in the same turn end
    /// and is tried again at the next.
    @Test func aHeldBackActIsTriedAgainOnlyAtTheNextTurnEnd() async {
        let (parts, act) = make(.compact, overTheMark)
        parts.state.withLock { $0.typeRefusal = StandbyClock.ClaimRefusal.input }
        #expect(await act.turnEnded(run: run, turn: nil) == .fellBack)
        #expect(await act.turnEnded(run: run, turn: nil) == .none)
        #expect(parts.state.withLock { $0.typed } == 1)
        parts.state.withLock { $0.typeRefusal = nil }
        set(parts, overTheMark + [context(2, tokens: 96_000, end: true)])
        #expect(await act.turnEnded(run: run, turn: nil) == .applied)
        #expect(parts.state.withLock { $0.recorded } == [.fellBack, .applied])
    }

    /// Review N6: a held-back act is recorded once per crossing, not at every turn end, and
    /// is still tried again at each one.
    @Test func aHeldBackActIsRecordedOncePerCrossing() async {
        let (parts, act) = make(.compact, overTheMark)
        parts.state.withLock { $0.typeRefusal = StandbyClock.ClaimRefusal.input }
        var events = overTheMark
        #expect(await act.turnEnded(run: run, turn: nil) == .fellBack)
        for id in 2...3 {
            events.append(context(id, tokens: 96_000, end: true))
            set(parts, events)
            #expect(await act.turnEnded(run: run, turn: nil) == .none)
        }
        #expect(parts.state.withLock { $0.typed } == 3)
        #expect(parts.state.withLock { $0.recorded } == [.fellBack])
        parts.state.withLock { $0.typeRefusal = nil }
        events.append(context(4, tokens: 97_000, end: true))
        set(parts, events)
        #expect(await act.turnEnded(run: run, turn: nil) == .applied)
        #expect(parts.state.withLock { $0.recorded } == [.fellBack, .applied])
    }

    /// Security negative test (review N3): a turn end with no request class may be a
    /// subagent's, so it does not count as the main turn end.
    @Test func aTurnEndWithoutAClassHoldsTheActBack() async {
        let events = [context(1, tokens: 95_000, end: true, unlabelled: true)]
        #expect(ActMark.mainTurnEnd(events, turn: nil) == nil)
        let (parts, act) = make(.compact, events)
        #expect(await act.turnEnded(run: run, turn: nil) == .none)
        #expect(parts.state.withLock { $0.typed } == 0)
    }

    /// Review F4: a run's act state is forgotten.
    @Test func aForgottenRunKeepsNoState() async {
        let (_, act) = make(.compact, overTheMark)
        #expect(await act.turnEnded(run: run, turn: nil) == .applied)
        #expect(act.trackedRunCount == 1)
        act.forget(run)
        #expect(act.trackedRunCount == 0)
    }

    @Test func aRefusedPauseIsFellBack() async {
        let (parts, act) = make(.pause, overTheMark)
        parts.state.withLock { $0.pauseRefusal = "The agent is working." }
        #expect(await act.turnEnded(run: run, turn: nil) == .fellBack)
        #expect(parts.state.withLock { $0.recorded } == [.fellBack])
    }

    /// Negative: at the cap the daemon does not act.
    @Test func atTheCapNothingIsDone() async {
        let (parts, act) = make(.compact, overTheMark)
        parts.state.withLock { $0.atCap = true }
        #expect(await act.turnEnded(run: run, turn: nil) == .atCap)
        #expect(parts.state.withLock { $0.typed } == 0)
    }

    /// Negative, one direction: a turn end labelled `subagent` or `side`, or any request after
    /// the main turn end, holds the act back.
    @Test(arguments: [
        (String?("subagent"), false, true), (nil, true, true), ("auxiliary", false, true),
        (nil, false, false), ("subagent", false, false),
    ])
    func aRequestThatIsNotTheMainTurnEndHoldsTheActBack(cls: String?, side: Bool, end: Bool) async {
        let events = [
            context(1, tokens: 95_000, end: true),
            context(2, tokens: 1_000, end: end, cls: cls, side: side),
        ]
        let (parts, act) = make(.compact, events)
        #expect(await act.turnEnded(run: run, turn: nil) == .none)
        #expect(parts.state.withLock { $0.typed } == 0)
    }

    /// Negative, the other direction: a big request labelled `subagent` or `side` before the
    /// main turn end does not hide the crossing; the main turn end acts.
    @Test(arguments: [(String?("subagent"), false), (nil, true), ("compaction", false)])
    func aLabelledBigRequestStillPassesTheMark(cls: String?, side: Bool) async {
        let events = [
            context(1, tokens: 95_000, cls: cls, side: side),
            context(2, tokens: 50_000, end: true),
        ]
        let (parts, act) = make(.compact, events)
        #expect(await act.turnEnded(run: run, turn: nil) == .applied)
        #expect(parts.state.withLock { $0.typed } == 1)
    }

    @Test func aTurnEndOfAnotherTurnNumberHoldsBack() async {
        let (parts, act) = make(.compact, [context(1, tokens: 95_000, end: true, turn: 3)])
        #expect(await act.turnEnded(run: run, turn: 4) == .none)
        #expect(await act.turnEnded(run: run, turn: 3) == .applied)
        #expect(parts.state.withLock { $0.typed } == 1)
    }

    @Test func aRunThatCannotBeReadIsNotActedOn() async {
        let (parts, act) = make(.compact, overTheMark)
        parts.state.withLock { $0.inputs = nil }
        #expect(await act.turnEnded(run: run, turn: nil) == .none)
        #expect(parts.state.withLock { $0.typed } == 0)
    }
}
