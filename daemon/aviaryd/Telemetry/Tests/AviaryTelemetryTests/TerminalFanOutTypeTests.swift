import AviaryKit
import Darwin
import Foundation
import Synchronization
import Testing

@testable import AviaryTelemetry

/// A guest link whose sends wait while `holding`, so a test can hold the daemon's typing open.
final class HeldLink: TerminalGuestLink {
    private struct State {
        var holding = false
        var sent: [TerminalFrame] = []
        var entered = 0
    }
    private let state = Mutex(State())
    /// The most rounds a send waits for the release.
    static let maxRounds = 2_500

    func hold(_ on: Bool) { state.withLock { $0.holding = on } }
    var sent: [TerminalFrame] { state.withLock { $0.sent } }
    var entered: Int { state.withLock { $0.entered } }

    func sendTerminal(_ frame: TerminalFrame) async throws(AviaryError) {
        state.withLock { $0.entered += 1 }
        // A bounded number of rounds, not a clock: a test that never releases the link (or a
        // mutation that deadlocks it) fails here instead of hanging.
        var rounds = 0
        while state.withLock({ $0.holding }) {
            rounds += 1
            if rounds > Self.maxRounds {
                Issue.record("the held link was never released")
                state.withLock { $0.holding = false }
                break
            }
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(2))
        }
        state.withLock { $0.sent.append(frame) }
    }
}

/// A guest link whose every send fails.
private final class FailingLink: TerminalGuestLink {
    func sendTerminal(_ frame: TerminalFrame) async throws(AviaryError) {
        throw AviaryError(.internal, message: "the guest is gone")
    }
}

/// A gate that allows typing and counts the claims it released (review N7).
private final class ReleasingGate: TerminalStandbyGate {
    let releases = Mutex(0)

    func beforeFrame(_ frame: TerminalFrame) async throws(AviaryError) {}
    func guestOutput() {}
    func claimTyping() -> String? { nil }
    func releaseTyping() { releases.withLock { $0 += 1 } }
}

/// The daemon's own typing into the agent's terminal (amendment C47).
@Suite struct TerminalFanOutTypeTests {
    private let command: [[UInt8]] = [Array("/compact".utf8), [0x0D]]

    private func terminal(_ fanOut: TerminalFanOut) throws -> GuestEnd {
        let handle = try fanOut.attach()
        return GuestEnd(descriptor: dup(handle.fileDescriptor), terminal: true)
    }

    @Test func theCommandAndTheReturnGoAsTwoFrames() async throws {
        let link = LinkRecorder()
        let gate = FakeStandbyGate()
        gate.refuseClaims(nil)
        let fanOut = TerminalFanOut(guest: link, handlers: RelayEvents().handlers, standby: gate)
        defer { fanOut.close() }
        fanOut.start()
        #expect(await fanOut.type(command) == nil)
        #expect(link.sent == [.data(Array("/compact".utf8)), .data([0x0D])])
        #expect(gate.claims == 1)
        // The daemon's own typing does not pass the gate's `beforeFrame`: no input flag.
        #expect(gate.wakes == 0)
    }

    // MARK: Negative tests

    /// Review N7: a send that failed releases the claim, so the turn it opened does not block
    /// Pause and the next typing; a send that worked keeps it.
    @Test func aFailedSendReleasesTheClaim() async throws {
        let gate = ReleasingGate()
        let failing = TerminalFanOut(
            guest: FailingLink(), handlers: RelayEvents().handlers, standby: gate)
        defer { failing.close() }
        failing.start()
        #expect(await failing.type(command) != nil)
        #expect(gate.releases.withLock { $0 } == 1)
        let sent = ReleasingGate()
        let working = TerminalFanOut(
            guest: LinkRecorder(), handlers: RelayEvents().handlers, standby: sent)
        defer { working.close() }
        working.start()
        #expect(await working.type(command) == nil)
        #expect(sent.releases.withLock { $0 } == 0)
    }

    @Test func aRefusedClaimTypesNothing() async throws {
        let link = LinkRecorder()
        let gate = FakeStandbyGate()
        gate.refuseClaims("The agent's turn is under way.")
        let fanOut = TerminalFanOut(guest: link, handlers: RelayEvents().handlers, standby: gate)
        defer { fanOut.close() }
        fanOut.start()
        #expect(await fanOut.type(command) == "The agent's turn is under way.")
        #expect(link.sent.isEmpty)
    }

