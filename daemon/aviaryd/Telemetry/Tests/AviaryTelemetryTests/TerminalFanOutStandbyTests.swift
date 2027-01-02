import AviaryKit
import AviaryTestSupport
import Darwin
import Foundation
import Synchronization
import Testing

@testable import AviaryTelemetry

/// A standby gate the test drives: while `holding`, a frame waits; while `failure` is set, a
/// frame's wake fails.
final class FakeStandbyGate: TerminalStandbyGate {
    private struct State {
        var holding = false
        var failure: AviaryError?
        var wakes = 0
        var outputs = 0
        var claimRefusal: String? = "refused by default"
        var claims = 0
    }
    private let state = Mutex(State())

    func hold(_ on: Bool) { state.withLock { $0.holding = on } }
    func fail(_ error: AviaryError?) { state.withLock { $0.failure = error } }
    var wakes: Int { state.withLock { $0.wakes } }
    var outputs: Int { state.withLock { $0.outputs } }
    var claims: Int { state.withLock { $0.claims } }
    func refuseClaims(_ reason: String?) { state.withLock { $0.claimRefusal = reason } }

    func claimTyping() -> String? {
        state.withLock {
            $0.claims += 1
            return $0.claimRefusal
        }
    }

    func beforeFrame(_ frame: TerminalFrame) async throws(AviaryError) {
        state.withLock { $0.wakes += 1 }
        while state.withLock({ $0.holding }) { await steadyPause(.milliseconds(5)) }
        if let error = state.withLock({ $0.failure }) { throw error }
    }

    func guestOutput() { state.withLock { $0.outputs += 1 } }
}

/// The fan-out asks the standby gate before each frame to the guest.
@Suite struct TerminalFanOutStandbyTests {
    private struct Rig {
        let fanOut: TerminalFanOut
        let link: LinkRecorder
        let events: RelayEvents
        let gate: FakeStandbyGate
    }

    private func makeRig() -> Rig {
        let link = LinkRecorder()
        let events = RelayEvents()
        let gate = FakeStandbyGate()
        let fanOut = TerminalFanOut(guest: link, handlers: events.handlers, standby: gate)
        return Rig(fanOut: fanOut, link: link, events: events, gate: gate)
    }

    private func terminal(_ rig: Rig) throws -> GuestEnd {
        let handle = try rig.fanOut.attach()
        return GuestEnd(descriptor: dup(handle.fileDescriptor), terminal: true)
    }

    @Test func framesSentDuringTheResumeArriveAfterItAndInOrder() async throws {
        let rig = makeRig()
        defer { rig.fanOut.close() }
        let a = try terminal(rig)
        rig.fanOut.start()
        rig.gate.hold(true)
        try a.send(terminal: .data([1]), direction: .toGuest)
        try a.send(terminal: .resize(rows: 30, columns: 100), direction: .toGuest)
        try a.send(terminal: .signal(.int), direction: .toGuest)
        try a.send(terminal: .data([2]), direction: .toGuest)
        #expect(await eventually { rig.gate.wakes == 1 })
        try await Task.sleep(for: .milliseconds(50))
        #expect(rig.link.sent.isEmpty)
        rig.gate.hold(false)
        #expect(await eventually { rig.link.sent.count == 4 })
        #expect(
            rig.link.sent == [
                .data([1]), .resize(rows: 30, columns: 100), .signal(.int), .data([2]),
            ])
        #expect(rig.events.failures.isEmpty)
    }

    @Test func guestOutputReachesTheGate() async throws {
        let rig = makeRig()
        defer { rig.fanOut.close() }
        rig.fanOut.start()
        rig.fanOut.receive(.data(Array("out".utf8)))
        rig.fanOut.receive(.stderr(Array("err".utf8)))
        #expect(rig.gate.outputs == 2)
    }

    // MARK: Negative test: a frame whose wake failed never reaches the guest

    @Test func aFrameWhoseWakeFailsIsNotDeliveredAndClosesOnlyThatTerminal() async throws {
        let rig = makeRig()
        defer { rig.fanOut.close() }
        let a = try terminal(rig)
        let b = try terminal(rig)
        rig.fanOut.start()
        rig.gate.fail(AviaryError(.internal, message: "resume failed"))
        try a.send(terminal: .data(Array("secret".utf8)), direction: .toGuest)
        #expect(await eventually { rig.fanOut.terminalCount == 1 })
        try await Task.sleep(for: .milliseconds(50))
        #expect(rig.link.sent.isEmpty)
        // The run goes on: no relay failure, and the other terminal still reaches the guest.
        #expect(rig.events.failures.isEmpty)
        rig.gate.fail(nil)
        try b.send(terminal: .data([7]), direction: .toGuest)
        #expect(await eventually { rig.link.sent == [.data([7])] })
    }
}
