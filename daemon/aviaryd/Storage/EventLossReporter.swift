import AviaryKit
import Foundation
import GRDB
import Synchronization

/// The one list of faults of the storage itself (disk full, I/O, a damaged file, read only), as
/// opposed to a fault of one row's data. Such a fault may have rolled back a caller's whole
/// transaction, so it is never swallowed and the log health hears of it.
public enum StorageFault {
    public static func isFault(_ error: Error) -> Bool {
        guard let error = error as? DatabaseError else { return false }
        switch error.resultCode {
        case .SQLITE_FULL, .SQLITE_IOERR, .SQLITE_CORRUPT, .SQLITE_NOTADB, .SQLITE_CANTOPEN,
            .SQLITE_READONLY:
            return true
        default:
            return false
        }
    }
}

/// The one failure path of an event written outside the gateway's record sink. A failed
/// write is never silent: a storage fault goes to the log health, and any failure becomes a loss
/// of the run with `what` = `event`, written by the record sink's loss accounting.
///
/// It is made before the log health and the sink exist (as `LogHealthRelay` is). A report made
/// before `connect` is kept and delivered by it, in order.
public final class EventLossReporter: Sendable {
    /// Tells the log health that a write failed, with a short reason.
    public typealias HealthSink = @Sendable (String) -> Void
    /// Notes one lost event of `run`, with the reason's detail (the event's kind and the error).
    public typealias LossSink = @Sendable (RunID, String) -> Void

    /// Reports kept before `connect`; the oldest go first when this is exceeded.
    static let maxPending = 10_000
    static let maxDetail = 200

    private struct Report: Sendable {
        /// Nil for a storage fault that is not an event (a run's move): health only, no loss.
        let run: RunID?
        let detail: String
        let fault: Bool
    }

    private struct State {
        var health: HealthSink?
        var loss: LossSink?
        var pending: [Report] = []
    }

    private let state = Mutex(State())
    private let log: @Sendable (String) -> Void

    /// `log` gets one line per report, at once, so a failure after the record sink closed (when
    /// the loss cannot be written any more) still leaves a trace in the daemon log.
    public init(log: @escaping @Sendable (String) -> Void = { _ in }) {
        self.log = log
    }

    /// Wires the log health and the loss accounting, and delivers every report made before.
    public func connect(health: @escaping HealthSink, loss: @escaping LossSink) {
        let pending = state.withLock { s -> [Report] in
            s.health = health
            s.loss = loss
            defer { s.pending = [] }
            return s.pending
        }
        for report in pending { deliver(report, health: health, loss: loss) }
    }

    /// An event of kind `kind` of `run` could not be written. Never throws and never blocks.
    public func eventNotWritten(run: RunID, kind: String, error: any Error) {
        let report = Report(
            run: run, detail: Self.detail(kind: kind, error: error),
            fault: StorageFault.isFault(error))
        log("event not written: run \(run.rawValue): \(report.detail)")
        let wired = state.withLock { s -> (HealthSink, LossSink)? in
            if let health = s.health, let loss = s.loss { return (health, loss) }
            s.pending.append(report)
            if s.pending.count > Self.maxPending { s.pending.removeFirst() }
            return nil
        }
        if let (health, loss) = wired { deliver(report, health: health, loss: loss) }
    }

    /// A write that is not an event failed (a run's move, say). Only a storage fault is
    /// reported, to the log health; nothing becomes a loss.
    public func writeFault(what: String, error: any Error) {
        guard StorageFault.isFault(error) else { return }
        let detail = Self.detail(kind: what, error: error)
        log("write failed: \(detail)")
        let report = Report(run: nil, detail: detail, fault: true)
        let wired = state.withLock { s -> (HealthSink, LossSink)? in
            if let health = s.health, let loss = s.loss { return (health, loss) }
            s.pending.append(report)
            return nil
        }
        if let (health, loss) = wired { deliver(report, health: health, loss: loss) }
    }

    private func deliver(_ report: Report, health: HealthSink, loss: LossSink) {
        guard let run = report.run else {
            health("a write of the run records failed: \(report.detail)")
            return
        }
        if report.fault {
            health("an event of run \(run.rawValue) was not written: \(report.detail)")
        }
        loss(run, report.detail)
    }

    /// The event's kind and the error, with no statement, argument or file content.
    static func detail(kind: String, error: any Error) -> String {
        let text: String
        if let error = error as? DatabaseError {
            text =
                "SQLite error \(error.extendedResultCode.rawValue): "
                + (error.message ?? "unknown")
        } else if let error = error as? AviaryError {
            text = "\(error.code.rawValue): \(error.message)"
        } else {
            text = String(describing: type(of: error))
        }
        let line = text.replacingOccurrences(of: "\n", with: " ")
        return String("\(kind): \(line)".prefix(maxDetail))
    }
}
