import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

/// The Timeline and Network lists page by turn (owner's request, 6 December 2026).
@Suite struct TurnPagingTests {
    private static let runId = RunID(rawValue: "run_01HZX3K5M7N9P2Q4R6S8T0V2W4")!

    private static func step(_ id: Int, turn: Int) -> Event {
        Event(
            runId: runId, id: id, ts: EpochMicroseconds(Double(id) * 1_000_000), kind: .assistant,
            source: .hostGateway, trust: .host, summary: "s", status: .ok,
            attrs: .object(["turn": .int(Int64(turn))]))
    }

    private let paging = TurnPaging(events: [
        step(10, turn: 1), step(20, turn: 2), step(30, turn: 3),
    ])

    @Test func rowBelongsToTheTurnBeforeIt() {
        #expect(paging.turn(of: 5) == nil)
        #expect(paging.turn(of: 10) == 1)
        #expect(paging.turn(of: 25) == 2)
        #expect(paging.turn(of: 99) == 3)
    }

    @Test func cutKeepsTheNewestTurns() {
        let ids = [35, 31, 30, 22, 20, 12, 5]
        #expect(paging.cut(ids: ids, shown: 1) == (3, true))
        #expect(paging.cut(ids: ids, shown: 2) == (5, true))
        #expect(paging.cut(ids: ids, shown: 3) == (6, true))
        #expect(paging.cut(ids: ids, shown: 4) == (7, false))
    }

    @Test func dividersOpenEachTurn() {
        #expect(paging.dividers(ids: [35, 30, 22, 12, 5]) == [35: 3, 22: 2, 12: 1])
    }
}
