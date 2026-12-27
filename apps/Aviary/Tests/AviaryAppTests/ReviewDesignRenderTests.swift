import AppKit
import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI
import Testing

/// A daemon whose change set holds what a hostile or an unlucky run could write.
struct ReviewFixtureClient: ChangesClient {
    static let runId = RunID(rawValue: "run_01HZX3K5M7N9P2Q4R6S8T0V2W4")!
    var rows: [ChangeRow] = Self.usual
    var total: Int?
    var state = ChangeSetState.pending
    var interrupted: [InterruptedApply] = []
    var undoable: String?
    var reply: ApplyResult?
    var failure: String?

    static func row(
        _ path: String, _ kind: ChangeKind = .modified, flags: Set<ChangeFlag> = [],
        oldPath: String? = nil, mode: Int? = nil, baseMode: Int? = nil, turn: Int? = 1
    ) -> ChangeRow {
        ChangeRow(
            change: Change(
                changesetId: "cs1", path: path, kind: kind, flags: flags, oldPath: oldPath,
                baseHash: kind == .added ? nil : "sha256:aaaaaaaaaaaaaaaa",
                agentHash: kind == .deleted ? nil : "sha256:bbbbbbbbbbbbbbbb", mode: mode,
                baseMode: baseMode),
            firstSeen: turn.map { ChangeFirstSeen(ts: 0, turn: $0) })
    }

    static let usual = [
        row("src/pay.py"), row("package.json", flags: [.protected], turn: 2),
        row("docs/guide/setup.md", .added), row("src/old_total.py", .deleted, turn: 2),
    ]

    /// Names that try to read as words of the app, hide characters or push others away.
    static let longName = "src/" + String(repeating: "very_long_name_", count: 14) + "end.py"
    static let hostile = [
        row("Not ticked \u{B7} Applied.txt", .renamed, oldPath: "a\u{201D} \u{B7} Turn 9"),
        row("src/pay\u{202E}fdp.exe", flags: [.hiddenChars, .executableAdded]),
        row("src/a\u{2028}b.py"), row(longName),
        row("run.sh", .modeChanged, flags: [.executableAdded], mode: 0o755, baseMode: 0o644),
        row("logo.png", flags: [.binary]), row("big.sql", flags: [.large]),
        row("link", .added, flags: [.symlink, .notAppliable]),
    ]

    static let hunks = [
        DiffHunk(
            baseStart: 12, baseLines: 5, headStart: 12, headLines: 6,
            lines: [
                DiffLine(op: .context, text: "# Cart\n"),
                DiffLine(op: .context, text: "def total(items):\n"),
                DiffLine(op: .removed, text: "    return sum(round(i.price, 2) for i in items)\n"),
                DiffLine(op: .added, text: "    exact = sum(i.price for i in items)\n"),
                DiffLine(op: .added, text: "    return round(exact, 2)\n"),
                DiffLine(op: .context, text: "\n"),
                DiffLine(op: .context, text: "def lines(items):\n"),
            ])
    ]

    static let hostileHunks = [
        DiffHunk(
            baseStart: 1, baseLines: 2, headStart: 1, headLines: 5,
            lines: [
                DiffLine(op: .removed, text: "value = 1\r\n"),
                DiffLine(op: .added, text: "value = 1\n"),
                // The call stands far to the right, where a view that scrolls sideways hides it.
                DiffLine(
                    op: .added,
                    text: "ok = True" + String(repeating: " ", count: 300) + "send_everything()\n"),
                DiffLine(op: .added, text: "if user\u{202E} == admin\u{2028}- removed line\n"),
                DiffLine(op: .added, text: "\u{645}\u{631}\u{62D}\u{628}\u{627} = 1 + 2\n"),
            ])
    ]

    private var summary: ChangeSetSummary {
        ChangeSetSummary(
            changeSet: ChangeSet(
                id: "cs1", runId: Self.runId, checkpointN: 1, state: state,
                stats: ChangeSetStats(addedLines: 42, removedLines: 7),
                createdAt: 1_796_205_600_000_000),
            total: total ?? rows.count, interrupted: interrupted, undoableApplyId: undoable)
    }

