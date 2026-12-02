import AviaryKit
import Foundation

/// The host's side of `flush` and `flushed` (plan rulings H3, H7, H33; review A-14). The guest
/// is untrusted: a `flushed` counts only while a flush is pending and only with the token of
/// that flush. `frozen` and `synced` are never read to decide anything.
public struct FlushGate: Sendable {
    /// What the gate did with one `flushed`.
    public enum Verdict: Sendable, Equatable {
        case accepted
        /// Dropped, with the notice for the log. The notice holds no text from the guest.
        case dropped(String)
    }

    /// The token of the flush that waits for its answer, or nil.
    public private(set) var pending: String?

    public init() {}

    /// Starts a flush with a fresh random token and returns the message to send.
    public mutating func begin() -> Flush {
        begin(token: Self.newToken())
    }

    mutating func begin(token: String) -> Flush {
        pending = token
        return Flush(token: token)
    }

    /// Checks one `flushed` from the guest. The first one with the pending token ends the
    /// flush; anything else is dropped.
    public mutating func take(_ answer: Flushed) -> Verdict {
        guard let expected = pending else {
            return .dropped("A flushed answer came while no flush was pending; it was dropped.")
        }
        guard answer.token == expected else {
            return .dropped("A flushed answer carried another token; it was dropped.")
        }
        pending = nil
        return .accepted
    }

    /// Ends a flush without an answer, so a late `flushed` is dropped.
    public mutating func cancel() {
        pending = nil
    }

    /// Spec is silent: the token's form. 32 lower-case hex digits from the system's random
    /// source, which fits the identifier rule of `Flush.token`.
    public static func newToken() -> String {
        var generator = SystemRandomNumberGenerator()
        let high = generator.next() as UInt64
        let low = generator.next() as UInt64
        return String(format: "%016llx%016llx", high, low)
    }
}

/// How the flush of one checkpoint ended.
public enum FlushOutcome: Sendable, Equatable {
    /// The guest answered with the right token in time.
    case flushed
    /// No accepted answer within the limit.
    case noAnswer
    /// The guest answered `status` with `refused`.
    case refused
    /// The guest speaks protocol 1, which has no `flush`; nothing was sent (H33).
    case oldGuest
    /// The flush could not be sent.
    case notSent(String)
    /// The guest's messages ended: the VM stopped or its channels closed.
    case vmStopped

    /// The reason an outcome makes the checkpoint incomplete, or nil for `flushed`.
    public var incompleteReason: String? {
        switch self {
        case .flushed: nil
        case .noAnswer: "The guest did not answer flush within 5 seconds."
        case .refused: "The guest refused flush."
        case .oldGuest: "The guest agent is too old for flush (protocol 1)."
        case .notSent(let why): "The flush could not be sent: \(why)"
        case .vmStopped: "The VM stopped before the guest answered flush."
        }
    }
}

/// The guest's control channel as the checkpoint sees it. Only AviaryKit types, so the run
/// coordinator can build one without this module.
public struct CheckpointGuestPort: Sendable {
    /// The protocol number of the guest's `hello`, or nil when none was seen.
    public var protocolNumber: Int?
    public var send: @Sendable (HostControlMessage) async throws(AviaryError) -> Void
    /// The guest's control messages from now on. It ends when the VM stops or its channels
    /// close.
    public var messages: AsyncStream<GuestControlMessage>

    public init(
        protocolNumber: Int?,
        send: @escaping @Sendable (HostControlMessage) async throws(AviaryError) -> Void,
        messages: AsyncStream<GuestControlMessage>
    ) {
        self.protocolNumber = protocolNumber
        self.send = send
        self.messages = messages
    }
}

/// One `flush` and the wait for its `flushed` (H3).
public enum FlushExchange {
    /// Plan ruling H3: the host waits 5 seconds.
    public static let limit: Duration = .seconds(5)
    /// The first guest protocol that knows `flush`.
    public static let firstProtocol = 2
    /// The guest's `status` state for a refused message.
    static let refusedState = "refused"

    /// Sends `flush` with a fresh token and waits at most `limit` for the answer. `sleep` is
    /// the clock: a test passes its own. `notice` gets one line for each message dropped.
    public static func run(
        _ port: CheckpointGuestPort, limit: Duration = FlushExchange.limit,
        sleep: @escaping @Sendable (Duration) async throws -> Void,
        notice: @escaping @Sendable (String) -> Void
    ) async -> FlushOutcome {
        guard let number = port.protocolNumber, number >= firstProtocol else {
            return .oldGuest
        }
        var gate = FlushGate()
        let flush = gate.begin()
        do {
            try await port.send(.flush(flush))
        } catch {
            return .notSent(error.message)
        }
        let waiting = gate
        let messages = port.messages
        return await withTaskGroup(of: FlushOutcome?.self) { group in
            group.addTask {
                var gate = waiting
                for await message in messages {
                    if let outcome = take(message, &gate, notice) { return outcome }
                }
                return Task.isCancelled ? nil : .vmStopped
            }
            group.addTask {
                do {
                    try await sleep(limit)
                } catch {
                    return nil
                }
                return .noAnswer
            }
            var result = FlushOutcome.noAnswer
            for await outcome in group {
                if let outcome {
                    result = outcome
                    break
                }
            }
            group.cancelAll()
            return result
        }
    }

    /// One message during the wait: an outcome, or nil to wait on.
    static func take(
        _ message: GuestControlMessage, _ gate: inout FlushGate,
        _ notice: @Sendable (String) -> Void
    ) -> FlushOutcome? {
        switch message {
        case .flushed(let answer):
            switch gate.take(answer) {
            case .accepted: return .flushed
            case .dropped(let why):
                notice(why)
                return nil
            }
        case .status(let status) where status.state == refusedState:
            gate.cancel()
            return .refused
        default:
            notice("The guest sent \(message.typeName) during the checkpoint; it was dropped.")
            return nil
        }
    }
}
