import Foundation

/// The growing waits after a failure: one minute, doubled each time, at most one hour.
struct Backoff: Sendable {
    private var next = Duration.seconds(60)
    mutating func take() -> Duration {
        defer { next = min(next * 2, .seconds(3600)) }
        return next
    }
}

/// The calls of the receiver, one after the other. A call that was not kept is made again after
/// growing waits, until it is kept or a newer call was made. One outbox serves every server, so that
/// no repeat for an old server comes after a call for a new one.
actor PolicyOutbox {
    private let pause: @Sendable (Duration) async throws -> Void
    private var latest = 0
    private var tail: Task<Bool, Never>?
    private var repeating: Task<Void, Never>?

    init(clock: any Clock<Duration>) {
        self.pause = { try await clock.sleep(for: $0) }
    }

    /// Returns after the first try.
    func send(_ call: @escaping @Sendable () async -> Bool) async {
        latest += 1
        let mine = latest
        repeating?.cancel()
        repeating = nil
        if await attempt(call) || mine != latest { return }
        let pause = pause
        repeating = Task { [weak self] in
            var waits = Backoff()
            while !Task.isCancelled {
                do { try await pause(waits.take()) } catch { return }
                if await self?.again(mine, call) ?? true { return }
            }
        }
    }

    private func again(_ mine: Int, _ call: @escaping @Sendable () async -> Bool) async -> Bool {
        guard mine == latest else { return true }
        return await attempt(call)
    }

    private func attempt(_ call: @escaping @Sendable () async -> Bool) async -> Bool {
        let before = tail
        let next = Task {
            _ = await before?.value
            return await call()
        }
        tail = next
        return await next.value
    }
}
