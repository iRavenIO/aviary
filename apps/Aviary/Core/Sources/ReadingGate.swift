import Foundation

/// Holds the answers that allow something until the person can have read the question.
/// A request can appear under a click or a Return that was meant for something else, and one request
/// can take the place of another. So an answer that allows counts only from `time` after the
/// question appeared; one that refuses counts at once. Each question has a gate of its own. Only the
/// time in which the question can be seen counts: one that was hidden starts again.
@MainActor @Observable
public final class ReadingGate {
    /// Seconds from the moment the question appeared.
    public nonisolated static let time: TimeInterval = 0.7

    /// The clock and the pause; a test gives its own and does not wait.
    public struct Clock: Sendable {
        public var now: @Sendable () -> TimeInterval
        public var sleep: @Sendable (TimeInterval) async -> Void

        public init(
            now: @escaping @Sendable () -> TimeInterval,
            sleep: @escaping @Sendable (TimeInterval) async -> Void
        ) {
            self.now = now
            self.sleep = sleep
        }

        /// The time since the Mac started, which nobody can set back.
        public static let real = Clock(
            now: { ProcessInfo.processInfo.systemUptime },
            sleep: { try? await Task.sleep(for: .seconds($0)) })
    }

    /// Whether the buttons that allow look ready. The answer itself asks `takes`.
    public private(set) var isOpen = false
    /// Since when the question can be seen without a break; nil while it can not.
    @ObservationIgnored private var seenSince: TimeInterval?
    /// The pause until the buttons look ready. The gate owns it, so a view that goes away can not
    /// leave the gate shut for the next appearance.
    @ObservationIgnored private(set) var waiting: Task<Void, Never>?

    public init() {}

    /// Whether time counts in a window. A dialog must also have the keyboard; the request panel
    /// never takes it, so there being visible is enough.
    public nonisolated static func counts(visible: Bool, key: Bool, needsKey: Bool) -> Bool {
        visible && (key || !needsKey)
    }

    /// The question came into sight or went out of it. Coming into sight starts the time again;
    /// the same news twice changes nothing.
    public func seen(_ seen: Bool, _ clock: Clock) {
        guard seen != (seenSince != nil) else { return }
        waiting?.cancel()
        waiting = nil
        if isOpen { isOpen = false }
        seenSince = seen ? clock.now() : nil
        guard seen else { return }
        waiting = Task {
            // A pause can end a moment early, so only what is left is waited for again.
            while !Task.isCancelled, let left = left(clock), left > 0 {
                await clock.sleep(max(left, 0.01))
            }
            if !Task.isCancelled { isOpen = true }
        }
    }

    /// Whether an answer counts now.
    public func takes(allows: Bool, _ clock: Clock) -> Bool {
        if !allows { return true }
        return left(clock).map { $0 <= 0 } ?? false
    }

    /// The seconds still to wait; nil while the question can not be seen.
    private func left(_ clock: Clock) -> TimeInterval? {
        seenSince.map { Self.time - (clock.now() - $0) }
    }
}
