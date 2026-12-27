import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI
import Testing

/// A daemon with one change set of files in folders, for the merge request render. Apply and the other writes are never called by a render.
private struct TreeChangesClient: ChangesClient {
    static let runId = RunID(rawValue: "run_01HZX3K5M7N9P2Q4R6S8T0V2W4")!
    /// 0 for the live set of a running run.
    var checkpoint = 1
    var paths = Self.paths
    static let paths = [
        "apps/web/src/main.ts", "apps/web/src/api.ts", "apps/web/package.json", "README.md",
        "docs/guide/setup.md",
    ]

    private var rows: [ChangeRow] {
        paths.map { path in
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
            total: paths.count)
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
        FileDiffReply(
            path: request.path,
            hunks: [
                DiffHunk(
                    baseStart: 10, baseLines: 3, headStart: 10, headLines: 4,
                    lines: [
                        DiffLine(op: .context, text: "func load() {"),
                        DiffLine(op: .removed, text: "    let value = old()"),
                        DiffLine(op: .added, text: "    let value = fresh()"),
                        DiffLine(op: .added, text: "    log(value)"),
                        DiffLine(op: .context, text: "}"),
                    ])
            ])
    }
    func resumeApply(_ request: ResumeApplyRequest) async throws -> ApplyResult {
        throw CancellationError()
    }
}

/// Renders the Review page in both colour schemes to `.build/render/`: an empty and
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

    /// The list with two projects, titles, line counts and all states.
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

    /// The Review window as a merge request: the tree, a file viewed, a diff.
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
    }

    /// The window with three folders, one folded and one partly ticked, and one with 300 files.
    /// The render has no scroll view, so the views get the static layout and the diffs are read
    /// before the picture.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func treePanel(scheme: ColorScheme) async throws {
        let paths = [
            "apps/web/src/main.ts", "apps/web/src/api.ts", "apps/web/src/util/format.ts",
            "apps/web/package.json", "docs/guide/setup.md", "docs/guide/usage.md",
            "docs/README.md", "cli/aviary/run.swift", "cli/aviary/open.swift", "Makefile",
        ]
        let review = ReviewModel(runId: "r", client: TreeChangesClient(paths: paths))
        await review.load()
        for row in review.columnRows.prefix(4) { await review.loadDiff(row.change.path) }
        review.toggle("apps/web/src/api.ts")
        let docs = try #require(review.allTreeEntries.first { $0.name == "docs" })
        review.toggleFolderFold(docs.id)
        let web = try #require(review.allTreeEntries.first { $0.name == "apps/web" })
        #expect(review.folderState(below: web.below) == .mixed)
        #expect(!review.treeEntries.contains { $0.name == "usage.md" })
        review.reveal("apps/web/src/main.ts")
        try ShellRenderTests.render(
            ReviewView(model: review, title: "Review changes", onLater: {})
                .environment(\.avStaticLayout, true),
            name: "review-tree-three-folders", scheme: scheme, width: 1100, height: 760)
        // On the run's page the same window has no list at the top: the tree is at the left.
        try ShellRenderTests.render(
            ReviewView(model: review, title: "", onLater: {}, compact: true)
                .environment(\.avStaticLayout, true),
            name: "review-tree-compact", scheme: scheme, width: 900, height: 560)
    }

    @Test(arguments: [ColorScheme.dark])
    func manyFiles(scheme: ColorScheme) async throws {
        let paths = (0..<300).map { "packages/pkg\($0 % 12)/src/part\($0 % 5)/file\($0).ts" }
        let review = ReviewModel(runId: "r", client: TreeChangesClient(paths: paths))
        await review.load()
        for row in review.columnRows.prefix(3) { await review.loadDiff(row.change.path) }
        #expect(review.rows.count == 300)
        try ShellRenderTests.render(
            ReviewView(model: review, title: "Review changes", onLater: {})
                .environment(\.avStaticLayout, true),
            name: "review-tree-300-files", scheme: scheme, width: 1100, height: 760)
    }

    /// A live set in the window while the agent works shows Apply off with the reason.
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
                model: review, title: "Review changes", onLater: {}),
            name: "review-live-window", scheme: scheme, width: 1100, height: 760)
    }

    /// The runs still going have a card of their own.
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
        #expect(ReviewPage.emptyTitle == "No changes to review")
        #expect(
            ReviewPage.sentence(files: 8, runs: 2, decided: 0) == "8 files of 2 runs wait for you.")
        #expect(
            ReviewPage.sentence(files: 1, runs: 1, decided: 1)
                == "1 file of 1 run waits for you. 1 run is decided.")
        #expect(
            ReviewPage.sentence(files: 0, runs: 0, decided: 3)
                == "Nothing waits for you. 3 runs are decided.")
        #expect(ReviewListState.pending.title == "Open")
    }
}
