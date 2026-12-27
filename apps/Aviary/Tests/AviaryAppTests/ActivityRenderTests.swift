import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import Foundation
import SwiftUI
import Testing

/// Answers `allEvents` with one fixed page: steps of two agents and their totals.
final class FixedAllEventsClient: AllEventsClient, @unchecked Sendable {
    let page: AllEventsPage
    init(page: AllEventsPage) { self.page = page }
    func allEvents(_ request: AllEventsRequest) async throws -> AllEventsPage { page }
}

/// Renders the Activity page in both colour schemes to
/// `.build/render/`: the totals of two agents, the filters and a list of their steps.
@MainActor @Suite struct ActivityRenderTests {
    nonisolated static let utc = TimeZone(identifier: "UTC")!
    /// 2026-12-03 10:15:30 UTC.
    nonisolated static let now = Date(timeIntervalSince1970: 1_796_292_930)
    nonisolated static let nowMicros: EpochMicroseconds = 1_796_292_930_000_000

    static func item(
        _ id: Int, run: String, agent: String, project: String, title: String?,
        kind: EventKind, summary: String, secondsAgo: Int, status: EventStatus = .ok
    ) -> AllEventsItem {
        let event = Event(
            runId: RunID(rawValue: run)!, id: id,
            ts: nowMicros - EpochMicroseconds(secondsAgo) * 1_000_000, kind: kind,
            source: .hostGateway, trust: .host, summary: summary, status: status, attrs: nil)
        return AllEventsItem(event: event, agentId: agent, projectId: project, title: title)
    }

    static var page: AllEventsPage {
        let claude = "run_01HZX3K5M7N9P2Q4R6S8T0V2W4"
        let codex = "run_01HZX3K5M7N9P2Q4R6S8T0V2W5"
        return AllEventsPage(
            items: [
                item(
                    41, run: claude, agent: "claude-code", project: "notes-web",
                    title: "Fix the login form", kind: .assistant,
                    summary: "I will check the form's handler first.", secondsAgo: 5),
                item(
                    40, run: claude, agent: "claude-code", project: "notes-web",
                    title: "Fix the login form", kind: .tool, summary: "Read src/login.ts",
                    secondsAgo: 12),
                item(
                    17, run: codex, agent: "codex", project: "notes-api", title: nil,
                    kind: .net, summary: "POST api.openai.com/v1/responses · 200 · 4.1 KB",
                    secondsAgo: 30),
                item(
                    16, run: codex, agent: "codex", project: "notes-api", title: nil,
                    kind: .blocked, summary: "Blocked tracker.example.com", secondsAgo: 44,
                    status: .error),
                item(
                    39, run: claude, agent: "claude-code", project: "notes-web",
                    title: "Fix the login form", kind: .user, summary: "Fix the login form",
                    secondsAgo: 90_000),
            ],
            nextCursor: "next",
            totals: [
                AgentTotals(
                    agentId: "claude-code", runs: 3, requests: 48, inputTokens: 812_000,
                    outputTokens: 24_500, costUsd: 4.37),
                AgentTotals(agentId: "codex", runs: 1, requests: 9),
            ])
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func full(scheme: ColorScheme) async throws {
        let model = ActivityModel(
            client: FixedAllEventsClient(page: Self.page), now: { Self.now },
            timeZone: Self.utc)
        await model.refresh()
        #expect(model.rows.count == 5)
        #expect(model.canLoadMore)
        try ShellRenderTests.render(
            ActivityPage(model: model), name: "activity-full", scheme: scheme, width: 1040,
            height: 900)
        try D3PagesRenderTests.everyWidth(
            ActivityPage(model: model), "activity", scheme, height: 900)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func empty(scheme: ColorScheme) async throws {
        let model = ActivityModel(
            client: FixedAllEventsClient(page: AllEventsPage(items: [], nextCursor: nil)),
            now: { Self.now }, timeZone: Self.utc)
        await model.refresh()
        try ShellRenderTests.render(
            ActivityPage(model: model), name: "activity-empty", scheme: scheme, width: 1040,
            height: 700)
        try D3PagesRenderTests.drawStates(
            ActivityPage(model: model), "activity-empty", scheme)
        // A choice that finds nothing offers the way back.
        await model.setAgent("codex")
        try D3PagesRenderTests.drawStates(
            ActivityPage(model: model), "activity-nothing-found", scheme)
        let away = ActivityModel(client: nil, now: { Self.now }, timeZone: Self.utc)
        try D3PagesRenderTests.drawStates(
            ActivityPage(model: away), "activity-loading", scheme)
    }

    @Test func sessionNameFallsBackToAgentAndProject() {
        let item = Self.item(
            1, run: "run_01HZX3K5M7N9P2Q4R6S8T0V2W5", agent: "codex", project: "notes-api",
            title: nil, kind: .net, summary: "GET", secondsAgo: 0)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = Self.utc
        let row = ActivityModel.row(
            item, today: calendar.startOfDay(for: Self.now), calendar: calendar)
        let expected = RunTitle.title(
            agent: RunsRowMapper.agentName("codex"), project: "notes-api")
        #expect(ActivityRowView(row: row).sessionName == expected)
    }
}
