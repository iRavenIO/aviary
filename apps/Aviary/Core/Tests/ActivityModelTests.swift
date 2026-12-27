import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

/// Holds one answer back until the test opens it.
private actor ActivityGate {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if opened { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        opened = true
        for waiter in waiters { waiter.resume() }
        waiters = []
    }
}

/// A daemon that answers `allEvents` with the pages the test gives it, in order.
private final class FakeAllEventsClient: AllEventsClient, @unchecked Sendable {
    typealias Answer = @Sendable (AllEventsRequest) async throws -> AllEventsPage
    private let lock = NSLock()
    private var answers: [Answer] = []
    private var seen: [AllEventsRequest] = []

    func queue(_ answer: @escaping Answer) { lock.withLock { answers.append(answer) } }
    func queue(_ page: AllEventsPage) { queue { _ in page } }
    func queue(_ error: AviaryError) { queue { _ in throw error } }

    var requests: [AllEventsRequest] { lock.withLock { seen } }

    func allEvents(_ request: AllEventsRequest) async throws -> AllEventsPage {
        let answer: Answer? = lock.withLock {
            seen.append(request)
            return answers.isEmpty ? nil : answers.removeFirst()
        }
        guard let answer else { return AllEventsPage(items: [], nextCursor: nil) }
        return try await answer(request)
    }
}

@MainActor
struct ActivityModelTests {
    nonisolated static let utc = TimeZone(identifier: "UTC")!
    /// 2026-12-03 10:15:30 UTC.
    nonisolated static let nowDate = Date(timeIntervalSince1970: 1_796_292_930)
    nonisolated static let nowMicros: EpochMicroseconds = 1_796_292_930_000_000
    nonisolated static let r1 = "run_01HZX3K5M7N9P2Q4R6S8T0V2W4"
    nonisolated static let r2 = "run_01HZX3K5M7N9P2Q4R6S8T0V2W5"

    nonisolated static func item(
        _ id: Int, run: String = "r1", agent: String = "claude-code", project: String = "web",
        title: String? = "Fix login", secondsAgo: Int = 0, kind: EventKind = .assistant
    ) -> AllEventsItem {
        let event = Event(
            runId: RunID(rawValue: run == "r1" ? r1 : r2)!, id: id,
            ts: nowMicros - EpochMicroseconds(secondsAgo) * 1_000_000,
            kind: kind, source: .hostGateway, trust: .host, summary: "step \(id)", status: .ok,
            attrs: nil)
        return AllEventsItem(event: event, agentId: agent, projectId: project, title: title)
    }

    private func model(_ client: FakeAllEventsClient, pageSize: Int = 2) -> ActivityModel {
        ActivityModel(
            client: client, pageSize: pageSize, now: { Self.nowDate }, timeZone: Self.utc)
    }

    private func settle(_ client: FakeAllEventsClient, count: Int) async {
        for _ in 0..<100_000 where client.requests.count < count { await Task.yield() }
    }

    @Test func firstPageHasRowsAndTotals() async {
        let client = FakeAllEventsClient()
        client.queue(
            AllEventsPage(
                items: [Self.item(2), Self.item(1, run: "r2", agent: "codex", project: "api")],
                nextCursor: "c1",
                totals: [
                    AgentTotals(
                        agentId: "claude-code", runs: 3, requests: 12, inputTokens: 80_000,
                        outputTokens: 4_000, costUsd: 0.42),
                    AgentTotals(agentId: "codex", runs: 1, requests: 1),
                ]))
        let activity = model(client)
        await activity.refresh()
        #expect(activity.rows.map(\.id) == ["\(Self.r1)/2", "\(Self.r2)/1"])
        #expect(activity.rows[0].step.summary == "step 2")
        #expect(activity.rows[0].timeText == "10:15:30")
        #expect(activity.rows[0].runTitle == "Fix login")
        #expect(activity.canLoadMore)
        #expect(activity.hasLoaded && !activity.isLoading && activity.errorText == nil)
        #expect(activity.totalTexts.map(\.value) == ["3 runs", "1 run"])
        #expect(activity.totalTexts[0].detail == "12 requests · 84K tokens · $0.42")
        #expect(activity.totalTexts[1].detail == "1 request")
        #expect(activity.agentChoices == ["claude-code", "codex"])
        #expect(activity.projectChoices == ["api", "web"])
        let request = client.requests[0]
        #expect(request.totals && request.cursor == nil && request.limit == 2)
        #expect(request.kinds == RunTimelineModel.filterKinds && !request.networkOnly)
    }

    @Test func loadMoreAppendsTheNextPage() async {
        let client = FakeAllEventsClient()
        client.queue(AllEventsPage(items: [Self.item(4), Self.item(3)], nextCursor: "c1"))
        client.queue(AllEventsPage(items: [Self.item(2, secondsAgo: 86_400)], nextCursor: nil))
        let activity = model(client)
        await activity.refresh()
        await activity.loadMore()
        #expect(activity.rows.map(\.id) == ["\(Self.r1)/4", "\(Self.r1)/3", "\(Self.r1)/2"])
        #expect(activity.rows[2].timeText == "2 Dec 10:15:30")
        #expect(!activity.canLoadMore)
        let next = client.requests[1]
        #expect(next.cursor == "c1" && !next.totals)
        await activity.loadMore()
        #expect(client.requests.count == 2)
    }

