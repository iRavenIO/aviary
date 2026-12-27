import Foundation
import Testing

@testable import AviaryAppCore

/// Security negative test: an answer that allows counts only when the question has been
/// there long enough to be read. The clock is given, so nothing waits.
@MainActor struct ReadingGateTests {
    final class Hand: @unchecked Sendable {
        private let lock = NSLock()
        private var time: TimeInterval = 100
        var now: TimeInterval { lock.withLock { time } }
        func move(_ seconds: TimeInterval) { lock.withLock { time += seconds } }
    }

    @Test func anAnswerThatAllowsWaitsAndDenyDoesNot() async {
        let hand = Hand()
        let clock = ReadingGate.Clock(now: { hand.now }, sleep: { hand.move($0) })
        let gate = ReadingGate()
        #expect(!gate.takes(allows: true, clock))
        #expect(gate.takes(allows: false, clock))
        // The pause ends early twice, as when the Mac sleeps in it: the time decides.
        let early = ReadingGate.Clock(now: { hand.now }, sleep: { _ in hand.move(0.3) })
        gate.seen(true, early)
        await gate.waiting?.value
        #expect(gate.isOpen)
        #expect(hand.now >= 100 + ReadingGate.time)
    }

    @Test func theTimeIsCountedFromTheQuestion() async {
        let hand = Hand()
        let gate = ReadingGate()
        let clock = ReadingGate.Clock(
            now: { hand.now },
            sleep: { seconds in
                #expect(seconds == 0.7)
                await MainActor.run {
                    #expect(!gate.isOpen)
                    hand.move(0.69)
                    let real = ReadingGate.Clock(now: { hand.now }, sleep: { _ in })
                    #expect(!gate.takes(allows: true, real))
                    #expect(gate.takes(allows: false, real))
                    hand.move(0.02)
                    #expect(gate.takes(allows: true, real))
                }
            })
        gate.seen(true, clock)
        await gate.waiting?.value
        #expect(gate.isOpen)
        // The next question has a gate of its own, closed again.
        #expect(!ReadingGate().takes(allows: true, clock))
    }

    /// The panel is only ordered out. Shown again, it asks for the whole time again.
    @Test func aQuestionThatWasHiddenStartsAgain() async {
        let hand = Hand()
        let clock = ReadingGate.Clock(now: { hand.now }, sleep: { hand.move($0) })
        let gate = ReadingGate()
        gate.seen(true, clock)
        await gate.waiting?.value
        #expect(gate.isOpen && gate.takes(allows: true, clock))

        gate.seen(false, clock)
        hand.move(60)
        #expect(!gate.isOpen && !gate.takes(allows: true, clock))
        #expect(gate.takes(allows: false, clock))

        gate.seen(true, clock)
        #expect(!gate.isOpen && !gate.takes(allows: true, clock))
        hand.move(0.69)
        #expect(!gate.takes(allows: true, clock))
        // The same news again, as from a second notice of the window, does not start it again.
        gate.seen(true, clock)
        hand.move(0.02)
        #expect(gate.takes(allows: true, clock))
        await gate.waiting?.value
        #expect(gate.isOpen)
    }

    /// A pause that was cancelled in the first moment does not shut the gate for ever, and the old
    /// pause does not open the new one.
    @Test func aCancelledPauseStartsAgainAtTheNextAppearance() async {
        let hand = Hand()
        let clock = ReadingGate.Clock(now: { hand.now }, sleep: { hand.move($0) })
        let gate = ReadingGate()
        gate.seen(true, clock)
        let old = gate.waiting
        gate.seen(false, clock)
        await old?.value
        #expect(old?.isCancelled == true)
        #expect(!gate.isOpen && !gate.takes(allows: true, clock))
        gate.seen(true, clock)
        await gate.waiting?.value
        #expect(gate.isOpen && gate.takes(allows: true, clock))
    }

    @Test func timeCountsOnlyInAWindowThatCanBeRead() {
        // The panel has no keyboard; a dialog behind another window does not count.
        #expect(ReadingGate.counts(visible: true, key: false, needsKey: false))
        #expect(!ReadingGate.counts(visible: false, key: false, needsKey: false))
        #expect(ReadingGate.counts(visible: true, key: true, needsKey: true))
        #expect(!ReadingGate.counts(visible: true, key: false, needsKey: true))
        #expect(!ReadingGate.counts(visible: false, key: true, needsKey: true))
    }
}
