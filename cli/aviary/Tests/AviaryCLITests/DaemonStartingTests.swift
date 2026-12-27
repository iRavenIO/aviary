import AviaryKit
import Foundation
import Synchronization
import Testing

@testable import aviary

// A daemon that says it is starting. The clock and the sleep are injected, so the 120 s
// limit passes in no real time.

final class Held<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func withLock<T>(_ body: (inout Value) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }
}

@Suite struct DaemonStartingTests {
    private func launcher(
        _ daemon: FakeDaemon, clock: FakeClock, notices: Held<[String]>, sleeps: Held<[Double]>
    ) -> DaemonLauncher {
        DaemonLauncher(
            makeConnection: { daemon.connection() }, mode: .retryOnly, openApp: {},
            wait: 10, interval: 5, attemptTimeout: 30, startingWait: 120,
            notice: { line in notices.withLock { $0.append(line) } },
            now: { clock.now.withLock { $0 } },
            sleep: { seconds in
                sleeps.withLock { $0.append(seconds) }
                clock.now.withLock { $0 = $0.addingTimeInterval(seconds) }
            })
    }

    @Test func waitsWhileTheDaemonIsStartingAndShowsTheLineOnce() async {
        let daemon = FakeDaemon()
        defer { daemon.shutDown() }
        daemon.state.withLock { $0.startingHellos = 5 }
        let notices = Held<[String]>([])
        let sleeps = Held<[Double]>([])
        let result = await launcher(daemon, clock: FakeClock(), notices: notices, sleeps: sleeps)
            .connect()
        guard case .success(let connection) = result else {
            Issue.record("expected a connection, got \(result)")
            return
        }
        connection.close()
        #expect(
            notices.withLock { $0 } == [
                "Aviary is starting: recovering runs a stopped Aviary left."
            ])
        // Five starting answers, five pauses; more than the 10 s of a plain wait.
        #expect(sleeps.withLock { $0.count } == 5)
    }

    @Test func failsWithTheStartingReasonAfter120Seconds() async {
        let daemon = FakeDaemon()
        defer { daemon.shutDown() }
        daemon.state.withLock { $0.startingHellos = -1 }
        let notices = Held<[String]>([])
        let sleeps = Held<[Double]>([])
        let clock = FakeClock()
        let began = clock.now.withLock { $0 }
        let result = await launcher(daemon, clock: clock, notices: notices, sleeps: sleeps)
            .connect()
        guard case .failure(let failure) = result else {
            Issue.record("expected a failure")
            return
        }
        #expect(failure.reason == DaemonInfo.startingText)
        let waited = clock.now.withLock { $0 }.timeIntervalSince(began)
        #expect(waited >= 120 && waited < 130)
        #expect(notices.withLock { $0.count } == 1)
    }

    @Test func aDaemonThatIsNotStartingConnectsAtOnce() async {
        let daemon = FakeDaemon()
        defer { daemon.shutDown() }
        let notices = Held<[String]>([])
        let sleeps = Held<[Double]>([])
        let result = await launcher(daemon, clock: FakeClock(), notices: notices, sleeps: sleeps)
            .connect()
        if case .success(let connection) = result {
            connection.close()
        } else {
            Issue.record("expected a connection")
        }
        #expect(notices.withLock { $0.isEmpty })
        #expect(sleeps.withLock { $0.isEmpty })
    }
}
