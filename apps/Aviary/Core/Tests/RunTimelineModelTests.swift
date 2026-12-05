import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

/// A daemon that holds a list of events and answers `events` like the real one.
final class FakeEventsClient: EventsClient, @unchecked Sendable {
    private let lock = NSLock()
    private var all: [Event] = []
    private var stateValue: RunState = .running
    private var coverageValue = NetworkCoverage()
    private var failing = false
    private var refreshedOverride: [Int: Event] = [:]
    private(set) var requests: [EventsRequest] = []
    private(set) var coverageCalls = 0

    var state: RunState {
        get { lock.withLock { stateValue } }
        set { lock.withLock { stateValue = newValue } }
    }
    func add(_ events: [Event]) { lock.withLock { all += events } }
    func fail(_ value: Bool) { lock.withLock { failing = value } }
    func setCoverage(_ value: NetworkCoverage) { lock.withLock { coverageValue = value } }
    func replace(_ event: Event) {
        lock.withLock {
            if let at = all.firstIndex(where: { $0.id == event.id }) { all[at] = event }
        }
    }
    var requestCount: Int { lock.withLock { requests.count } }

    func events(_ request: EventsRequest) async throws -> EventsPage {
        try lock.withLock {
            requests.append(request)
            if failing { throw AviaryError(.internal, message: "The daemon is down.") }
            let pool = all.filter { e in request.kinds.map { $0.contains(e.kind) } ?? true }
            let refreshed = pool.filter { request.refreshIds.contains($0.id) }
            if let tail = request.tail {
                let chosen = Array(pool.suffix(tail))
                return EventsPage(
                    events: chosen, refreshed: [], lastId: chosen.last?.id ?? request.afterId,
                    hasMore: false, state: stateValue)
            }
            let newer = pool.filter { $0.id > request.afterId }
            let page = Array(newer.prefix(request.limit))
            return EventsPage(
                events: page, refreshed: refreshed, lastId: page.last?.id ?? request.afterId,
                hasMore: newer.count > page.count, state: stateValue)
        }
    }

    func networkCoverage(runId: String) async throws -> NetworkCoverage {
        lock.withLock {
            coverageCalls += 1
            return coverageValue
        }
    }
}

/// Stands in for the 500 ms timer: a poll waits until the test lets one through.
actor TickGate {
    private var permits = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private(set) var waiting = 0

    func wait() async {
        if permits > 0 {
            permits -= 1
            return
        }
        waiting += 1
        await withCheckedContinuation { waiters.append($0) }
        waiting -= 1
    }

    func release() {
        if waiters.isEmpty { permits += 1 } else { waiters.removeFirst().resume() }
    }
}

/// Waits (by yielding, not by timing) until `condition` holds.
@MainActor func eventually(_ condition: @MainActor () -> Bool) async {
    for _ in 0..<20_000 {
        if condition() { return }
        try? await Task.sleep(nanoseconds: 100_000)
    }
}

@MainActor @Suite struct RunTimelineModelTests {
    private func make(
        _ client: FakeEventsClient, active: Bool = true, gate: TickGate = TickGate()
    ) -> RunTimelineModel {
        RunTimelineModel(
            client: client, runId: EventFixtures.runId.rawValue, runActive: active,
            timeZone: EventFixtures.utc, sleep: { _ in await gate.wait() })
    }

    @Test func firstLoadAsksForTheNewest2000() async {
        let client = FakeEventsClient()
        client.add((1...5).map { EventFixtures.event($0) })
        let model = make(client)
        await model.refresh()
        #expect(client.requests.count == 1)
        #expect(client.requests[0].tail == 2000)
        #expect(model.rows.map(\.id) == [5, 4, 3, 2, 1])
        #expect(model.hasLoaded)
    }