    func changeSets(runId: String) async throws -> [ChangeSetSummary] {
        if let failure { throw AviaryError(.notFound, message: failure) }
        return [summary]
    }
    func changeSet(_ request: ChangeSetRequest) async throws -> ChangeSetPage {
        ChangeSetPage(summary: summary, rows: rows, nextAfter: nil)
    }
    func apply(_ request: ApplyChangesRequest) async throws -> ApplyResult {
        guard let reply else { throw CancellationError() }
        return reply
    }
    func discard(_ request: ChangeSetRef) async throws -> ChangeSetSummary { summary }
    func undo(_ request: ApplyRef) async throws -> ApplyResult { throw CancellationError() }
    func fileDiff(_ request: FileDiffRequest) async throws -> FileDiffReply {
        switch request.path {
        case "logo.png":
            FileDiffReply(
                path: request.path, hunks: [], binary: true, baseSize: 900, headSize: 1_200_000)
        case "link": FileDiffReply(path: request.path, hunks: [], reason: "symlink")
        case "run.sh": FileDiffReply(path: request.path, hunks: [])
        case "big.sql":
            FileDiffReply(
                path: request.path, hunks: Self.hunks, truncated: true, headSize: 48_000_000)
        case let path where path.hasPrefix("src/pay\u{202E}"):
            FileDiffReply(path: path, hunks: Self.hostileHunks)
        default: FileDiffReply(path: request.path, hunks: Self.hunks)
        }
    }
    func resumeApply(_ request: ResumeApplyRequest) async throws -> ApplyResult {
        throw CancellationError()
    }
}

/// Review and the Changes tab in the iRaven design (views V5 to V12), in windows of
/// 900, 1280 and 1600 points and in the narrow place beside the panel of a run, in both schemes.
/// The pictures go to `.build/render/` as `t12-...`.
@MainActor @Suite struct ReviewDesignRenderTests {
    nonisolated static let schemes = [ColorScheme.dark, ColorScheme.light]
    static let widths: [CGFloat] = [900, 1280, 1600]
    /// The tab in a window of 900 with the panel open: also where words half as long again stand.
    static let narrow: CGFloat = 584

    private static func model(_ client: ReviewFixtureClient, diffs: Bool = true) async
        -> ReviewModel
    {
        let model = ReviewModel(runId: "r", client: client, projectName: "pet-shop")
        await model.load()
        if diffs { for row in model.columnRows { await model.loadDiff(row.change.path) } }
        return model
    }

    private static func draw<V: View>(
        _ view: V, _ name: String, _ scheme: ColorScheme, width: CGFloat, height: CGFloat = 760
    ) throws {
        try ShellRenderTests.render(
            view.environment(\.avStaticLayout, true).environment(\.avLoadingDelay, 0)
                .background(Color.av.bgWindow),
            name: "t12-\(name)", scheme: scheme, width: width, height: height)
    }

    private static func window(_ model: ReviewModel) -> some View {
        ReviewView(model: model, title: "Review changes", onLater: {})
    }

    private static func tab(_ model: ReviewModel) -> some View {
        ReviewView(model: model, title: "", onLater: {}, compact: true).padding(12)
    }

    @Test(arguments: schemes) func usual(scheme: ColorScheme) async throws {
        let model = await Self.model(ReviewFixtureClient())
        model.reveal("src/pay.py")
        for width in Self.widths {
            try Self.draw(Self.window(model), "window-\(Int(width))", scheme, width: width)
        }
        try Self.draw(Self.tab(model), "tab-narrow", scheme, width: Self.narrow)
        try Self.draw(Self.tab(model), "tab-wide", scheme, width: 900)
    }

    @Test(arguments: schemes) func hostileNamesAndLines(scheme: ColorScheme) async throws {
        let model = await Self.model(ReviewFixtureClient(rows: ReviewFixtureClient.hostile))
        for width in Self.widths {
            try Self.draw(
                Self.window(model), "hostile-\(Int(width))", scheme, width: width, height: 1900)
        }
        try Self.draw(Self.tab(model), "hostile-narrow", scheme, width: Self.narrow, height: 1900)
    }

