import AviaryKit
import Foundation
import Synchronization
import Testing

@testable import AviaryChanges

/// The flush exchange of ruling H3: one token, at most 5 seconds, and only a `flushed` that
/// answers the pending flush counts. The guest is untrusted, so every other answer is dropped.
@Suite struct CheckpointFlushTests {
    // MARK: The gate

    @Test func aFlushedWithTheRightTokenIsAccepted() {
        var gate = FlushGate()
        let flush = gate.begin(token: "t-1")
        #expect(gate.take(Flushed(token: flush.token, frozen: 2, synced: true)) == .accepted)
        #expect(gate.pending == nil)
    }

    /// Negative test: a guest cannot end the wait with a made-up token.
    @Test func aFlushedWithAWrongTokenIsDropped() {
        var gate = FlushGate()
        _ = gate.begin(token: "t-1")
        guard case .dropped = gate.take(Flushed(token: "t-2", frozen: 0, synced: true)) else {
            Issue.record("A wrong token was accepted.")
            return
        }
        #expect(gate.pending == "t-1")
    }

    /// Negative test: a `flushed` the host did not ask for does nothing.
    @Test func aFlushedWithNoFlushPendingIsDropped() {
        var gate = FlushGate()
        guard case .dropped = gate.take(Flushed(token: "", frozen: 0, synced: true)) else {
            Issue.record("A flushed with no flush pending was accepted.")
            return
        }
        guard case .dropped = gate.take(Flushed(token: "t-1", frozen: 0, synced: true)) else {
            Issue.record("A flushed with no flush pending was accepted.")
            return
        }
    }

    /// Negative test: one flush is answered once; a second answer is dropped.
    @Test func aSecondFlushedIsDropped() {
        var gate = FlushGate()
        _ = gate.begin(token: "t-1")
        #expect(gate.take(Flushed(token: "t-1", frozen: 0, synced: true)) == .accepted)
        guard case .dropped = gate.take(Flushed(token: "t-1", frozen: 0, synced: true)) else {
            Issue.record("A second flushed was accepted.")
            return
        }
    }

    @Test func tokensAreFreshAndValidIdentifiers() {
        let tokens = (0..<50).map { _ in FlushGate.newToken() }
        #expect(Set(tokens).count == tokens.count)
        for token in tokens {
            #expect(token.count == 32)
            #expect(token.allSatisfy { $0.isHexDigit && !$0.isUppercase })
            #expect(token.utf8.count <= GuestLimits.identifierBytes)
        }
    }

    // MARK: The exchange

    @Test func theRightAnswerEndsTheWait() async {
        let guest = Guest { token in [.flushed(Flushed(token: token, frozen: 1, synced: true))] }
        let outcome = await FlushExchange.run(
            guest.port(), sleep: { _ in try await Task.sleep(for: .seconds(60)) },
            notice: guest.notice)
        #expect(outcome == .flushed)
        #expect(outcome.incompleteReason == nil)
        #expect(guest.sentTokens.count == 1)
    }

    /// A wrong token, then a frozen and synced answer with no flush of its own, then the right
    /// one: only the right one counts, and each other one gives a notice.
    @Test func wrongAnswersAreDroppedUntilTheRightOne() async {
        let guest = Guest { token in
            [
                .flushed(Flushed(token: "not-\(token.prefix(8))", frozen: 9, synced: true)),
                .heartbeat(GuestHeartbeat(sequence: 1, time: 0)),
                .flushed(Flushed(token: token, frozen: 0, synced: false)),
            ]
        }
        let outcome = await FlushExchange.run(
            guest.port(), sleep: { _ in try await Task.sleep(for: .seconds(60)) },
            notice: guest.notice)
        #expect(outcome == .flushed)
        #expect(guest.notices.count == 2)
    }

