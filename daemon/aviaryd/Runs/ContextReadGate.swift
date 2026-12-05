import AviaryKit
import Foundation

/// The host's side of `contextList` and `contextRead` and their answers (rulings S6, S7, S9 of
/// the context plan). The guest is untrusted: an answer counts only while a request is pending,
/// only with the number of that request and only of the kind asked for. Everything else is
/// dropped. The gate is pure: the caller keeps the time limit with its own sleep and calls
/// `expire` when it is over.
public struct ContextReadGate: Sendable {
    /// Ruling S7: the host waits 10 seconds for an answer.
    public static let limit: Duration = .seconds(10)

    /// The kind of a request, and so the kind of answer it takes.
    public enum Kind: Sendable, Equatable {
        /// `contextList`, answered by `contextListed`.
        case list
        /// `contextRead`, answered by `contextData`.
        case read
    }

    /// The request that waits for its answer.
    public struct Pending: Sendable, Equatable {
        public var request: Int
        public var kind: Kind
    }

    /// What the gate did with one answer.
    public enum Verdict: Sendable, Equatable {
        case accepted
        /// Dropped, with the line for the log. The line holds nothing from the guest.
        case dropped(String)
    }

    public private(set) var pending: Pending?
    /// The number of the last request. Numbers start at 1 and only grow, so a late answer to
    /// an earlier request never matches a later one.
    private var lastRequest = 0

    public init() {}

    /// Starts a request and returns its number, or nil while another request is pending.
    public mutating func begin(_ kind: Kind) -> Int? {
        guard pending == nil else { return nil }
        // Spec is silent: the range of `request`. The wire takes 0 to `maxSafeInteger`; a run
        // never sends that many requests, but the number starts again at 1 rather than leave it.
        lastRequest = lastRequest >= GuestLimits.maxSafeInteger ? 1 : lastRequest + 1
        pending = Pending(request: lastRequest, kind: kind)
        return lastRequest
    }

    /// Checks one message from the guest. The first answer of the right kind with the pending
    /// number ends the request; anything else is dropped.
    public mutating func take(_ message: GuestControlMessage) -> Verdict {
        let kind: Kind
        let request: Int
        switch message {
        case .contextListed(let listed):
            kind = .list
            request = listed.request
        case .contextData(let data):
            kind = .read
            request = data.request
        default:
            return .dropped("A guest message that is no context answer was dropped.")
        }
        guard let expected = pending else {
            return .dropped("A context answer came while no request was pending; it was dropped.")
        }
        guard request == expected.request else {
            return .dropped("A context answer carried another request number; it was dropped.")
        }
        guard kind == expected.kind else {
            return .dropped("A context answer of the wrong kind came; it was dropped.")
        }
        pending = nil
        return .accepted
    }

    /// Ends request `request` when it is still pending, so its answer is dropped when it comes.
    /// True when it ended it.
    public mutating func expire(_ request: Int) -> Bool {
        guard pending?.request == request else { return false }
        pending = nil
        return true
    }

    /// Ends any pending request.
    public mutating func cancel() {
        pending = nil
    }
}
