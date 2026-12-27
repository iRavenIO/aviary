import AviaryKit

/// Keeps Sift reports out of the second half of the inbound buffer. Reports are
/// display data: when the host reads slowly they are dropped, and the answers still fit. The free
/// room is known only when a message is queued, so one report in `probeEvery` is let through to
/// learn that the host reads again.
struct SiftReportRoom {
    static let probeEvery = 64

    private var scarce = false
    private var skipped = 0

    /// Whether the next report may be queued.
    mutating func lets() -> Bool {
        guard scarce else { return true }
        skipped += 1
        guard skipped >= Self.probeEvery else { return false }
        skipped = 0
        return true
    }

    /// Notes the room left after a message was queued.
    mutating func saw(
        _ result: AsyncStream<GuestControlMessage>.Continuation.YieldResult, limit: Int
    ) {
        switch result {
        case .enqueued(let remaining): scarce = remaining <= limit / 2
        case .dropped: scarce = true
        case .terminated: break
        @unknown default: break
        }
        if !scarce { skipped = 0 }
    }
}
