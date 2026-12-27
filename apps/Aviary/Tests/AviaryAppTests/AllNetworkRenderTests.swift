import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import Foundation
import SwiftUI
import Testing

/// Answers `networkHosts` with one fixed page of hosts and `allEvents` with one fixed page of
/// network events.
final class FixedNetworkClient: AllEventsClient, NetworkHostsClient, @unchecked Sendable {
    let hosts: NetworkHostsPage
    let page: AllEventsPage
    init(hosts: NetworkHostsPage, page: AllEventsPage) {
        self.hosts = hosts
        self.page = page
    }
    func allEvents(_ request: AllEventsRequest) async throws -> AllEventsPage { page }
    func networkHosts(_ request: NetworkHostsRequest) async throws -> NetworkHostsPage { hosts }
}

/// Renders the Network page and the requests of one host
/// in both colour schemes to `.build/render/`: the map, the filters, one row per host with its
/// small timeline, and the sheet of a host.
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

    static func summary(
        _ host: String, runs: Int, requests: Int, blocked: Int = 0, down: Int64, up: Int64,
        secondsAgo: Int, buckets: [Int], addresses: [String]
    ) -> NetworkHostSummary {
        let last = nowMicros - EpochMicroseconds(secondsAgo) * 1_000_000
        return NetworkHostSummary(
            host: host, runs: runs, requests: requests, blocked: blocked, bytesUp: up,
            bytesDown: down, firstTs: last - 3_600_000_000, lastTs: last, buckets: buckets,
            addresses: addresses)
    }

    static func spread(_ values: [Int: Int]) -> [Int] {
        (0..<NetworkHostSummary.bucketCount).map { values[$0] ?? 0 }
    }

    static var hosts: NetworkHostsPage {
        NetworkHostsPage(
            rows: [
                summary(
                    "api.openai.com", runs: 2, requests: 14, down: 2_400_000, up: 180_000,
                    secondsAgo: 4, buckets: spread([2: 1, 10: 3, 20: 4, 23: 6]),
                    addresses: ["104.18.33.45"]),
                summary(
                    "api.anthropic.com", runs: 1, requests: 9, down: 980_000, up: 64_000,
                    secondsAgo: 9, buckets: spread([0: 2, 1: 3, 22: 4]),
                    addresses: ["160.79.104.10"]),
                summary(
                    "registry.npmjs.org", runs: 1, requests: 31, blocked: 1, down: 12_800_000,
                    up: 9_000, secondsAgo: 20, buckets: spread([5: 12, 6: 18, 7: 1]),
                    addresses: ["104.16.24.34"]),
                summary(
                    "tracker.example.com", runs: 1, requests: 2, blocked: 2, down: 0, up: 0,
                    secondsAgo: 31, buckets: spread([15: 2]), addresses: []),
            ],
            nextCursor: "next", windowStart: nowMicros - 86_400_000_000, windowEnd: nowMicros,
            unplacedBlocked: 2)
    }

    static var requests: AllEventsPage {
        let claude = "run_01HZX3K5M7N9P2Q4R6S8T0V2W4"
        let codex = "run_01HZX3K5M7N9P2Q4R6S8T0V2W5"
        return AllEventsPage(
            items: [
                item(
                    50, run: codex, agent: "codex", project: "notes-api",
                    host: "api.openai.com", address: "104.18.33.45", secondsAgo: 4),
                item(
                    44, run: claude, agent: "claude-code", project: "notes-web",
                    host: "api.openai.com", address: "104.18.33.45", status: .blocked,
                    secondsAgo: 60),
                item(
                    40, run: claude, agent: "claude-code", project: "notes-web",
                    host: "api.openai.com", address: "104.18.33.45", secondsAgo: 90_000),
            ],
            nextCursor: "more")
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func full(scheme: ColorScheme) async throws {
        let model = AllNetworkModel(
            client: FixedNetworkClient(hosts: Self.hosts, page: Self.requests),
            geo: GeoDataLoader.shared, now: { Self.now }, timeZone: Self.utc)
        await model.refresh()
        #expect(model.hosts.map(\.host).first == "api.openai.com")
        #expect(model.hosts.count == 4)
        #expect(model.canLoadMore)
        #expect(model.unplacedBlockedText != nil)
        if GeoDataLoader.shared != nil { #expect(!model.map.dots.isEmpty) }
        // A hovered host rings its place.
        model.hoveredHost = "api.anthropic.com"
        try ShellRenderTests.render(
            AllNetworkPage(model: model), name: "all-network-full", scheme: scheme, width: 1040,
            height: 1300)
        try D3PagesRenderTests.everyWidth(
            AllNetworkPage(model: model), "network", scheme, height: 1000)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func empty(scheme: ColorScheme) async throws {
        let model = AllNetworkModel(
            client: FixedNetworkClient(
                hosts: NetworkHostsPage(rows: [], nextCursor: nil),
                page: AllEventsPage(items: [], nextCursor: nil)),
            geo: GeoDataLoader.shared, now: { Self.now }, timeZone: Self.utc)
        await model.refresh()
        #expect(model.hosts.isEmpty)
        try ShellRenderTests.render(
            AllNetworkPage(model: model), name: "all-network-empty", scheme: scheme, width: 1040,
            height: 1000)
        try D3PagesRenderTests.drawStates(
            AllNetworkPage(model: model), "network-empty", scheme, height: 1000)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func hostSheet(scheme: ColorScheme) async throws {
        let client = FixedNetworkClient(hosts: Self.hosts, page: Self.requests)
        let page = AllNetworkModel(
            client: client, geo: GeoDataLoader.shared, now: { Self.now }, timeZone: Self.utc)
        await page.refresh()
        let row = try #require(page.hosts.first)
        let model = page.requestsModel(for: row)
        await model.refresh()
        #expect(model.rows.count == 3)
        #expect(model.canLoadMore)
        model.hoveredId = model.rows.first?.id
        try ShellRenderTests.render(
            HostDetailSheet(model: model), name: "all-network-host", scheme: scheme, width: 900,
            height: 1100)
        try D3PagesRenderTests.drawStates(
            HostDetailSheet(model: model), "network-host", scheme, height: 1000)
    }

    @Test func timelineBarsScaleToTheBusiestPart() {
        #expect(HostTimeline.heights([0, 0]) == [0, 0])
        #expect(HostTimeline.heights([]) == [])
        let heights = HostTimeline.heights([0, 1, 100], height: 20)
        #expect(heights == [0, 2, 20])
    }
}