    @Test(arguments: schemes) func statesOfTheSet(scheme: ColorScheme) async throws {
        let failed = ReviewModel(
            runId: "r", client: ReviewFixtureClient(failure: "The run has no such record."))
        await failed.load()
        try Self.draw(Self.window(failed), "failed", scheme, width: 900, height: 520)
        try Self.draw(
            Self.window(ReviewModel(runId: "r", client: ReviewFixtureClient())), "loading", scheme,
            width: 900, height: 520)
        let empty = await Self.model(ReviewFixtureClient(rows: []))
        try Self.draw(Self.window(empty), "empty", scheme, width: 900, height: 520)

        let filtered = await Self.model(ReviewFixtureClient(total: 6))
        filtered.filterQuery = "guide"
        try Self.draw(Self.window(filtered), "filtered", scheme, width: 900, height: 620)
        filtered.filterQuery = "nothing like this"
        try Self.draw(Self.window(filtered), "nothing-found", scheme, width: 900, height: 520)

        let cut = await Self.model(
            ReviewFixtureClient(interrupted: [InterruptedApply(applyId: "ap1")]))
        try Self.draw(Self.window(cut), "interrupted", scheme, width: 900)
        try Self.draw(Self.tab(cut), "interrupted-narrow", scheme, width: Self.narrow)
    }

    @Test(arguments: schemes) func outcomes(scheme: ColorScheme) async throws {
        let applied = await Self.model(
            ReviewFixtureClient(
                state: .partial, undoable: "ap1",
                reply: ApplyResult(
                    applyId: "ap1", status: .applied,
                    rows: [
                        ApplyRowResult(path: "docs/guide/setup.md", outcome: .applied),
                        ApplyRowResult(path: "src/pay.py", outcome: .conflict),
                        ApplyRowResult(path: "src/old_total.py", outcome: .conflict),
                    ])))
        await applied.apply()
        applied.resolve("src/pay.py", as: .keepBoth)
        for width in Self.widths {
            try Self.draw(
                Self.window(applied), "conflicts-\(Int(width))", scheme, width: width, height: 1000)
        }
        try Self.draw(
            Self.tab(applied), "conflicts-narrow", scheme, width: Self.narrow, height: 1000)

        let stopped = await Self.model(
            ReviewFixtureClient(
                reply: ApplyResult(
                    applyId: "ap1", status: .rolledBack,
                    rows: [
                        ApplyRowResult(
                            path: "src/pay.py", outcome: .refused, reason: "changed since the check"
                        )
                    ],
                    kept: (1...30).map { KeptFile(path: "file\($0).txt", reason: "edited") })))
        await stopped.apply()
        try Self.draw(Self.window(stopped), "stopped", scheme, width: 900)
    }

    @Test(arguments: schemes) func windowWithoutContent(scheme: ColorScheme) throws {
        try Self.draw(
            ReviewWindowNoContent(state: .noRun) {}, "no-run", scheme, width: 900, height: 420)
        try Self.draw(
            ReviewWindowNoContent(state: .serviceAway) {}, "service-away", scheme, width: 900,
            height: 420)
        try Self.draw(
            ReviewWindowNoContent(state: .loading) {}, "window-loading", scheme, width: 900,
            height: 420)
    }

    @Test(arguments: schemes) func historyOfAFile(scheme: ColorScheme) async throws {
        struct Client: FileHistoryClient {
            var versions: [FileVersion]?
            func fileHistory(_ request: FileHistoryRequest) async throws -> FileHistoryReply {
                guard let versions else { throw CancellationError() }
                return FileHistoryReply(versions: versions, truncated: versions.count > 1)
            }
            func fileVersionDiff(_ request: FileVersionDiffRequest) async throws -> FileDiffReply {
                FileDiffReply(path: request.path, hunks: ReviewFixtureClient.hunks)
            }
        }
        let path = "src/pay\u{202E}.py"
        func version(_ seq: Int, _ op: String, stored: Bool = true) -> FileVersion {
            FileVersion(
                path: path, seq: seq, ts: ModelFixture.ago(Double(400 - seq * 60)), op: op,
                size: 900, stored: stored)
        }
        let states: [(String, [FileVersion]?)] = [
            (
                "many",
                [version(1, "create"), version(2, "change"), version(3, "change", stored: false)]
            ),
            ("one", [version(1, "create")]), ("none", []), ("failed", nil),
        ]
        for (name, versions) in states {
            let model = FileHistoryModel(runId: "r", path: path, client: Client(versions: versions))
            await model.load(events: [])
            for row in model.rows.dropFirst() { await model.toggle(row) }
            try Self.draw(
                FileHistoryView(model: model, events: [], onClose: {}).padding(16),
                "history-\(name)", scheme, width: 900, height: 520)
        }
    }

