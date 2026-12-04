import AppKit
import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI
import Testing

/// A daemon with one deleted file whose diff is long and wide (finding F6).
private struct LongDiffChangesClient: ChangesClient {
    let runId: RunID

    static let path = ".env.example"

    /// 200 removed lines, one of them 400 characters, each with its line ending as the helper
    /// sends it.
    static let hunks: [DiffHunk] = [
        DiffHunk(
            baseStart: 1, baseLines: 200, headStart: 0, headLines: 0,
            lines: (1...200).map { n in
                DiffLine(
                    op: .removed,
                    text: n == 5 ? String(repeating: "#", count: 400) + "\n" : "KEY_\(n)=value\n")
            })
    ]

    private var summary: ChangeSetSummary {
        ChangeSetSummary(
            changeSet: ChangeSet(
                id: "cs1", runId: runId, checkpointN: 1, state: .pending,
                stats: ChangeSetStats(addedLines: 0, removedLines: 200),
                createdAt: 1_796_205_600_000_000),
            total: 1, warning: nil, interrupted: [], undoableApplyId: nil)
    }

    func changeSets(runId: String) async throws -> [ChangeSetSummary] { [summary] }
    func changeSet(_ request: ChangeSetRequest) async throws -> ChangeSetPage {
        let row = ChangeRow(
            change: Change(
                changesetId: "cs1", path: Self.path, kind: .deleted, flags: [], reason: nil,
                baseHash: "sha256:aaaaaaaaaaaaaaaa", agentHash: nil, decision: .pending),
            firstSeen: nil)
        return ChangeSetPage(summary: summary, rows: [row], nextAfter: nil)
    }
    func apply(_ request: ApplyChangesRequest) async throws -> ApplyResult {
        throw CancellationError()
    }
    func discard(_ request: ChangeSetRef) async throws -> ChangeSetSummary { summary }
    func undo(_ request: ApplyRef) async throws -> ApplyResult { throw CancellationError() }
    func fileDiff(_ request: FileDiffRequest) async throws -> FileDiffReply {
        FileDiffReply(path: request.path, hunks: Self.hunks)
    }
    func resumeApply(_ request: ResumeApplyRequest) async throws -> ApplyResult {
        throw CancellationError()
    }
}

/// A daemon that answers `events` with one fixed list.
private final class ListEventsClient: EventsClient, @unchecked Sendable {
    let list: [Event]
    init(_ list: [Event]) { self.list = list }

    func events(_ request: EventsRequest) async throws -> EventsPage {
        EventsPage(events: list, lastId: list.last?.id ?? 0, hasMore: false, state: .running)
    }

    func networkCoverage(runId: String) async throws -> NetworkCoverage {
        NetworkCoverage(
            connections: 1, inspected: 1, metadataOnly: 0, blocked: 0, droppedIPv6Packets: 0)
    }
}

/// Finding F6: on the session page every tab's content fits the space it is given and scrolls
/// inside it. The page laid out in a small window never asks for more than the window.
@MainActor @Suite struct SessionPageFitTests {
    /// Smaller than the main window's least size: the real page has more above a tab (a note on
    /// the file, banners, the History control) than this one, so the margin is kept here.
    private static let window = CGSize(width: 900, height: 480)
    private static let rawRunId = RunID(rawValue: "run_01HZX3K5M7N9P2Q4R6S8T0V2W4")!

    private static func event(_ id: Int, _ kind: EventKind, _ summary: String) -> Event {
        Event(
            runId: rawRunId, id: id, ts: ModelFixture.ago(Double(700 - id)), kind: kind,
            source: .hostGateway, trust: .host, summary: summary, status: .ok, attrs: .object([:]))
    }

    /// Many rows with long summaries, for the Timeline and Network tabs.
    private static let events: [Event] = (1...200).map {
        event($0, $0.isMultiple(of: 2) ? .net : .tool, String(repeating: "word ", count: 80))
    }

    /// The size the page takes when the window offers `window`, the way the window's content
    /// view lays it out.
    private func size(of tab: TraceTab) async throws -> CGSize {
        let model = try await ModelFixture.model(runs: ModelFixture.sampleRuns)
        let run = try #require(model.visibleRuns.first)
        model.selectedRunID = run.id
        let client = ListEventsClient(Self.events)
        let feed = EventFeed(
            client: client, runId: run.id,
            sleep: { _ in try? await Task.sleep(nanoseconds: 3_600_000_000_000) })
        await feed.fetch()
        let changesTab = RunChangesTabModel(
            runId: run.id, client: LongDiffChangesClient(runId: Self.rawRunId))
        await changesTab.show()
        await changesTab.review?.show(LongDiffChangesClient.path)
        #expect(changesTab.review?.diff?.hunks.first?.lines.count == 200)
        let terminal = (1...300).map { "line \($0) " + String(repeating: "x", count: 300) }
            .joined(separator: "\n")
        let page = RunsPage(
            model: model, now: { ModelFixture.now },
            // The trace draws the session panel itself, so the page's own column stays closed.
            rightPanelShown: .constant(false),
            traceBuilder: { run in
                RunTracePage(
                    run: run, now: ModelFixture.now, showsPanel: true,
                    timeline: RunTimelineModel(sharing: feed, runActive: true),
                    network: RunNetworkModel(client: client, sharing: feed, runActive: true),
                    feed: feed, tab: .constant(tab), changesTab: changesTab,
                    memoryTab: MemoryTabModel(runId: run.id, loader: nil),
                    terminalPreview: terminal)
            })
        let host = NSHostingController(rootView: page)
        // The least height at the window's width, the least width at its height, and the size
        // it takes when the window offers its whole size.
        let high = host.sizeThatFits(in: CGSize(width: Self.window.width, height: 0)).height
        let wide = host.sizeThatFits(in: CGSize(width: 0, height: Self.window.height)).width
        let fits = host.sizeThatFits(in: Self.window)
        return CGSize(width: max(wide, fits.width), height: max(high, fits.height))
    }

    @Test(arguments: TraceTab.allCases)
    func tabFitsTheWindow(tab: TraceTab) async throws {
        let size = try await size(of: tab)
        #expect(size.width <= Self.window.width, "\(tab) is \(size.width) wide")
        #expect(size.height <= Self.window.height, "\(tab) is \(size.height) high")
    }

    /// The Changes tab's own view, offered a short box: the file list gives up height so the
    /// diff keeps its place.
    @Test func compactReviewFitsAShortBox() async {
        let review = ReviewModel(runId: "r", client: LongDiffChangesClient(runId: Self.rawRunId))
        await review.load()
        await review.show(LongDiffChangesClient.path)
        let view = ReviewView(model: review, title: "", onLater: {}, compact: true)
        let box = CGSize(width: 600, height: 300)
        let host = NSHostingController(rootView: view)
        #expect(host.sizeThatFits(in: CGSize(width: box.width, height: 0)).height <= box.height)
        #expect(host.sizeThatFits(in: box).height <= box.height)
    }

    /// The diff alone, offered a small box: it scrolls inside, both ways.
    @Test func diffFitsItsBox() {
        let view = DiffFileView(
            header: DiffFileHeader(path: LongDiffChangesClient.path, badge: .deleted, oldPath: nil),
            diff: FileDiffReply(
                path: LongDiffChangesClient.path, hunks: LongDiffChangesClient.hunks))
        let box = CGSize(width: 500, height: 300)
        let size = NSHostingController(rootView: view).sizeThatFits(in: box)
        #expect(size.width <= box.width)
        #expect(size.height <= box.height)
    }
}
