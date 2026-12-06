import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI
import Testing

/// A daemon with one change set of files in folders, for the merge request render (premium plan
/// C5). Apply and the other writes are never called by a render.
private struct TreeChangesClient: ChangesClient {
    static let runId = RunID(rawValue: "run_01HZX3K5M7N9P2Q4R6S8T0V2W4")!
    /// 0 for the live set of a running run.
    var checkpoint = 1
    static let paths = [
        "apps/web/src/main.ts", "apps/web/src/api.ts", "apps/web/package.json", "README.md",
        "docs/guide/setup.md",
    ]

    private var rows: [ChangeRow] {
        Self.paths.map { path in
            ChangeRow(
                change: Change(
                    changesetId: "cs1", path: path, kind: path == "README.md" ? .added : .modified,
                    flags: path.hasSuffix("package.json") ? [.protected] : [], reason: nil,
                    baseHash: "sha256:aaaaaaaaaaaaaaaa", agentHash: "sha256:bbbbbbbbbbbbbbbb",
                    decision: .pending))
        }
    }

    private var summary: ChangeSetSummary {
        ChangeSetSummary(
            changeSet: ChangeSet(
                id: "cs1", runId: Self.runId, checkpointN: checkpoint, state: .pending,
                stats: ChangeSetStats(addedLines: 42, removedLines: 7),
                createdAt: 1_796_205_600_000_000),
            total: Self.paths.count)
    }

    func changeSets(runId: String) async throws -> [ChangeSetSummary] { [summary] }
    func changeSet(_ request: ChangeSetRequest) async throws -> ChangeSetPage {
        ChangeSetPage(summary: summary, rows: rows, nextAfter: nil)
    }
    func apply(_ request: ApplyChangesRequest) async throws -> ApplyResult {
        throw CancellationError()
    }
    func discard(_ request: ChangeSetRef) async throws -> ChangeSetSummary { summary }
    func undo(_ request: ApplyRef) async throws -> ApplyResult { throw CancellationError() }
    func fileDiff(_ request: FileDiffRequest) async throws -> FileDiffReply {
        FileDiffReply(path: request.path, hunks: [])
    }
    func resumeApply(_ request: ResumeApplyRequest) async throws -> ApplyResult {
        throw CancellationError()
    }
}