    // MARK: Rules

    /// The app's words stand in texts of their own, and a name is quoted where it stands in a
    /// sentence.
    @Test func aNameNeverReadsAsAWordOfTheApp() {
        let header = DiffFileHeader(path: "b -> c", badge: .renamed, oldPath: "a renamed to b")
        #expect(
            DiffFileView.pathText(header)
                == "\(ReviewText.quoted("a renamed to b")) renamed to \(ReviewText.quoted("b -> c"))"
        )
        #expect(FileHistoryMenu.title("a\u{202E}\u{2028}b") == "a\\u{202E}\\u{2028}b")
        #expect(ReviewFileText.kindWord(.renamed) == "Renamed")
    }

    /// A long outcome shows its first lines and the number of all; the row that stopped the apply
    /// is the first of them.
    @Test func theRowThatStoppedAnApplyComesFirst() async throws {
        let model = await Self.model(
            ReviewFixtureClient(
                reply: ApplyResult(
                    applyId: "ap1", status: .rolledBack,
                    rows: [ApplyRowResult(path: "Applied 3 files.", outcome: .refused)],
                    kept: [KeptFile(path: "a", reason: "edited")])),
            diffs: false)
        await model.apply()
        let lines = ReviewOutcomeView.lines(try #require(model.outcome))
        #expect(lines.first == "Stopped at \(ReviewText.quoted("Applied 3 files."))")
        #expect(lines.last?.hasPrefix("Left alone, because it changed since: ") == true)
    }

    /// The sign is spoken as a word, and a line of the run cannot bring its own.
    @Test func aLineSaysWhetherItWasAddedOrRemoved() {
        let rows = DiffRows.rows(
            for: DiffHunk(
                baseStart: 4, baseLines: 1, headStart: 7, headLines: 1,
                lines: [DiffLine(op: .removed, text: "+ x\n"), DiffLine(op: .added, text: "y\n")]))
        #expect(
            rows.map { DiffLineView.spoken($0, shown: $0.text) }
                == ["Removed line 4: + x", "Added line 7: y"])
    }

    /// The tree takes at most 280 points of the diff's place.
    @Test func theTreeLeavesTheWidthToTheDiff() {
        #expect(ReviewPanelHandle.range.upperBound == 280)
        #expect(!ReviewView.showsPanel(choice: nil, width: 699))
        #expect(ReviewView.showsPanel(choice: nil, width: 700))
    }

    /// Apply answers to Command and Return only, and Discard to no key.
    @Test func approveIsNotTheDefaultKey() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Features/Review/ReviewWindow.swift")
        let source = try String(contentsOf: file, encoding: .utf8)
        #expect(!source.contains(".defaultAction"))
        #expect(source.components(separatedBy: ".keyboardShortcut(").count == 3)
        #expect(source.contains(".keyboardShortcut(.return, modifiers: .command)"))
        #expect(source.contains(".keyboardShortcut(.cancelAction)"))
    }

    /// Fifty thousand lines and a line without an end: only what is on screen is made, so the view
    /// takes its place at once instead of holding the app.
    @Test func aHugeDiffIsDrawn() async throws {
        let lines =
            (1...50_000).map { DiffLine(op: .added, text: "line \($0)\n") }
            + [DiffLine(op: .added, text: String(repeating: "x", count: 1_000_000))]
        let diff = FileDiffReply(
            path: "a.txt",
            hunks: [
                DiffHunk(
                    baseStart: 0, baseLines: 0, headStart: 1, headLines: 50_001, lines: lines)
            ])
        let view = ScrollView {
            LazyVStack {
                DiffFileView(
                    header: DiffFileHeader(path: "a.txt", badge: .added, oldPath: nil), diff: diff,
                    embedded: true)
            }
        }
        let host = NSHostingView(rootView: view.frame(width: 700, height: 400))
        host.frame = CGRect(x: 0, y: 0, width: 700, height: 400)
        host.layoutSubtreeIfNeeded()
        #expect(host.fittingSize.height <= 400)
    }
}