    @Test func filterChangeRefreshesWithTheFilter() async {
        let client = FakeAllEventsClient()
        client.queue(AllEventsPage(items: [Self.item(1)], nextCursor: "c1"))
        client.queue(AllEventsPage(items: [Self.item(9, agent: "codex")], nextCursor: nil))
        let activity = model(client)
        await activity.refresh()
        await activity.setAgent("codex")
        #expect(activity.rows.map(\.id) == ["\(Self.r1)/9"])
        let request = client.requests[1]
        #expect(request.agentId == "codex" && request.cursor == nil && request.totals)
        // The same choice again asks nothing.
        await activity.setAgent("codex")
        #expect(client.requests.count == 2)
        await activity.setProject("web")
        #expect(client.requests[2].projectId == "web" && client.requests[2].agentId == "codex")
        #expect(activity.agentChoices == ["claude-code", "codex"])
    }

    @Test func lateAnswerOfAnOlderRefreshIsDropped() async {
        let client = FakeAllEventsClient()
        let gate = ActivityGate()
        client.queue { _ in
            await gate.wait()
            return AllEventsPage(items: [Self.item(1)], nextCursor: "old")
        }
        client.queue(AllEventsPage(items: [Self.item(7, agent: "codex")], nextCursor: nil))
        let activity = model(client)
        let older = Task { await activity.refresh() }
        await settle(client, count: 1)
        await activity.setAgent("codex")
        await gate.open()
        await older.value
        #expect(activity.rows.map(\.id) == ["\(Self.r1)/7"])
        #expect(!activity.canLoadMore)
        #expect(!activity.isLoading)
    }

    @Test func errorGivesTheDaemonsSentence() async {
        let client = FakeAllEventsClient()
        client.queue(AviaryError(.internal, message: "The daemon is down."))
        let activity = model(client)
        await activity.refresh()
        #expect(activity.errorText == "The daemon is down.")
        #expect(activity.rows.isEmpty && !activity.isLoading && activity.hasLoaded)
        client.queue(AllEventsPage(items: [Self.item(1)], nextCursor: "c1"))
        await activity.refresh()
        #expect(activity.errorText == nil)
        client.queue(AviaryError(.internal, message: "Lost."))
        await activity.loadMore()
        #expect(activity.errorText == "Lost.")
        #expect(activity.rows.count == 1 && !activity.isLoadingMore)
    }

    @Test func refusedCursorStartsFromTheFirstPage() async {
        let client = FakeAllEventsClient()
        client.queue(AllEventsPage(items: [Self.item(2)], nextCursor: "stale"))
        client.queue(
            AviaryError(
                .invalidState,
                message: "The cursor is not valid for this request. Ask for the first page again."))
        client.queue(AllEventsPage(items: [Self.item(5), Self.item(4)], nextCursor: "fresh"))
        let activity = model(client)
        await activity.refresh()
        await activity.loadMore()
        #expect(client.requests.count == 3)
        #expect(client.requests[2].cursor == nil && client.requests[2].totals)
        #expect(activity.rows.map(\.id) == ["\(Self.r1)/5", "\(Self.r1)/4"])
        #expect(activity.errorText == nil && activity.canLoadMore)
    }

    @Test func timeRangeGivesMicrosecondsFromTheInjectedClock() async {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = Self.utc
        let now = Self.nowDate
        #expect(
            ActivityTimeRange.lastHour.from(now: now, calendar: calendar)
                == Self.nowMicros - 3_600_000_000)
        #expect(
            ActivityTimeRange.today.from(now: now, calendar: calendar)
                == 1_796_256_000_000_000)
        #expect(
            ActivityTimeRange.week.from(now: now, calendar: calendar)
                == Self.nowMicros - 7 * 86_400_000_000)
        #expect(ActivityTimeRange.all.from(now: now, calendar: calendar) == nil)

        let client = FakeAllEventsClient()
        let activity = model(client)
        #expect(activity.timeRange == .today)
        await activity.refresh()
        #expect(client.requests[0].from == 1_796_256_000_000_000 && client.requests[0].to == nil)
        await activity.setTimeRange(.lastHour)
        #expect(client.requests[1].from == Self.nowMicros - 3_600_000_000)
        await activity.setTimeRange(.all)
        #expect(client.requests[2].from == nil)
    }

    @Test func networkModelAsksForNetworkEventsOnly() async {
        let client = FakeAllEventsClient()
        let network = ActivityModel(
            client: client, networkOnly: true, kinds: nil, now: { Self.nowDate },
            timeZone: Self.utc)
        await network.refresh()
        #expect(client.requests[0].networkOnly && client.requests[0].kinds == nil)
        #expect(client.requests[0].limit == AllEventsRequest.defaultLimit)
    }

    @Test func noClientAsksNothing() async {
        let activity = ActivityModel(client: nil, now: { Self.nowDate }, timeZone: Self.utc)
        await activity.refresh()
        await activity.loadMore()
        #expect(activity.rows.isEmpty && !activity.isLoading && !activity.hasLoaded)
    }
}
