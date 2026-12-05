import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import Foundation
import SwiftUI
import Testing

/// Answers `allEvents` with one fixed page of network events.
private final class FixedNetworkClient: AllEventsClient, @unchecked Sendable {
    let page: AllEventsPage
    init(page: AllEventsPage) { self.page = page }
    func allEvents(_ request: AllEventsRequest) async throws -> AllEventsPage { page }
}

/// Renders the Network page (premium plan, task C3) in both colour schemes to `.build/render/`:
/// the map, the filters and the hosts that two agents reached.
@MainActor @Suite struct AllNetworkRenderTests {
    nonisolated static let utc = TimeZone(identifier: "UTC")!
    /// 2026-12-03 10:15:30 UTC.
    nonisolated static let now = Date(timeIntervalSince1970: 1_796_292_930)
    nonisolated static let nowMicros: EpochMicroseconds = 1_796_292_930_000_000

    static func item(
        _ id: Int, run: String, agent: String, project: String, host: String, address: String,
        kind: EventKind = .net, status: EventStatus = .ok, secondsAgo: Int
    ) -> AllEventsItem {
        let event = Event(
            runId: RunID(rawValue: run)!, id: id,
            ts: nowMicros - EpochMicroseconds(secondsAgo) * 1_000_000, kind: kind,
            source: .hostGateway, trust: .host, summary: host, status: status,
            attrs: .object(["host": .string(host), "address": .string(address)]))
        return AllEventsItem(event: event, agentId: agent, projectId: project)
    }

    static var page: AllEventsPage {
        let claude = "run_01HZX3K5M7N9P2Q4R6S8T0V2W4"
        let codex = "run_01HZX3K5M7N9P2Q4R6S8T0V2W5"
        return AllEventsPage(
            items: [
                item(
                    50, run: codex, agent: "codex", project: "notes-api",
                    host: "api.openai.com", address: "104.18.33.45", secondsAgo: 4),
                item(
                    49, run: claude, agent: "claude-code", project: "notes-web",
                    host: "api.anthropic.com", address: "160.79.104.10", secondsAgo: 9),
                item(
                    48, run: claude, agent: "claude-code", project: "notes-web",
                    host: "registry.npmjs.org", address: "104.16.24.34", secondsAgo: 20),
                item(
                    47, run: codex, agent: "codex", project: "notes-api",
                    host: "tracker.example.com", address: "185.60.216.35", kind: .blocked,
                    secondsAgo: 31),
                item(
                    46, run: claude, agent: "claude-code", project: "notes-web",
                    host: "registry.npmjs.org", address: "104.16.24.34", status: .blocked,
                    secondsAgo: 60),
                item(
                    45, run: claude, agent: "claude-code", project: "notes-web",
                    host: "api.openai.com", address: "104.18.33.45", secondsAgo: 90_000),
            ],
            nextCursor: "next",
            totals: [
                AgentTotals(agentId: "claude-code", runs: 2, requests: 4),
                AgentTotals(agentId: "codex", runs: 1, requests: 2),
            ])
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func full(scheme: ColorScheme) async throws {
        let model = AllNetworkModel(
            client: FixedNetworkClient(page: Self.page), geo: GeoDataLoader.shared,
            now: { Self.now }, timeZone: Self.utc)
        await model.refresh()
        #expect(model.hosts.count == 4)
        #expect(
            model.hosts.first { $0.id == "api.openai.com" }?.agentIds == [
                "claude-code", "codex",
            ])
        #expect(model.canLoadMore)
        try ShellRenderTests.render(
            AllNetworkPage(model: model), name: "all-network-full", scheme: scheme, width: 1040,
            height: 1300)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func empty(scheme: ColorScheme) async throws {
        let model = AllNetworkModel(
            client: FixedNetworkClient(page: AllEventsPage(items: [], nextCursor: nil)),
            geo: GeoDataLoader.shared, now: { Self.now }, timeZone: Self.utc)
        await model.refresh()
        try ShellRenderTests.render(
            AllNetworkPage(model: model), name: "all-network-empty", scheme: scheme, width: 1040,
            height: 1000)
    }
}
