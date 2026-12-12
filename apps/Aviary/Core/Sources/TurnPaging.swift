import AviaryKit
import Foundation

/// The Timeline and Network lists show the newest turn first and load the turn before when the
/// person reaches the end (owner's request, 6 December 2026): a long run no longer draws every
/// row at once. A row belongs to the turn whose first agent step came at or before it, by event
/// id; rows before the first turn form one group of their own.
public struct TurnPaging: Sendable, Equatable {
    /// How many turns a list shows at first.
    public static let firstPage = 1

    /// The id of the first agent step of each turn, ascending by id.
    let firstIds: [Int]
    let turns: [Int]

    public init(events: [Event]) {
        var first: [Int: Int] = [:]
        for event in events where EventRows.agentKinds.contains(event.kind) {
            guard !SessionUse.isSide(event),
                let turn = EventRows.intAttr(event, TraceKeys.turn), turn > 0
            else { continue }
            if let seen = first[turn], seen <= event.id { continue }
            first[turn] = event.id
        }
        let sorted = first.sorted { $0.value < $1.value }
        firstIds = sorted.map(\.value)
        turns = sorted.map(\.key)
    }

    /// The turn of the row with this event id; nil before the first turn.
    public func turn(of id: Int) -> Int? {
        var low = 0
        var high = firstIds.count
        while low < high {
            let mid = (low + high) / 2
            if firstIds[mid] <= id { low = mid + 1 } else { high = mid }
        }
        return low == 0 ? nil : turns[low - 1]
    }

    /// How many of the newest-first `ids` fall in the newest `shown` turn groups, and whether
    /// older rows are left.
    public func cut(ids: [Int], shown: Int) -> (count: Int, hasMore: Bool) {
        var groups = 0
        var last: Int?? = .none
        for (index, id) in ids.enumerated() {
            let turn = self.turn(of: id)
            if last == .none || last! != turn {
                groups += 1
                if groups > max(shown, 1) { return (index, true) }
                last = .some(turn)
            }
        }
        return (ids.count, false)
    }

    /// The rows that open a turn's block in a newest-first list, with the turn's number: the
    /// first row of each group that belongs to a turn.
    public func dividers(ids: [Int]) -> [Int: Int] {
        var out: [Int: Int] = [:]
        var last: Int?? = .none
        for id in ids {
            let turn = self.turn(of: id)
            if last == .none || last! != turn, let turn { out[id] = turn }
            last = .some(turn)
        }
        return out
    }
}
