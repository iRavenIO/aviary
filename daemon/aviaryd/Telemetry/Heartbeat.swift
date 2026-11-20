import AviaryKit

/// The clock of the guest channels: time since an arbitrary start.
///
/// Heartbeat age is measured on a clock that does not advance while the Mac sleeps (ADR 0007),
/// so a sleep is never mistaken for a guest that stopped answering. Tests inject their own.
public protocol TelemetryClock: Sendable {
    /// The time since the clock's start.
    func now() -> Duration
    /// Waits for `duration` on this clock. Throws `CancellationError` when the task is cancelled.
    func sleep(for duration: Duration) async throws
}

/// The real clock: `SuspendingClock`, which stands still while the Mac sleeps (ADR 0007).
public struct SuspendingTelemetryClock: TelemetryClock {
    private let origin: SuspendingClock.Instant

    public init() {
        origin = SuspendingClock.now
    }

    public func now() -> Duration {
        origin.duration(to: SuspendingClock.now)
    }

    public func sleep(for duration: Duration) async throws {
        try await SuspendingClock().sleep(for: duration)
    }
}

/// What the host knows about the guest's heartbeat (spec 11.4, 14.3).
///
/// The guest sends a `heartbeat` control message on port 1020 every 2 seconds (plan ruling Q3).
/// The monitor keeps when the last one arrived, on a `TelemetryClock`, and says whether the
/// guest has been silent for too long. A silent guest is only reported, never stopped
/// (amendment B18, plan ruling Q9).
public struct HeartbeatMonitor: Sendable {
    /// How often the guest sends a heartbeat (spec 11.4).
    public static let interval: Duration = .seconds(2)

    /// Spec is silent: how long the guest may stay silent before the VM is reported as "no
    /// response from the VM". Amendment B18 leaves the exact value to M1's measurements (task 32);
    /// until then it is 30 seconds, 15 missed heartbeats.
    public static let defaultSilence: Duration = .seconds(30)

    /// When the last heartbeat arrived, or when the clock was last reset.
    public private(set) var lastSeen: Duration?
    /// The sequence number of the last heartbeat.
    public private(set) var lastSequence: Int?
    /// Heartbeats received since the monitor was made.
    public private(set) var received = 0

    public init() {}

    /// Starts the age again at `now`: when the guest says hello, and when the Mac wakes (ADR 0007:
    /// "heartbeat timers reset").
    public mutating func reset(now: Duration) {
        lastSeen = now
    }

    /// Records one heartbeat that arrived at `now`.
    ///
    /// Spec is silent: what a sequence number that does not rise means. A guest agent that
    /// restarted starts again from 1, so the monitor takes every heartbeat as a sign of life and
    /// only keeps the number.
    public mutating func record(_ heartbeat: GuestHeartbeat, now: Duration) {
        lastSeen = now
        lastSequence = heartbeat.sequence
        received += 1
    }

    /// The time since the last heartbeat (or the last reset), or `nil` before either.
    public func age(now: Duration) -> Duration? {
        guard let lastSeen else { return nil }
        return now > lastSeen ? now - lastSeen : .zero
    }

    /// True when the guest has sent nothing for at least `silence`.
    public func isSilent(now: Duration, silence: Duration = defaultSilence) -> Bool {
        guard let age = age(now: now) else { return false }
        return age >= silence
    }
}
