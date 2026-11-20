import AviaryKit

/// The host side of the events channel, port 1022 where spec 14.3 says 1026 (amendment A1), as
/// a pure state machine. `GuestChannels` drives it with the events of each connection and sends
/// the acknowledgements it asks for.
///
/// Spec 14.3: every event carries a sequence number; the host acknowledges every 64 messages or
/// every 100 ms; the guest keeps up to 8 MiB of unacknowledged events and sends them again after
/// a reconnect; a gap raises the GAP event of section 11.2.
///
/// The state lives as long as the VM, not as long as one connection, so events the guest sends
/// again after a reconnect are recognised and dropped.
public struct EventIngest: Sendable {
    /// Spec 14.3: acknowledge after this many messages.
    public static let defaultAckEvery = 64
    /// Spec 14.3: acknowledge at the latest this long after the first unacknowledged message.
    public static let defaultAckInterval: Duration = .milliseconds(100)

    /// What became of one event.
    public enum Outcome: Sendable, Equatable {
        /// The next event in order. The caller passes it on.
        case accepted
        /// An event the host already has, sent again after a reconnect. The caller drops it.
        case duplicate
        /// An event that follows a gap: the events in `missing` never arrived and will not
        /// arrive, since the guest sends in order. Spec is silent on the event itself: the
        /// caller passes it on and reports the gap.
        case acceptedAfterGap(missing: ClosedRange<Int>)
    }

    /// The result of `receive`.
    public struct Receipt: Sendable, Equatable {
        public var outcome: Outcome
        /// An acknowledgement to send now, because `ackEvery` messages arrived.
        public var acknowledgement: EventAcknowledgement?
        /// True when this message started the wait for a timed acknowledgement. The caller then
        /// calls `acknowledgementIfDue(now:)` once `ackInterval` has passed.
        public var startsTimer: Bool
    }

    public let ackEvery: Int
    public let ackInterval: Duration

    /// The highest sequence number received. Sequence numbers start at 1 (task 2), so 0 means
    /// nothing has arrived yet.
    public private(set) var lastSequence = 0
    /// Messages received since the last acknowledgement. Spec is silent on duplicates: they
    /// count, so a guest that sends old events again still gets acknowledgements.
    public private(set) var unacknowledged = 0
    /// When the timed acknowledgement is due, or `nil` when none is waiting.
    public private(set) var ackDeadline: Duration?

    public init(
        ackEvery: Int = EventIngest.defaultAckEvery,
        ackInterval: Duration = EventIngest.defaultAckInterval
    ) {
        self.ackEvery = max(ackEvery, 1)
        self.ackInterval = ackInterval
    }

    /// Takes the event with `sequence` at time `now`.
    public mutating func receive(sequence: Int, now: Duration) -> Receipt {
        let outcome: Outcome
        if sequence <= lastSequence {
            outcome = .duplicate
        } else if sequence == lastSequence + 1 {
            outcome = .accepted
            lastSequence = sequence
        } else {
            outcome = .acceptedAfterGap(missing: (lastSequence + 1)...(sequence - 1))
            lastSequence = sequence
        }

        unacknowledged += 1
        if unacknowledged >= ackEvery {
            return Receipt(
                outcome: outcome, acknowledgement: acknowledge(), startsTimer: false)
        }
        var startsTimer = false
        if ackDeadline == nil {
            ackDeadline = now + ackInterval
            startsTimer = true
        }
        return Receipt(outcome: outcome, acknowledgement: nil, startsTimer: startsTimer)
    }

    /// The timed acknowledgement, when one is due at `now`.
    public mutating func acknowledgementIfDue(now: Duration) -> EventAcknowledgement? {
        guard unacknowledged > 0, let ackDeadline, now >= ackDeadline else { return nil }
        return acknowledge()
    }

    /// Called when an events connection ends. The count of unacknowledged messages starts again,
    /// since the guest sends them again on the next connection. `lastSequence` is kept.
    public mutating func connectionEnded() {
        unacknowledged = 0
        ackDeadline = nil
    }

    private mutating func acknowledge() -> EventAcknowledgement {
        unacknowledged = 0
        ackDeadline = nil
        return EventAcknowledgement(sequence: lastSequence)
    }
}