    /// Negative test: only wrong answers come, so the wait runs to its limit; the guest's
    /// `frozen` and `synced` never decide (A-14).
    @Test func onlyWrongAnswersMeansNoAnswer() async throws {
        let clock = ManualClock()
        let guest = Guest { _ in
            [.flushed(Flushed(token: "forged", frozen: 5, synced: true))]
        }
        let port = guest.port()
        let task = Task { await FlushExchange.run(port, sleep: clock.sleep, notice: guest.notice) }
        try await clock.waitForSleep()
        clock.fire()
        #expect(await task.value == .noAnswer)
        #expect(guest.notices.count == 1)
    }

    /// The 5 second limit, with an injected clock: the wait asks for exactly 5 seconds and
    /// ends when that sleep ends.
    @Test func theFiveSecondLimit() async throws {
        let clock = ManualClock()
        let guest = Guest { _ in [] }
        let port = guest.port()
        let task = Task { await FlushExchange.run(port, sleep: clock.sleep, notice: guest.notice) }
        try await clock.waitForSleep()
        #expect(clock.requested == [.seconds(5)])
        clock.fire()
        let outcome = await task.value
        #expect(outcome == .noAnswer)
        #expect(outcome.incompleteReason == "The guest did not answer flush within 5 seconds.")
    }

    @Test func aRefusalEndsTheWait() async {
        let guest = Guest { _ in [.status(GuestStatus(state: "refused"))] }
        let outcome = await FlushExchange.run(
            guest.port(), sleep: { _ in try await Task.sleep(for: .seconds(60)) },
            notice: guest.notice)
        #expect(outcome == .refused)
    }

    /// A protocol 1 guest closes its connection on a message it does not know, so the host
    /// sends nothing to it.
    @Test func aProtocolOneGuestGetsNoFlush() async {
        for number in [1, nil] as [Int?] {
            let guest = Guest { _ in [] }
            let outcome = await FlushExchange.run(
                guest.port(protocolNumber: number), sleep: { _ in }, notice: guest.notice)
            #expect(outcome == .oldGuest)
            #expect(guest.sentTokens.isEmpty)
        }
    }

    @Test func aSendFailureIsNotSent() async {
        let guest = Guest(failSend: true) { _ in [] }
        let outcome = await FlushExchange.run(
            guest.port(), sleep: { _ in try await Task.sleep(for: .seconds(60)) },
            notice: guest.notice)
        guard case .notSent = outcome else {
            Issue.record("Expected notSent, got \(outcome).")
            return
        }
    }

    @Test func aVMThatStopsEndsTheWait() async {
        let guest = Guest(endAfterAnswer: true) { _ in [] }
        let outcome = await FlushExchange.run(
            guest.port(), sleep: { _ in try await Task.sleep(for: .seconds(60)) },
            notice: guest.notice)
        #expect(outcome == .vmStopped)
    }
}

/// A fake guest channel: records what the host sends and answers each flush.
private final class Guest: Sendable {
    let answer: @Sendable (String) -> [GuestControlMessage]
    let failSend: Bool
    let endAfterAnswer: Bool
    private let tokens = Mutex<[String]>([])
    private let lines = Mutex<[String]>([])

    init(
        failSend: Bool = false, endAfterAnswer: Bool = false,
        answer: @escaping @Sendable (String) -> [GuestControlMessage]
    ) {
        self.failSend = failSend
        self.endAfterAnswer = endAfterAnswer
        self.answer = answer
    }

    var sentTokens: [String] { tokens.withLock { $0 } }
    var notices: [String] { lines.withLock { $0 } }
    var notice: @Sendable (String) -> Void { { [self] line in lines.withLock { $0.append(line) } } }

    func port(protocolNumber: Int? = 2) -> CheckpointGuestPort {
        let (messages, feed) = AsyncStream.makeStream(of: GuestControlMessage.self)
        return CheckpointGuestPort(
            protocolNumber: protocolNumber,
            send: { [self] (message: HostControlMessage) async throws(AviaryError) in
                if failSend { throw AviaryError(.invalidState, message: "The channel is closed.") }
                guard case .flush(let flush) = message else { return }
                tokens.withLock { $0.append(flush.token) }
                for reply in answer(flush.token) { feed.yield(reply) }
                if endAfterAnswer { feed.finish() }
            },
            messages: messages)
    }
}
