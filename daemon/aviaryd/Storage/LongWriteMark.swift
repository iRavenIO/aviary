import Foundation
import Synchronization

/// A scoped mark for a write the daemon makes itself that may hold the database writer for
/// long: the delete of a run, say. While a mark is open, the log health does not show
/// `slow` and gives a commit in flight a longer limit before it counts it as a hang.
///
/// It is made before the log health exists, as `EventLossReporter` is. A mark opened before
/// `connect` is replayed to the health when it is connected.
public final class LongWriteMark: Sendable {
    private struct State {
        var depth = 0
        var begin: (@Sendable () -> Void)?
        var end: (@Sendable () -> Void)?
    }

    private let state = Mutex(State())

    public init() {}

    /// Wires the log health. Marks that are open now are opened there too.
    public func connect(begin: @escaping @Sendable () -> Void, end: @escaping @Sendable () -> Void)
    {
        let open = state.withLock { s -> Int in
            s.begin = begin
            s.end = end
            return s.depth
        }
        for _ in 0..<open { begin() }
    }

    public func begin() {
        let begin = state.withLock { s -> (@Sendable () -> Void)? in
            s.depth += 1
            return s.begin
        }
        begin?()
    }

    public func end() {
        let end = state.withLock { s -> (@Sendable () -> Void)? in
            guard s.depth > 0 else { return nil }
            s.depth -= 1
            return s.end
        }
        end?()
    }

    /// Runs `body` with the mark open; it is closed however `body` ends.
    public func scope<T>(_ body: () async throws -> T) async rethrows -> T {
        begin()
        defer { end() }
        return try await body()
    }

    /// How many marks are open now.
    public var depth: Int { state.withLock { $0.depth } }
}
