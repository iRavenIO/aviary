import AviaryKit
import Foundation

/// The kept connection of a client and the calls that use it.
///
/// All calls of a client share one connection. A call that fails or runs out of time retires
/// the connection: no new call gets it. It is closed only when no call uses it any more, so one
/// slow read never closes the connection under a start or an apply that is still waiting for
/// its answer. Closing it under such a call made the daemon take the start's client for gone
/// and stop the run it had just started.
final class ConnectionLeases<Connection: AnyObject>: @unchecked Sendable {
    private let lock = NSLock()
    private var kept: Connection?
    private var users: [ObjectIdentifier: Int] = [:]
    private var retired: Set<ObjectIdentifier> = []
    private let closeConnection: (Connection) -> Void

    init(close: @escaping (Connection) -> Void) {
        closeConnection = close
    }

    /// The kept connection, or a new one from `make` when there is none, with one more user.
    /// `reused` is true for a connection that was kept from an earlier call.
    func acquire(make: () throws -> Connection) rethrows -> (Connection, reused: Bool) {
        try lock.withLock {
            let reused = kept != nil
            let connection = try kept ?? make()
            kept = connection
            users[ObjectIdentifier(connection), default: 0] += 1
            return (connection, reused)
        }
    }

    /// One user of `connection` is done. A retired connection with no user left is closed.
    func release(_ connection: Connection) {
        let close = lock.withLock { () -> Bool in
            let id = ObjectIdentifier(connection)
            let left = (users[id] ?? 1) - 1
            users[id] = left > 0 ? left : nil
            guard left <= 0, retired.contains(id) else { return false }
            retired.remove(id)
            return true
        }
        if close { closeConnection(connection) }
    }

    /// No new call gets `connection`. It is closed now when no call uses it, otherwise when the
    /// last of its users releases it.
    func retire(_ connection: Connection) {
        if lock.withLock({ retireLocked(connection) }) { closeConnection(connection) }
    }

    /// Retires the kept connection, if any, in one locked step.
    func retireKept() {
        let toClose = lock.withLock { () -> Connection? in
            guard let connection = kept else { return nil }
            return retireLocked(connection) ? connection : nil
        }
        if let toClose { closeConnection(toClose) }
    }

    /// True when `connection` has no user and must be closed now.
    private func retireLocked(_ connection: Connection) -> Bool {
        let id = ObjectIdentifier(connection)
        if kept === connection { kept = nil }
        guard users[id] == nil else {
            retired.insert(id)
            return false
        }
        return true
    }

    /// The number of calls that use `connection`. For tests.
    func userCount(_ connection: Connection) -> Int {
        lock.withLock { users[ObjectIdentifier(connection)] ?? 0 }
    }
}

/// The answer of `call`, or `CallTimedOut` once `limit` seconds have passed, whichever comes
/// first. The late answer of a call that ran out of time is dropped; the call itself ends when
/// its connection is closed.
struct CallTimedOut: Error {}

func firstOf<T: Sendable>(
    limit: TimeInterval, _ call: @escaping @Sendable () async throws -> T
) async throws -> T {
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, Error>) in
        let once = ResumeOnce(continuation)
        let timer = Task {
            try? await Task.sleep(nanoseconds: UInt64(max(0, limit) * 1_000_000_000))
            guard !Task.isCancelled else { return }
            once.resume(.failure(CallTimedOut()))
        }
        Task {
            do {
                let value = try await call()
                timer.cancel()
                once.resume(.success(value))
            } catch {
                timer.cancel()
                once.resume(.failure(error))
            }
        }
    }
}

/// The reads that are open now, by kind. A second one of the same kind waits for the first
/// answer: a busy service gets no second copy of a request it has not answered.
final class OpenReads: @unchecked Sendable {
    private let lock = NSLock()
    private var open: [String: (number: Int, task: Task<any Sendable, Error>)] = [:]
    private var next = 0

    /// A write is under way or done: what is open now may answer from before it, so a later
    /// read of any kind asks again.
    func forget() {
        lock.withLock { open = [:] }
    }

    func shared<T: Sendable>(
        _ kind: String, _ call: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let task = lock.withLock { () -> Task<any Sendable, Error> in
            if let entry = open[kind] { return entry.task }
            let number = next
            next += 1
            let task = Task<any Sendable, Error> {
                // Only its own entry: a later read of the kind may be open by now.
                defer {
                    self.lock.withLock {
                        if self.open[kind]?.number == number { self.open[kind] = nil }
                    }
                }
                return try await call()
            }
            open[kind] = (number, task)
            return task
        }
        let value = try await task.value
        guard let typed = value as? T else {
            throw AviaryError(.internal, message: "A shared read answered with another type.")
        }
        return typed
    }
}

private final class ResumeOnce<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?

    init(_ continuation: CheckedContinuation<T, Error>) {
        self.continuation = continuation
    }

    func resume(_ result: Result<T, Error>) {
        let taken = lock.withLock { () -> CheckedContinuation<T, Error>? in
            defer { continuation = nil }
            return continuation
        }
        guard let taken else { return }
        taken.resume(with: result)
    }
}
