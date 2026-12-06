import AviaryChanges
import AviaryKit
import Foundation
import Synchronization
import Testing

@testable import AviaryRuns

/// Amendment C68: a turn start waits while an apply of the run's live changes writes.
@Suite struct RunLiveApplyHoldTests {
    private struct Setup {
        let clocks = StandbyClocks()
        let gate = LiveApplyGate()
        let run = RunID(generator: ULIDGenerator())
        let vm = VMID(rawValue: "vm-hold")
        let clock: StandbyClock

        init() {
            clock = StandbyClock(clock: StandbyTestClock()) {}
            clocks.setApplyGate(gate)
            clocks.register(clock, run: run, vm: vm)
        }

        var terminal: StandbyTerminalGate {
            StandbyTerminalGate(
                clock: clock, wake: {}, applyHold: clocks.applyHold(run: run))
        }

        /// One turn ends: the proxy's records, then the sink's number.
        func endTurn(_ turn: Int) {
            clocks.turnSignal(vm: vm, .began)
            clocks.turnSignal(vm: vm, .ended)
            gate.turnNumbered(run: run, turn: turn)
        }
    }

    /// Yields until `done` holds, bounded in steps, not in time.
    private func settle(_ done: () -> Bool) async {
        var steps = 0
        while !done(), steps < 1_000_000 {
            await Task.yield()
            steps += 1
        }
    }

    @Test func theClocksForwardTurnsToTheGateInOrder() throws {
        let s = Setup()
        defer { s.clock.end() }
        #expect(throws: AviaryError.self) { try s.gate.claim(run: s.run, turn: 1) }
        s.endTurn(1)
        #expect(s.gate.isIdle(run: s.run, turn: 1))
        s.clocks.turnSignal(vm: s.vm, .began)
        #expect(!s.gate.isIdle(run: s.run, turn: 1))
        // A number that comes after the next turn began does not mark it ended.
        s.gate.turnNumbered(run: s.run, turn: 2)
        #expect(throws: AviaryError.self) { try s.gate.claim(run: s.run, turn: 2) }
        // A signal of another VM does not reach this run.
        s.clocks.turnSignal(vm: VMID(rawValue: "vm-other"), .ended)
        #expect(!s.gate.isIdle(run: s.run, turn: 2))
    }

    @Test func inputWaitsForTheApplyAndAResizeGoesOn() async throws {
        let s = Setup()
        defer { s.clock.end() }
        s.endTurn(1)
        try s.gate.claim(run: s.run, turn: 1)
        let terminal = s.terminal
        let passed = Mutex(false)
        let input = Task {
            try await terminal.beforeFrame(.data([0x6C, 0x73, 0x0D]))
            passed.withLock { $0 = true }
        }
        await settle { s.gate.waitingCount(run: s.run) == 1 }
        #expect(s.gate.waitingCount(run: s.run) == 1)
        #expect(!passed.withLock { $0 })
        // A resize is not input and does not wait.
        try await terminal.beforeFrame(.resize(rows: 24, columns: 80))
        #expect(terminal.claimTyping() == "An apply of the agent's changes is in progress.")
        #expect(!passed.withLock { $0 })

        s.gate.release(run: s.run)
        try await input.value
        #expect(passed.withLock { $0 })
        #expect(s.gate.waitingCount(run: s.run) == 0)
        // The clock may refuse for its own reason (a line was just sent); not for the apply.
        let after = terminal.claimTyping()
        #expect(after != "An apply of the agent's changes is in progress.")
        if after == nil { terminal.releaseTyping() }
    }

    @Test func removingTheRunLetsWaitingInputGo() async throws {
        let s = Setup()
        defer { s.clock.end() }
        s.endTurn(1)
        try s.gate.claim(run: s.run, turn: 1)
        let terminal = s.terminal
        let input = Task { try await terminal.beforeFrame(.data([0x0D])) }
        await settle { s.gate.waitingCount(run: s.run) == 1 }
        #expect(s.gate.waitingCount(run: s.run) == 1)
        s.clocks.remove(run: s.run)
        try await input.value
        #expect(!s.gate.isApplying(run: s.run))
        #expect(throws: AviaryError.self) { try s.gate.claim(run: s.run, turn: 1) }
    }
}

/// Review point 4: input that submits a line, and the daemon's typing, mark the run working
/// before the proxy sees the turn's request, so an apply claimed after them is refused.
@Suite struct RunLiveApplyInputTests {
    @Test func aSubmittedLineMarksTheRunWorking() async throws {
        let clocks = StandbyClocks()
        let gate = LiveApplyGate()
        let run = RunID(generator: ULIDGenerator())
        let vm = VMID(rawValue: "vm-input")
        let clock = StandbyClock(clock: StandbyTestClock()) {}
        defer { clock.end() }
        clocks.setApplyGate(gate)
        clocks.register(clock, run: run, vm: vm)
        let terminal = StandbyTerminalGate(
            clock: clock, wake: {}, applyHold: clocks.applyHold(run: run))
        func endTurn(_ turn: Int) {
            clocks.turnSignal(vm: vm, .began)
            clocks.turnSignal(vm: vm, .ended)
            gate.turnNumbered(run: run, turn: turn)
        }

        endTurn(1)
        // Keys with no return do not start a turn.
        try await terminal.beforeFrame(.data([0x6C, 0x73]))
        #expect(gate.isIdle(run: run, turn: 1))
        try await terminal.beforeFrame(.data([0x0D]))
        #expect(!gate.isIdle(run: run, turn: 1))
        #expect(throws: AviaryError.self) { try gate.claim(run: run, turn: 1) }

        endTurn(2)
        #expect(terminal.claimTyping() == nil)
        // While the typing is open, the run counts as working.
        #expect(throws: AviaryError.self) { try gate.claim(run: run, turn: 2) }
        // Amendment C66, tier 2 (review point 4): the typing started no turn, so its release
        // puts the gate back: idle at the end of turn 2.
        terminal.releaseTyping()
        #expect(gate.isIdle(run: run, turn: 2))
        try gate.claim(run: run, turn: 2)
        gate.release(run: run)

        // A line submitted after the claim is a turn of the person: the release keeps the run
        // working.
        endTurn(3)
        #expect(terminal.claimTyping() == nil)
        clock.releaseTyping()
        try await terminal.beforeFrame(.data([0x0D]))
        terminal.releaseTyping()
        #expect(!gate.isIdle(run: run, turn: 3))

        // A turn that began and ended since the claim is not undone either.
        endTurn(4)
        #expect(terminal.claimTyping() == nil)
        endTurn(5)
        terminal.releaseTyping()
        #expect(gate.isIdle(run: run, turn: 5))
        #expect(!gate.isIdle(run: run, turn: 4))
    }
}
