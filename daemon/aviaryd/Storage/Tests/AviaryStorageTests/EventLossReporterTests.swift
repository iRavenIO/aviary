import AviaryKit
import Foundation
import GRDB
import Synchronization
import Testing

@testable import AviaryStorage

/// The one failure path of an event that could not be written.
@Suite struct EventLossReporterTests {
    private final class Seen: Sendable {
        let health = Mutex<[String]>([])
        let losses = Mutex<[(RunID, String)]>([])
        func connect(_ reporter: EventLossReporter) {
            reporter.connect(
                health: { text in self.health.withLock { $0.append(text) } },
                loss: { run, detail in self.losses.withLock { $0.append((run, detail)) } })
        }
    }

    private let run = RunID(generator: ULIDGenerator())
    private let fault = DatabaseError(resultCode: .SQLITE_FULL, message: "disk is full")
    private let refusal = DatabaseError(resultCode: .SQLITE_CONSTRAINT, message: "refused")

    @Test func aStorageFaultReachesTheHealthAndLeavesALoss() {
        let reporter = EventLossReporter()
        let seen = Seen()
        seen.connect(reporter)
        reporter.eventNotWritten(run: run, kind: "lifecycle", error: fault)
        #expect(seen.health.withLock { $0.count } == 1)
        let losses = seen.losses.withLock { $0 }
        #expect(losses.count == 1)
        #expect(losses.first?.0 == run)
        #expect(losses.first?.1.hasPrefix("lifecycle: ") == true)
    }

    @Test func anotherFailureLeavesALossAndDoesNotFailTheLog() {
        let reporter = EventLossReporter()
        let seen = Seen()
        seen.connect(reporter)
        reporter.eventNotWritten(run: run, kind: "system", error: refusal)
        reporter.eventNotWritten(
            run: run, kind: "gap", error: AviaryError(.invalidState, message: "no"))
        #expect(seen.health.withLock { $0.isEmpty })
        #expect(seen.losses.withLock { $0.count } == 2)
    }

    @Test func reportsMadeBeforeTheWiringAreDeliveredAfterIt() {
        let reporter = EventLossReporter()
        reporter.eventNotWritten(run: run, kind: "file", error: fault)
        reporter.eventNotWritten(run: run, kind: "gap", error: refusal)
        let seen = Seen()
        #expect(seen.losses.withLock { $0.isEmpty })
        seen.connect(reporter)
        #expect(seen.health.withLock { $0.count } == 1)
        #expect(seen.losses.withLock { $0.map(\.1.self) }.count == 2)
        // Delivered once: a second wiring has nothing left.
        let again = Seen()
        again.connect(reporter)
        #expect(again.losses.withLock { $0.isEmpty })
    }

    @Test func theReasonHasNoStatementAndIsShort() {
        let secret = DatabaseError(
            resultCode: .SQLITE_FULL, message: String(repeating: "x", count: 500),
            sql: "INSERT INTO events VALUES ('top-secret-content')")
        let detail = EventLossReporter.detail(kind: "system", error: secret)
        #expect(!detail.contains("top-secret-content"))
        #expect(detail.count <= EventLossReporter.maxDetail)
    }

    @Test func oneListOfStorageFaults() {
        #expect(StorageFault.isFault(fault))
        #expect(!StorageFault.isFault(refusal))
        #expect(Seals.isStorageFault(fault) == StorageFault.isFault(fault))
    }
}
