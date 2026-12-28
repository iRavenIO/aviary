import Foundation

/// When the server was last asked for the policy, and why that failed.
public struct PolicyAsked: Sendable, Equatable {
    public let at: Date
    public let failure: PolicyFetchFailure?
}

/// Asks for the policy when started, then every 15 minutes; sooner after a failure, and while the
/// daemon holds no document it can read.
actor PolicySync {
    static let interval = Duration.seconds(900)
    /// The most that the first question of a start of the app, or of a wake, waits.
    static let firstSpread = Duration.seconds(5)
    /// How far a repeat moves to either side, as a part of the interval.
    static let repeatSpread = 0.1

    private let server: URL
    private let source: any PolicySource
    private let receiver: any PolicyReceiver
    private let outbox: PolicyOutbox
    private let pause: @Sendable (Duration) async throws -> Void
    private let now: @Sendable () -> Date
    /// From 0 up to 1.
    private let random: @Sendable () -> Double

    private(set) var asked: PolicyAsked?
    private var etag: String?
    private var loop: Task<Void, Never>?
    /// The question that runs: a second caller joins it, so that no late answer passes a newer one.
    private var running: (number: Int, task: Task<PolicyAnswer, Never>)?
    private var questions = 0
    /// Counts the callers that joined a running question.
    private(set) var joined = 0
    var isAsking: Bool { running != nil }
    /// Counts the times of forgetting. An answer of an earlier time is dropped.
    private var generation = 0
    /// Set by a forgetting until the next start: a sign-out that still waits must not be undone by
    /// a fetch, while the library still has the session.
    private var forgotten = false

    init(
        server: URL, source: any PolicySource, receiver: any PolicyReceiver, outbox: PolicyOutbox,
        clock: any Clock<Duration>, now: @escaping @Sendable () -> Date,
        random: @escaping @Sendable () -> Double
    ) {
        self.server = server
        self.source = source
        self.receiver = receiver
        self.outbox = outbox
        self.pause = { try await clock.sleep(for: $0) }
        self.now = now
        self.random = random
    }

    /// Starts the round. A round that runs is started again. With `spread` the first question
    /// waits a few seconds at most, so that many Macs do not ask in the same second.
    func start(spread: Bool = false) {
        forgotten = false
        loop?.cancel()
        let pause = pause
        let random = random
        let first = spread ? Self.firstSpread.scaled(by: random()) : .zero
        loop = Task { [weak self] in
            if first > .zero {
                do { try await pause(first) } catch { return }
            }
            var waits = Backoff()
            while !Task.isCancelled {
                // Not cancelled with the round: a fetch that is cut off would be told to the daemon
                // as a failure.
                let next = await Task { await self?.round() ?? .usual }.value
                if Task.isCancelled { return }
                let wait: Duration
                switch next {
                case .afterFailure: wait = waits.take()
                case .afterRefusal: wait = min(waits.take(), Self.interval)
                case .usual:
                    waits = Backoff()
                    wait = Self.interval.scaled(by: 1 + (random() - 0.5) * 2 * Self.repeatSpread)
                }
                do { try await pause(wait) } catch { return }
            }
        }
    }

    /// Asks again soon, after the Mac woke. Nothing when no round runs.
    func wake() {
        guard loop != nil else { return }
        start(spread: true)
    }

    private enum Next { case usual, afterFailure, afterRefusal }

    /// One question of the round, and when the next one is to come.
    private func round() async -> Next {
        switch await fetch() {
        case .failed: .afterFailure
        case .notSignedIn: .usual
        // A refused document and no good one before it: nothing starts until another is taken.
        case .document, .notChanged, .none:
            await receiver.held() == .unreadable ? .afterRefusal : .usual
        }
    }

    @discardableResult func fetch() async -> PolicyAnswer {
        guard !forgotten else { return .notSignedIn }
        if let running {
            joined += 1
            return await running.task.value
        }
        questions += 1
        let number = questions
        // Read here: a sign-out may run before the task does.
        let started = generation
        let task = Task {
            let answer = await ask(started: started)
            if running?.number == number { running = nil }
            return answer
        }
        running = (number, task)
        return await task.value
    }

    private func ask(started: Int) async -> PolicyAnswer {
        guard started == generation else { return .notSignedIn }
        var tag = etag
        // A daemon that does not hold the document gets it again, not "not changed".
        if tag != nil, await receiver.held() != .document { tag = nil }
        guard started == generation else { return .notSignedIn }
        let answer = await source.fetch(etag: tag)
        guard started == generation else { return .notSignedIn }
        let server = server
        let receiver = receiver
        let time = now()
        switch answer {
        case .document(let data, let tag):
            etag = tag
            asked = PolicyAsked(at: time, failure: nil)
            await outbox.send { await receiver.take(data, from: server, fetchedAt: time) }
        case .none:
            etag = nil
            asked = PolicyAsked(at: time, failure: nil)
            await outbox.send { await receiver.take(nil, from: server, fetchedAt: time) }
        case .failed(let reason):
            // The next good fetch hands the document over again.
            etag = nil
            asked = PolicyAsked(at: time, failure: reason)
            await outbox.send { await receiver.reportFetchFailure(reason, from: server, at: time) }
        case .notChanged:
            asked = PolicyAsked(at: time, failure: nil)
            await receiver.unchanged()
        case .notSignedIn: await forget()
        }
        return answer
    }

    func forget() async {
        generation += 1
        forgotten = true
        etag = nil
        asked = nil
        running = nil
        loop?.cancel()
        loop = nil
        let server = server
        let receiver = receiver
        await outbox.send { await receiver.forget(server: server) }
    }
}

extension Duration {
    fileprivate func scaled(by factor: Double) -> Duration {
        let parts = components
        let seconds = Double(parts.seconds) + Double(parts.attoseconds) / 1e18
        return .milliseconds(Int((seconds * factor * 1000).rounded()))
    }
}
