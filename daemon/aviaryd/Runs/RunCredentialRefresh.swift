import AviaryCredentials
import AviaryKit
import Foundation

// Premium plan ruling G5, amendment C53: a linked sign-in's token lives a few hours, so a long
// run would fail when it ends. Before it ends the daemon reads the linked item again, without a
// prompt, and gives av-injector the new token with `set-credential`.
//
// The timer is the only trigger. A 401 from upstream does not start a read: the daemon never
// sees the agent's responses, and a read on every 401 would let the guest make it read at will.

extension RunHostKeychain {
    /// Reads the item or file of a link way again, without a prompt, for the refresh of a
    /// running run. Nil for a way that is not a link. Uses only what `resolve` uses: the access
    /// token and its expiry, never the refresh token.
    static func reader(
        _ choice: RunAgentCredential.Choice?, slot: String, links: HostKeychainLinks,
        files: RunHostFile.Reader = .live
    ) -> (@Sendable () throws(AviaryError) -> Resolved)? {
        if let file = choice?.fileSource {
            let item = file.item
            let prefix = file.tokenPrefix
            return { () throws(AviaryError) -> Resolved in
                let token = try files.read(item, tokenPrefix: prefix)
                return Resolved(
                    secret: token.secret, expiresAt: token.expiresAt, account: token.account)
            }
        }
        guard let link = choice?.linkSource else { return nil }
        let source = link.source
        let prefix = link.tokenPrefix
        return { () throws(AviaryError) -> Resolved in
            let token = try links.read(
                source, tokenPrefix: prefix, slot: slot, mode: .withoutPrompt)
            return Resolved(secret: token.secret, expiresAt: token.expiresAt)
        }
    }
}

/// Renews the tokens of a run's linked slots while the run lives. It holds no token: a token
/// read anew is pushed and dropped at once.
final class LinkedCredentialRefresher: Sendable {
    /// One slot whose secret was read from a link.
    struct Slot: Sendable {
        /// The gateway's slot name, the one the run's `injector-config` named.
        let name: String
        /// The expiry of the token the run holds now.
        let expiresAt: Date
        /// Reads the linked item again, without a prompt.
        let read: @Sendable () throws(AviaryError) -> RunHostKeychain.Resolved
    }

    /// The time and the waits, injected so tests run with no real time.
    struct Clock: Sendable {
        var now: @Sendable () -> Date
        /// Waits the seconds given; throws when the task is cancelled.
        var sleep: @Sendable (TimeInterval) async throws -> Void

        static let live = Clock(
            now: { Date() },
            sleep: { seconds in
                // `Task.sleep(for:)` uses the continuous clock, which goes on while the Mac
                // sleeps; the loop below checks the wall clock again after every wait.
                try await Task.sleep(for: .milliseconds(Int64((seconds * 1000).rounded(.up))))
            })
    }

    /// How long before the expiry the item is read again. Spec is silent: five minutes, from
    /// the task brief of A4-R2.
    static let lead: TimeInterval = 5 * 60
    /// The wait between two reads that gave no newer token. Spec is silent: 60 seconds.
    static let retry: TimeInterval = 60

    private let task: Task<Void, Never>

    /// Nil when no slot was read from a link: such a run gets no refresher. `push` gives the
    /// gateway a new secret. It may run before the run's gateway does: a push refused with
    /// `invalidState` (no VM yet, gateway not running) is tried again after `retry`, with a
    /// token read anew. Any other failed push ends the refresher after one `notice`, and the
    /// gateway's own failure handling reports the run. `notice` is also called once per run of
    /// failed reads.
    static func start(
        slots: [Slot], clock: Clock = .live,
        push: @escaping @Sendable (String, Secret) throws(AviaryError) -> Void,
        notice: @escaping @Sendable () -> Void
    ) -> LinkedCredentialRefresher? {
        guard !slots.isEmpty else { return nil }
        return LinkedCredentialRefresher(slots: slots, clock: clock, push: push, notice: notice)
    }

    private init(
        slots: [Slot], clock: Clock,
        push: @escaping @Sendable (String, Secret) throws(AviaryError) -> Void,
        notice: @escaping @Sendable () -> Void
    ) {
        task = Task {
            await withTaskGroup(of: Bool.self) { group in
                for slot in slots {
                    group.addTask {
                        await Self.keep(slot, clock: clock, push: push, notice: notice)
                    }
                }
                // A failed push ends every slot's loop.
                for await pushFailed in group where pushFailed {
                    group.cancelAll()
                }
            }
        }
    }

    /// Stops the refresher. Safe to repeat.
    func cancel() {
        task.cancel()
    }

    /// Waits until the refresher has ended, for tests.
    func ended() async {
        await task.value
    }

    /// The loop of one slot. Returns true when it gave up after a failed push, false when it
    /// was cancelled.
    private static func keep(
        _ slot: Slot, clock: Clock,
        push: @Sendable (String, Secret) throws(AviaryError) -> Void,
        notice: @Sendable () -> Void
    ) async -> Bool {
        var expiresAt = slot.expiresAt
        var warned = false
        do {
            while true {
                let mark = expiresAt.addingTimeInterval(-lead)
                // Nothing is read before the mark. The wall clock is checked again after
                // every wait, since the Mac may have slept.
                while clock.now() < mark {
                    try await clock.sleep(mark.timeIntervalSince(clock.now()))
                }
                // Read again every `retry` seconds until a newer token comes.
                while true {
                    try Task.checkCancellation()
                    var refused = false
                    if let next = newer(than: expiresAt, slot.read) {
                        do throws(AviaryError) {
                            try push(slot.name, next.secret)
                        } catch  where error.code == .invalidState {
                            // Review of A4-R2, point 1: the gateway does not run yet (the token
                            // ends within five minutes of the start) or has no VM. Read and push
                            // again after `retry`, while the run lives. The token goes out of
                            // scope before the wait, so none is held during it.
                            refused = true
                        } catch {
                            // Giving up for any reason but the run's end: the person is told.
                            notice()
                            return true
                        }
                        if !refused {
                            expiresAt = next.expiresAt
                            warned = false
                            break
                        }
                    }
                    if !refused && !warned {
                        warned = true
                        notice()
                    }
                    try await clock.sleep(retry)
                }
            }
        } catch {
            return false
        }
    }

    /// The token read now when it ends later than `expiresAt`; nil for a failed read, a token
    /// with no expiry, or one with the same or an earlier expiry.
    private static func newer(
        than expiresAt: Date,
        _ read: @Sendable () throws(AviaryError) -> RunHostKeychain.Resolved
    ) -> (secret: Secret, expiresAt: Date)? {
        guard let fresh = try? read(), let next = fresh.expiresAt, next > expiresAt else {
            return nil
        }
        return (fresh.secret, next)
    }
}