    @Test func withoutAStandbyGateNothingIsTyped() async throws {
        let link = LinkRecorder()
        let fanOut = TerminalFanOut(guest: link, handlers: RelayEvents().handlers)
        defer { fanOut.close() }
        fanOut.start()
        #expect(await fanOut.type(command) != nil)
        #expect(link.sent.isEmpty)
    }

    @Test func aGateWithoutItsOwnClaimRefuses() async throws {
        struct OldGate: TerminalStandbyGate {
            func beforeFrame(_ frame: TerminalFrame) async throws(AviaryError) {}
            func guestOutput() {}
        }
        let link = LinkRecorder()
        let fanOut = TerminalFanOut(
            guest: link, handlers: RelayEvents().handlers, standby: OldGate())
        defer { fanOut.close() }
        fanOut.start()
        #expect(await fanOut.type(command) != nil)
        #expect(link.sent.isEmpty)
    }

    @Test func afterTheTerminalEndedNothingIsTyped() async throws {
        let link = LinkRecorder()
        let gate = FakeStandbyGate()
        gate.refuseClaims(nil)
        let fanOut = TerminalFanOut(guest: link, handlers: RelayEvents().handlers, standby: gate)
        fanOut.start()
        fanOut.close()
        #expect(await fanOut.type(command) != nil)
        #expect(link.sent.isEmpty)
        #expect(gate.claims == 0)
    }

    @Test func emptyFramesAreRefused() async throws {
        let link = LinkRecorder()
        let gate = FakeStandbyGate()
        gate.refuseClaims(nil)
        let fanOut = TerminalFanOut(guest: link, handlers: RelayEvents().handlers, standby: gate)
        defer { fanOut.close() }
        fanOut.start()
        #expect(await fanOut.type([]) != nil)
        #expect(await fanOut.type([[0x41], []]) != nil)
        #expect(link.sent.isEmpty)
        #expect(gate.claims == 0)
    }

    /// A terminal's frame that is under way (here held at the gate) refuses the typing, so the
    /// daemon never types into the middle of somebody's input.
    @Test func aFrameUnderWayRefusesTheTyping() async throws {
        let link = LinkRecorder()
        let gate = FakeStandbyGate()
        gate.refuseClaims(nil)
        let fanOut = TerminalFanOut(guest: link, handlers: RelayEvents().handlers, standby: gate)
        defer { fanOut.close() }
        let a = try terminal(fanOut)
        fanOut.start()
        gate.hold(true)
        try a.send(terminal: .data([0x61]), direction: .toGuest)
        #expect(await eventually { gate.wakes == 1 })
        #expect(await fanOut.type(command) == "Somebody is typing into the agent's terminal.")
        #expect(gate.claims == 0)
        gate.hold(false)
        #expect(await eventually { link.sent == [.data([0x61])] })
    }

    /// While the daemon types, a terminal's frame waits and comes after the return, so the
    /// command is never split by somebody's input; a second typing is refused.
    @Test func framesWaitWhileTheDaemonTypes() async throws {
        let link = HeldLink()
        let gate = FakeStandbyGate()
        gate.refuseClaims(nil)
        let fanOut = TerminalFanOut(guest: link, handlers: RelayEvents().handlers, standby: gate)
        defer { fanOut.close() }
        let a = try terminal(fanOut)
        fanOut.start()
        link.hold(true)
        let command = command
        let typing = Task { await fanOut.type(command) }
        #expect(await eventually { link.entered == 1 })
        try a.send(terminal: .data([0x61]), direction: .toGuest)
        #expect(await fanOut.type(command) == "The daemon is typing already.")
        // The terminal's frame has not reached the gate or the guest.
        try await Task.sleep(for: .milliseconds(30))
        #expect(gate.wakes == 0)
        #expect(link.entered == 1)
        link.hold(false)
        #expect(await typing.value == nil)
        #expect(await eventually { link.sent.count == 3 })
        #expect(link.sent == [.data(Array("/compact".utf8)), .data([0x0D]), .data([0x61])])
        #expect(gate.wakes == 1)
    }
}