/// Renders the Review page of ruling G4 in both colour schemes to `.build/render/`: an empty and
/// a full list, at the normal and the narrowest width. The list is given, so no daemon is asked.
@MainActor @Suite struct ReviewRenderTests {
    private func render(_ page: ReviewPage, name: String, scheme: ColorScheme) throws {
        try ShellRenderTests.render(page, name: name, scheme: scheme, width: 1040, height: 700)
        try ShellRenderTests.render(
            page, name: "\(name)-narrow", scheme: scheme, width: PageFixture.narrowWidth,
            height: 800)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func empty(scheme: ColorScheme) async throws {
        let model = try await PageFixture.emptyModel()
        let list = ReviewListModel(client: nil, loaded: true)
        try render(
            ReviewPage(model: model, list: list, now: { ModelFixture.now }),
            name: "review-page-empty", scheme: scheme)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func full(scheme: ColorScheme) async throws {
        let model = try await PageFixture.fullModel()
        let runs = PageFixture.fullRuns
        var older = ModelFixture.sampleRuns[1]
        older.id = "r-6e2c90a4"
        older.projectId = "site"
        older.startedAt = ModelFixture.ago(200_000)
        older.endedAt = ModelFixture.ago(198_000)
        let items = [
            ReviewListItem(run: runs[3], changeSetId: "cs1", changeCount: 12, state: .pending),
            ReviewListItem(run: runs[4], changeSetId: "cs2", changeCount: 3, state: .partial),
            ReviewListItem(run: older, changeSetId: "cs3", changeCount: 1, state: .applied),
            ReviewListItem(run: runs[1], changeSetId: "cs4", changeCount: 5, state: .discarded),
        ]
        let list = ReviewListModel(client: nil, items: items, loaded: true)
        try render(
            ReviewPage(model: model, list: list, now: { ModelFixture.now }),
            name: "review-page-full", scheme: scheme)
    }

    /// The merge request list of premium plan C4: two projects, titles, line counts, all states.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func list(scheme: ColorScheme) async throws {
        let model = try await PageFixture.fullModel()
        let runs = PageFixture.fullRuns
        var titled = runs[3]
        titled.title = "Fix the login form"
        var other = ModelFixture.sampleRuns[1]
        other.id = "r-6e2c90a4"
        other.projectId = "site"
        other.startedAt = ModelFixture.ago(200_000)
        other.endedAt = ModelFixture.ago(198_000)
        let items = [
            ReviewListItem(
                run: titled, changeSetId: "cs1", changeCount: 12, state: .pending,
                addedLines: 340, removedLines: 58),
            ReviewListItem(
                run: runs[4], changeSetId: "cs2", changeCount: 3, state: .partial, addedLines: 9,
                removedLines: 2),
            ReviewListItem(run: other, changeSetId: "cs3", changeCount: 1, state: .applied),
            ReviewListItem(
                run: runs[1], changeSetId: "cs4", changeCount: 5, state: .discarded,
                addedLines: 0, removedLines: 31),
        ]
        let list = ReviewListModel(client: nil, items: items, loaded: true)
        #expect(!list.groups.isEmpty)
        try render(
            ReviewPage(model: model, list: list, now: { ModelFixture.now }),
            name: "review-list", scheme: scheme)
    }

    /// The Review window as a merge request (premium plan C5): the tree, a file viewed, a diff.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func mergeRequest(scheme: ColorScheme) async throws {
        let review = ReviewModel(runId: "r", client: TreeChangesClient())
        await review.load()
        await review.show("apps/web/src/main.ts")
        review.setViewed("apps/web/src/main.ts", true)
        #expect(review.viewedText == "1 of 5 viewed")
        #expect(review.approveTitle == "Approve and apply 4 files")
        #expect(review.fileTree(review.rows).contains { $0.name == "README.md" && $0.depth == 0 })
        try ShellRenderTests.render(
            ReviewView(model: review, title: "Review changes", onLater: {}),
            name: "review-list-window", scheme: scheme, width: 1100, height: 760)
        // The window's list scrolls, and a render cannot draw a scroll view: the tree alone.
        try ShellRenderTests.render(
            ReviewFileList(model: review).padding(8)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(Color.av.bgWindow),
            name: "review-list-tree", scheme: scheme, width: 380, height: 560)
    }

    /// Option B (C64): a live set in the window shows Apply off, the reason, and "Stop run and
    /// review".
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func liveWindow(scheme: ColorScheme) async throws {
        let review = ReviewModel(runId: "r", client: TreeChangesClient(checkpoint: 0))
        await review.load()
        review.liveTurn = 3
        #expect(review.isLive && !review.canApply)
        #expect(review.liveNote == "Changes so far (turn 3).")
        #expect(review.applyBlockedReason == ReviewModel.liveApplyReason)
        try ShellRenderTests.render(
            ReviewView(
                model: review, title: "Review changes", onLater: {}, onStopAndReview: {}),
            name: "review-live-window", scheme: scheme, width: 1100, height: 760)
    }

    /// C64, point 15: the Live group above the projects.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func livePage(scheme: ColorScheme) async throws {
        let model = try await PageFixture.fullModel()
        let runs = PageFixture.fullRuns
        var going = runs[3]
        going.id = "r-live-0001"
        going.state = .running
        going.endedAt = nil
        going.title = "Add the search box"
        let live = [
            ReviewListItem(
                run: going, changeSetId: "live1", changeCount: 4, state: .pending,
                addedLines: 61, removedLines: 3, isLive: true, liveTurn: 2)
        ]
        let items = [
            ReviewListItem(run: runs[4], changeSetId: "cs2", changeCount: 3, state: .partial)
        ]
        let list = ReviewListModel(client: nil, items: items, live: live, loaded: true)
        #expect(list.live.first?.liveText == "Changes so far (turn 2)")
        try render(
            ReviewPage(model: model, list: list, now: { ModelFixture.now }),
            name: "review-live-page", scheme: scheme)
    }

    @Test func words() {
        #expect(ReviewPage.emptyMessage == "No run has changes to review.")
        #expect(ReviewListState.pending.title == "Open")
    }
}
