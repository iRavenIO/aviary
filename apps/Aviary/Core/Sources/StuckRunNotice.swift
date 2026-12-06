import AviaryKit
import Foundation

/// A run whose agent keeps sending requests that the gateway blocks for the same reason.
public struct StuckRun: Equatable, Sendable {
    /// The host the blocked requests went to, as the Network tab shows it.
    public let host: String
    /// The reason of the blocks, as the Network tab shows it. May be empty.
    public let reason: String
    /// How many blocked requests in a row, newest first, went to `host` for `reason`.
    public let count: Int

    public init(host: String, reason: String, count: Int) {
        self.host = host
        self.reason = reason
        self.count = count
    }
}

/// The run page's notice of a stuck run: the gateway blocks the agent's requests to one host
/// again and again for one reason, and the agent retries without end.
public enum StuckRunNotice {
    /// How many blocks in a row, for one host and one reason, make a run stuck.
    public static let threshold = 4

    /// The stuck run of the events, or nil. Only network requests count (`net` and `blocked`,
    /// not `dns`). The newest blocked request names the host and the reason. The run is stuck
    /// when the newest `threshold` blocked requests to that host all have that reason and no
    /// request to that host that was neither blocked nor an error came after the oldest of them.
    public static func latest(in events: [Event]) -> StuckRun? {
        let requests =
            events
            .filter { $0.kind == .net || $0.kind == .blocked }
            .sorted { ($0.ts, $0.id) < ($1.ts, $1.id) }
        guard let newest = requests.last(where: EventRows.isBlocked) else { return nil }
        let first = EventRows.networkRow(newest)
        // Spec is silent: a blocked request without a host names nothing to show.
        guard !first.host.isEmpty else { return nil }
        var count = 0
        for event in requests.reversed() {
            let row = EventRows.networkRow(event)
            guard row.host == first.host else { continue }
            if row.isBlocked {
                guard row.reason == first.reason else { break }
                count += 1
            } else if !row.isError {
                break
            }
        }
        guard count >= threshold else { return nil }
        return StuckRun(host: first.host, reason: first.reason, count: count)
    }

    /// The notice's sentence.
    public static func text(_ run: StuckRun) -> String {
        let reason = run.reason.trimmingCharacters(in: .whitespaces)
        let blocked =
            reason.isEmpty
            ? "The agent's requests to \(run.host) are blocked."
            : "The agent's requests to \(run.host) are blocked: \(reason)."
        return blocked + " It keeps retrying and cannot go on. Stop the run and start a new one."
    }
}
