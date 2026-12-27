import AviaryKit
import Foundation
import Synchronization

/// The one gate of the start-up recovery. The listener opens before
/// the recovery; `hello` answers at once, and every other call waits here until the recovery
/// has ended. The gate opens once. A failed recovery opens it with the error, and each call
/// then answers with that error.
final class StartGate: Sendable {
    private struct Values {
        var closed: Bool
        var failure: AviaryError?
        var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    }
    private let values: Mutex<Values>

    /// A gate that is closed while `starting` is true. The default is open.
    init(starting: Bool = false) {
        values = Mutex(Values(closed: starting))
    }

    /// True until the gate has opened.
    var isStarting: Bool { values.withLock { $0.closed } }

    /// How many calls wait now. For tests.
    var waiting: Int { values.withLock { $0.waiters.count } }

    /// Opens the gate. `failure` is the recovery's error, if it failed. Later calls do nothing.
    func open(failure: AviaryError? = nil) {
        let waiting = values.withLock { values -> [CheckedContinuation<Void, Never>] in
            guard values.closed else { return [] }
            values.closed = false
            values.failure = failure
            defer { values.waiters = [:] }
            return Array(values.waiters.values)
        }
        for waiter in waiting { waiter.resume() }
    }

    /// Returns when the gate is open, or throws the recovery's error.
    func wait() async throws(AviaryError) {
        let token = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let open = values.withLock { values -> Bool in
                    guard values.closed else { return true }
                    values.waiters[token] = continuation
                    return false
                }
                if open { continuation.resume() }
            }
        } onCancel: {
            let waiter = values.withLock { $0.waiters.removeValue(forKey: token) }
            waiter?.resume()
        }
        // A waiter cancelled while the gate is still closed must not go on to its
        // handler before the recovery has ended.
        let (closed, failure) = values.withLock { ($0.closed, $0.failure) }
        if let failure { throw failure }
        if closed {
            throw AviaryError(
                .invalidState, message: "Aviary is starting: recovering runs a stopped Aviary left."
            )
        }
    }
}
