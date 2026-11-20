import AviaryKit
import Testing

@testable import AviaryTelemetry

/// The events channel's sequence and acknowledgement rules as a pure state machine (spec 14.3).
@Suite struct EventIngestTests {
    private let start: Duration = .seconds(10)

    @Test func seventyEventsGiveAnAcknowledgementAt64AndOneAfter100Milliseconds() {
        var ingest = EventIngest()
        var acknowledgements: [Int] = []
        var timers: [Int] = []
        for sequence in 1...70 {
            let receipt = ingest.receive(sequence: sequence, now: start)
            #expect(receipt.outcome == .accepted)
            if let acknowledgement = receipt.acknowledgement {
                acknowledgements.append(acknowledgement.sequence)
            }
            if receipt.startsTimer { timers.append(sequence) }
        }
        #expect(acknowledgements == [64])
        #expect(timers == [1, 65])
        #expect(ingest.unacknowledged == 6)

        #expect(ingest.acknowledgementIfDue(now: start + .milliseconds(99)) == nil)
        #expect(
            ingest.acknowledgementIfDue(now: start + .milliseconds(100))
                == EventAcknowledgement(sequence: 70))
        #expect(ingest.acknowledgementIfDue(now: start + .seconds(1)) == nil)
        #expect(ingest.ackDeadline == nil)
    }

    @Test func theTimedAcknowledgementCountsFromTheFirstUnacknowledgedEvent() {
        var ingest = EventIngest()
        _ = ingest.receive(sequence: 1, now: start)
        let second = ingest.receive(sequence: 2, now: start + .milliseconds(60))
        #expect(!second.startsTimer)
        #expect(ingest.acknowledgementIfDue(now: start + .milliseconds(99)) == nil)
        #expect(
            ingest.acknowledgementIfDue(now: start + .milliseconds(100))
                == EventAcknowledgement(sequence: 2))
    }

    @Test func duplicatesAreDroppedButCounted() {
        var ingest = EventIngest(ackEvery: 4)
        for sequence in 1...3 { _ = ingest.receive(sequence: sequence, now: start) }
        ingest.connectionEnded()
        #expect(ingest.unacknowledged == 0)
        #expect(ingest.lastSequence == 3)

        #expect(ingest.receive(sequence: 2, now: start).outcome == .duplicate)
        #expect(ingest.receive(sequence: 3, now: start).outcome == .duplicate)
        #expect(ingest.receive(sequence: 4, now: start).outcome == .accepted)
        let fourth = ingest.receive(sequence: 5, now: start)
        #expect(fourth.outcome == .accepted)
        #expect(fourth.acknowledgement == EventAcknowledgement(sequence: 5))
    }

    @Test func aGapIsReportedOnceAndTheEventIsKept() {
        var ingest = EventIngest()
        _ = ingest.receive(sequence: 1, now: start)
        #expect(
            ingest.receive(sequence: 4, now: start).outcome == .acceptedAfterGap(missing: 2...3))
        #expect(ingest.lastSequence == 4)
        #expect(ingest.receive(sequence: 3, now: start).outcome == .duplicate)
        #expect(ingest.receive(sequence: 5, now: start).outcome == .accepted)
    }

    @Test func aFirstEventAfterZeroIsAGapFromOne() {
        var ingest = EventIngest()
        #expect(
            ingest.receive(sequence: 3, now: start).outcome == .acceptedAfterGap(missing: 1...2))
    }

    @Test func connectionEndedDropsThePendingTimer() {
        var ingest = EventIngest()
        _ = ingest.receive(sequence: 1, now: start)
        ingest.connectionEnded()
        #expect(ingest.acknowledgementIfDue(now: start + .seconds(1)) == nil)
        #expect(ingest.receive(sequence: 2, now: start).startsTimer)
    }
}
