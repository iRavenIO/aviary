import AviaryKit
import Testing

@testable import AviaryTelemetry

/// The heartbeat age and its clock (spec 11.4, ADR 0007).
@Suite struct HeartbeatTests {
    @Test func ageCountsFromTheLastHeartbeat() {
        var monitor = HeartbeatMonitor()
        #expect(monitor.age(now: .seconds(5)) == nil)
        #expect(!monitor.isSilent(now: .seconds(500)))

        monitor.reset(now: .seconds(10))
        #expect(monitor.age(now: .seconds(12)) == .seconds(2))
        monitor.record(GuestHeartbeat(sequence: 1, time: 0), now: .seconds(14))
        #expect(monitor.age(now: .seconds(15)) == .seconds(1))
        #expect(monitor.lastSequence == 1)
        #expect(monitor.received == 1)
    }

    @Test func silenceIsReachedAtTheThreshold() {
        var monitor = HeartbeatMonitor()
        monitor.record(GuestHeartbeat(sequence: 7, time: 0), now: .seconds(100))
        #expect(!monitor.isSilent(now: .seconds(129)))
        #expect(monitor.isSilent(now: .seconds(130)))
        #expect(monitor.isSilent(now: .seconds(103), silence: .seconds(3)))
        #expect(HeartbeatMonitor.defaultSilence == .seconds(30))
    }

    @Test func regularHeartbeatsAreNeverSilent() {
        var monitor = HeartbeatMonitor()
        for beat in 0..<100 {
            let now = Duration.seconds(2 * beat)
            monitor.record(GuestHeartbeat(sequence: beat + 1, time: 0), now: now)
            #expect(!monitor.isSilent(now: now + .seconds(2)))
        }
    }

    @Test func aRestartedGuestCountsFromOneAgain() {
        var monitor = HeartbeatMonitor()
        monitor.record(GuestHeartbeat(sequence: 40, time: 0), now: .seconds(1))
        monitor.record(GuestHeartbeat(sequence: 1, time: 0), now: .seconds(3))
        #expect(monitor.lastSequence == 1)
        #expect(monitor.age(now: .seconds(3)) == .zero)
    }

    @Test func aClockGoingBackGivesAgeZero() {
        var monitor = HeartbeatMonitor()
        monitor.reset(now: .seconds(10))
        #expect(monitor.age(now: .seconds(9)) == .zero)
    }

    @Test func theRealClockRises() async throws {
        let clock = SuspendingTelemetryClock()
        let first = clock.now()
        try await clock.sleep(for: .milliseconds(20))
        #expect(clock.now() - first >= .milliseconds(20))
    }

    @Test func theManualClockWakesSleepersAtTheirDeadline() async throws {
        let clock = ManualClock()
        let sleeper = Task { try await clock.sleep(for: .seconds(2)) }
        #expect(await eventually { clock.sleeperCount == 1 })
        clock.advance(by: .seconds(1))
        #expect(clock.sleeperCount == 1)
        clock.advance(by: .seconds(1))
        try await sleeper.value
        #expect(clock.sleeperCount == 0)
    }
}
