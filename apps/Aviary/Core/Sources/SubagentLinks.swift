import AviaryKit
import Foundation

/// One `Agent` call with the subagent requests that fall in its time window
/// The gateway does not name the call a request belongs to, so a request is
/// linked to every call whose window holds it: from the call's event to its result event, or
/// to the end of the run while no result has come. Event ids follow time within a run, so the
/// window is a range of ids.
public struct SubagentCall: Sendable, Equatable, Identifiable {
    public let row: SubagentRow
    /// The ids of the subagent requests in the window, oldest first.
    public let requestIds: [Int]
    /// The ids among them that another call's window holds too.
    public let shared: Set<Int>

    public var id: Int { row.id }
    public var requestCount: Int { requestIds.count }
    public var hasShared: Bool { !shared.isEmpty }
}

public enum SubagentLinks {
    public static let sharedWindow = "shared window"

    /// One call per `Agent` row of `SubagentList`, in order.
    public static func calls(events: [Event]) -> [SubagentCall] {
        let rows = SubagentList.rows(events: events)
        guard !rows.isEmpty else { return [] }
        var resultOf: [String: Int] = [:]
        for event in events where EventRows.isToolResult(event) {
            if let use = event.toolUseId, resultOf[use] == nil { resultOf[use] = event.id }
        }
        let useOf = Dictionary(
            events.compactMap { event in event.toolUseId.map { (event.id, $0) } },
            uniquingKeysWith: { first, _ in first })
        let requests = events.filter { $0.kind == .context && ContextLane.of($0) == .subagent }
            .map(\.id).sorted()
        // The window of each call: ids above the call, up to its result. Each call finds its
        // slice of the sorted requests by binary search, and a difference array counts how many
        // windows hold each request, so the work is linear in the output, not requests times
        // calls.
        func firstIndex(where test: (Int) -> Bool) -> Int {
            var low = 0
            var high = requests.count
            while low < high {
                let mid = (low + high) / 2
                if test(requests[mid]) { high = mid } else { low = mid + 1 }
            }
            return low
        }
        var slices: [Range<Int>] = []
        var delta = [Int](repeating: 0, count: requests.count + 1)
        for row in rows {
            let end = useOf[row.id].flatMap { resultOf[$0] } ?? Int.max
            let low = firstIndex { $0 > row.id }
            let high = max(low, firstIndex { $0 >= end })
            slices.append(low..<high)
            delta[low] += 1
            delta[high] -= 1
        }
        var holders = [Int](repeating: 0, count: requests.count)
        var running = 0
        for index in requests.indices {
            running += delta[index]
            holders[index] = running
        }
        return zip(rows, slices).map { row, slice in
            SubagentCall(
                row: row, requestIds: Array(requests[slice]),
                shared: Set(slice.filter { holders[$0] > 1 }.map { requests[$0] }))
        }
    }

    /// The name of each linked request, for the turns list. A shared request names every call
    /// that holds it and says so.
    public static func names(_ calls: [SubagentCall]) -> [Int: String] {
        var holders: [Int: [String]] = [:]
        for call in calls {
            for id in call.requestIds { holders[id, default: []].append(call.row.name) }
        }
        return holders.mapValues { names in
            names.count == 1
                ? names[0]
                : Array(Set(names)).sorted().joined(separator: " or ")
                    + " (\(sharedWindow))"
        }
    }

    /// The series of the call's newest request alone, with the run's start record, so the "Now"
    /// card can show it. The request is read as a main one: its class is dropped. Nil when the
    /// call has no request with tokens.
    public static func nowSeries(call: SubagentCall, events: [Event]) -> ContextSeries? {
        let byId = Dictionary(events.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        guard
            let newest = call.requestIds.reversed().compactMap({ byId[$0] }).first(where: {
                ContextSeries.count($0, TraceKeys.contextTokens) != nil
            }),
            case .object(var attrs)? = newest.attrs
        else { return nil }
        attrs[TraceKeys.requestClass] = nil
        var event = newest
        event.attrs = .object(attrs)
        let starts = events.filter { $0.kind == .lifecycle }
        return ContextSeries(events: starts + [event])
    }
}
