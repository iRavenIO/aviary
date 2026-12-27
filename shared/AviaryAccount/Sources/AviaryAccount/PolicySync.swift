import Foundation

/// Asks for the policy at once when started, then once a day; after a failure sooner.
actor PolicySync {
    static let interval = Duration.seconds(86_400)

    private let server: URL
    private let source: any PolicySource
    private let receiver: any PolicyReceiver
    private let outbox: PolicyOutbox
    private let pause: @Sendable (Duration) async throws -> Void
    private let now: @Sendable () -> Date

    private var etag: String?
    private var loop: Task<Void, Never>?
    /// Counts the times of forgetting. An answer of an earlier time is dropped.
    private var generation = 0
    /// Set by a forgetting until the next start: a sign-out that still waits must not be undone by
    /// a fetch, while the library still has the session.
    private var forgotten = false

    init(
        server: URL, source: any PolicySource, receiver: any PolicyReceiver, outbox: PolicyOutbox,
        clock: any Clock<Duration>, now: @escaping @Sendable () -> Date
    ) {
        self.server = server
        self.source = source
        self.receiver = receiver
        self.outbox = outbox
        self.pause = { try await clock.sleep(for: $0) }
        self.now = now
    }

    /// Starts the daily round, with a fetch at once. A round that runs is started again.
    func start() {
        forgotten = false
        loop?.cancel()
        let pause = pause
        loop = Task { [weak self] in
            var waits = Backoff()
            while !Task.isCancelled {
                let wait: Duration
                if case .failed = await self?.fetch() {
                    wait = waits.take()
                } else {
                    waits = Backoff()
                    wait = Self.interval
                }
                do { try await pause(wait) } catch { return }
            }
        }
    }

    @discardableResult func fetch() async -> PolicyAnswer {
        guard !forgotten else { return .notSignedIn }
        let asked = generation
        let answer = await source.fetch(etag: etag)
        guard asked == generation else { return .notSignedIn }
        let server = server
        let receiver = receiver
        let time = now()
        switch answer {
        case .document(let data, let tag):
            etag = tag
            await outbox.send { await receiver.take(data, from: server, fetchedAt: time) }
        case .none:
            etag = nil
            await outbox.send { await receiver.take(nil, from: server, fetchedAt: time) }
        case .failed(let reason):
            // The next good fetch hands the document over again.
            etag = nil
            await outbox.send { await receiver.reportFetchFailure(reason, from: server, at: time) }
        case .notChanged: break
        case .notSignedIn: await forget()
        }
        return answer
    }

    func forget() async {
        generation += 1
        forgotten = true
        etag = nil
        loop?.cancel()
        loop = nil
        let server = server
        let receiver = receiver
        await outbox.send { await receiver.forget(server: server) }
    }
}