    /// The Timeline shows only the newest notice of a changed Mac copy.
    @Test func onlyTheNewestMacCopyNoticeIsARow() async throws {
        let client = FakeEventsClient()
        func notice(_ id: Int, count: Int) throws -> Event {
            var event = try #require(
                MacCopyChange(runId: EventFixtures.runId.rawValue, count: count, paths: [])
                    .event(at: Int64(id) * 1_000_000))
            event.id = id
            return event
        }
        client.add([EventFixtures.event(1), try notice(2, count: 44), EventFixtures.event(3)])
        client.add([try notice(4, count: 45), EventFixtures.event(5), try notice(6, count: 48)])
        let model = make(client)
        await model.refresh()
        #expect(model.rows.map(\.id).sorted() == [1, 3, 5, 6])
        client.add([try notice(7, count: 50)])
        await model.refresh()
        #expect(model.rows.map(\.id).sorted() == [1, 3, 5, 7])
    }

    @Test func pollUsesAfterIdAndMergesById() async {
        let client = FakeEventsClient()
        client.add((1...3).map { EventFixtures.event($0) })
        let model = make(client)
        await model.refresh()
        client.add([EventFixtures.event(4), EventFixtures.event(5)])
        await model.refresh()
        #expect(client.requests[1].afterId == 3)
        #expect(client.requests[1].tail == nil)
        #expect(model.rows.map(\.id) == [5, 4, 3, 2, 1])
        // The same events delivered again do not appear twice.
        await model.refresh()
        #expect(model.rows.count == 5)
    }

    @Test func refreshesTheRowsThatAreStillRunning() async {
        let client = FakeEventsClient()
        client.add([
            EventFixtures.event(1, status: .ok),
            EventFixtures.event(2, kind: .tool, summary: "call", status: .running),
        ])
        let model = make(client)
        await model.refresh()
        #expect(model.rows[0].isRunning)
        client.replace(EventFixtures.event(2, kind: .tool, summary: "call done", status: .ok))
        await model.refresh()
        #expect(client.requests[1].refreshIds == [2])
        #expect(model.rows[0].summary == "call done" && !model.rows[0].isRunning)
        await model.refresh()
        #expect(client.requests[2].refreshIds.isEmpty)
    }

    @Test func endedRunLoadsOnceAndStartsNoTimer() async {
        let client = FakeEventsClient()
        client.state = .completed
        client.add([EventFixtures.event(1)])
        let gate = TickGate()
        let model = make(client, active: false, gate: gate)
        model.show()
        await eventually { model.hasLoaded && !model.isPolling }
        #expect(client.requestCount == 1)
        #expect(await gate.waiting == 0)
        #expect(model.rows.count == 1)
    }

    @Test func activeRunPollsOnTheTimerAndStopsWhenHidden() async {
        let client = FakeEventsClient()
        client.add([EventFixtures.event(1)])
        let gate = TickGate()
        let model = make(client, gate: gate)
        model.show()
        await eventually { model.hasLoaded }
        #expect(client.requestCount == 1)
        client.add([EventFixtures.event(2)])
        await gate.release()
        await eventually { model.rows.count == 2 }
        #expect(client.requestCount == 2)
        model.hide()
        #expect(!model.isPolling)
        await gate.release()
        await gate.release()
        for _ in 0..<50 { await Task.yield() }
        #expect(client.requestCount == 2)
    }

    @Test func pollingStopsWhenTheRunEnds() async {
        let client = FakeEventsClient()
        client.add([EventFixtures.event(1)])
        let gate = TickGate()
        let model = make(client, gate: gate)
        model.show()
        await eventually { model.hasLoaded }
        client.state = .completed
        client.add([EventFixtures.event(2, kind: .lifecycle, summary: "Run completed (exit 0)")])
        await gate.release()
        await eventually { model.rows.count == 2 && !model.isPolling }
        #expect(!model.isPolling)
        #expect(client.requestCount == 2)
    }

    @Test func filtersByKindErrorAndSearch() async {
        let client = FakeEventsClient()
        client.add([
            EventFixtures.event(1, kind: .lifecycle, summary: "Run started", source: .hostVM),
            EventFixtures.net(2, host: "registry.npmjs.org"),
            EventFixtures.event(3, kind: .blocked, summary: "CONNECT evil.test", status: .blocked),
            EventFixtures.event(4, kind: .alert, summary: "Something odd", status: .error),
        ])
        let model = make(client)
        await model.refresh()
        #expect(model.rows.count == 4)
        model.selectedKinds = [.net, .blocked]
        #expect(model.rows.map(\.id) == [3, 2])
        model.selectedKinds = []
        model.errorsOnly = true
        #expect(model.rows.map(\.id) == [4, 3])
        model.errorsOnly = false
        model.searchText = "NPMJS"
        #expect(model.rows.map(\.id) == [2])
        model.searchText = ""
        #expect(model.rows.count == 4)
        #expect(!model.hasFilter)
    }

    @Test func countsNewEventsWhileScrolledUp() async {
        let client = FakeEventsClient()
        client.add((1...3).map { EventFixtures.event($0) })
        let model = make(client)
        await model.refresh()
        #expect(model.newEventCount == 0)
        model.setFollowing(false)
        client.add([EventFixtures.event(4), EventFixtures.event(5)])
        await model.refresh()
        #expect(model.newEventCount == 2)
        client.add([EventFixtures.event(6)])
        await model.refresh()
        #expect(model.newEventCount == 3)
        model.setFollowing(true)
        #expect(model.newEventCount == 0)
        client.add([EventFixtures.event(7)])
        await model.refresh()
        #expect(model.newEventCount == 0)
    }

    @Test func aFailedLoadShowsAnErrorAndLaterRecovers() async {
        let client = FakeEventsClient()
        client.add([EventFixtures.event(1)])
        client.fail(true)
        let model = make(client)
        await model.refresh()
        #expect(model.errorText == "The daemon is down." && !model.hasLoaded)
        client.fail(false)
        await model.refresh()
        #expect(model.errorText == nil && model.hasLoaded && model.rows.count == 1)
    }

    @Test func keepsAtMostTheCapAndCountsWhatItDropped() async {
        let client = FakeEventsClient()
        client.add((1...10).map { EventFixtures.event($0) })
        let model = RunTimelineModel(
            client: client, runId: EventFixtures.runId.rawValue, runActive: true,
            timeZone: EventFixtures.utc, maxKept: 6, sleep: { _ in })
        await model.refresh()
        #expect(model.rows.map(\.id) == [10, 9, 8, 7, 6, 5])
        #expect(model.droppedCount == 4)
        client.add([EventFixtures.event(11)])
        await model.refresh()
        #expect(model.rows.map(\.id) == [11, 10, 9, 8, 7, 6])
        #expect(model.droppedCount == 5)
    }

    @Test func rowsAreBuiltOncePerEventAndDetailsOnDemand() async {
        let client = FakeEventsClient()
        client.add((1...3).map { EventFixtures.event($0) })
        let model = make(client)
        await model.refresh()
        let before = model.rows
        model.searchText = "event 2"
        #expect(model.rows.map(\.id) == [2])
        model.searchText = ""
        // The same rows come back from the cache, equal to the first build.
        #expect(model.rows == before)
        #expect(model.rows[0].details.first?.key == "id")
    }

    // MARK: Newest first (ruling L13)

    /// A network record is written when its exchange ends, so its id is later than a tool
    /// row written while it ran; the rows still go by time, newest on top.
    @Test func rowsGoByTimeNewestFirstNotById() async {
        let client = FakeEventsClient()
        client.add(Self.toolThenLateNet)
        let model = make(client)
        await model.refresh()
        #expect(model.rows.map(\.id) == [1, 2])
        #expect(model.rows.map(\.time) == ["10:16:05", "10:15:57"])
    }

    /// The count of new rows goes by id: a late row with an older time lands below the top
    /// and still counts.
    @Test func newCountCountsALateRowWithAnOlderTime() async {
        let client = FakeEventsClient()
        client.add([EventFixtures.event(1, kind: .tool, summary: "Bash", at: 35)])
        let model = make(client)
        await model.refresh()
        model.setFollowing(false)
        client.add([
            EventFixtures.event(2, kind: .tool, summary: "Read", at: 50),
            EventFixtures.event(3, at: 27),
        ])
        await model.refresh()
        #expect(model.rows.map(\.id) == [2, 1, 3])
        #expect(model.newEventCount == 2)
        model.setFollowing(true)
        #expect(model.newEventCount == 0)
        client.add([EventFixtures.event(4, at: 10)])
        model.setFollowing(false)
        await model.refresh()
        #expect(model.rows.map(\.id) == [2, 1, 3, 4])
        #expect(model.newEventCount == 1)
    }

    /// Previous is the row above (newer), Next the row below (older), in the visible order.
    @Test func previousAndNextFollowTheVisibleOrder() async {
        let client = FakeEventsClient()
        client.add([
            EventFixtures.event(1, at: 10), EventFixtures.event(2, at: 30),
            EventFixtures.event(3, at: 20),
        ])
        let model = make(client)
        await model.refresh()
        let ids = model.rows.map(\.id)
        #expect(ids == [2, 3, 1])
        #expect(EventRows.neighbour(of: 3, in: ids, step: -1) == 2)
        #expect(EventRows.neighbour(of: 3, in: ids, step: 1) == 1)
        #expect(EventRows.neighbour(of: 2, in: ids, step: -1) == nil)
        #expect(EventRows.neighbour(of: 1, in: ids, step: 1) == nil)
    }

    /// A tool event (id 1, 35 s) and a net event written later (id 2, 27 s, ending at 40 s).
    static var toolThenLateNet: [Event] {
        let tool = EventFixtures.event(1, kind: .tool, summary: "Bash", at: 35)
        var net = EventFixtures.net(2)
        net.ts = EventFixtures.base + 27_000_000
        net.endTs = EventFixtures.base + 40_000_000
        return [tool, net]
    }
}
