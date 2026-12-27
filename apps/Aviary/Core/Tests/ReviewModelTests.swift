import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

// MARK: Fake

/// Answers the seven change calls from memory and records what it was asked.
final class FakeChangesClient: ChangesClient, @unchecked Sendable {
    private let lock = NSLock()
    var summaries: [ChangeSetSummary] = []
    var rows: [ChangeRow] = []
    var applyReply: ApplyResult?
    var undoReply: ApplyResult?
    var resumeReply: ApplyResult?
    var discardReply: ChangeSetSummary?
    var diffs: [String: FileDiffReply] = [:]
    var failDiff: String?
    var failApply: String?
    private(set) var applied: [ApplyChangesRequest] = []
    private(set) var undone: [ApplyRef] = []
    private(set) var resumed: [ResumeApplyRequest] = []
    private(set) var discarded: [ChangeSetRef] = []
    private(set) var diffRequests: [FileDiffRequest] = []
    private(set) var pageRequests: [ChangeSetRequest] = []
    /// Rows per page, to test paging.
    var pageSize = 1000

    func changeSets(runId: String) async throws -> [ChangeSetSummary] {
        lock.withLock { summaries }
    }

    func changeSet(_ request: ChangeSetRequest) async throws -> ChangeSetPage {
        lock.withLock {
            pageRequests.append(request)
            let start =
                request.after.flatMap { last in rows.firstIndex { $0.change.path == last } }
                .map { $0 + 1 } ?? 0
            let slice = Array(rows[start...].prefix(pageSize))
            let more = start + slice.count < rows.count
            return ChangeSetPage(
                summary: summaries[0], rows: slice,
                nextAfter: more ? slice.last?.change.path : nil)
        }
    }

    func apply(_ request: ApplyChangesRequest) async throws -> ApplyResult {
        try lock.withLock {
            applied.append(request)
            if let failApply { throw AviaryError(.invalidState, message: failApply) }
            return applyReply!
        }
    }

    func discard(_ request: ChangeSetRef) async throws -> ChangeSetSummary {
        lock.withLock {
            discarded.append(request)
            return discardReply!
        }
    }

    func undo(_ request: ApplyRef) async throws -> ApplyResult {
        lock.withLock {
            undone.append(request)
            return undoReply!
        }
    }

    func fileDiff(_ request: FileDiffRequest) async throws -> FileDiffReply {
        try lock.withLock {
            diffRequests.append(request)
            if let failDiff { throw AviaryError(.notFound, message: failDiff) }
            return diffs[request.path] ?? FileDiffReply(path: request.path, hunks: [])
        }
    }

    func resumeApply(_ request: ResumeApplyRequest) async throws -> ApplyResult {
        lock.withLock {
            resumed.append(request)
            return resumeReply!
        }
    }

    /// Replaces what the daemon holds after a call.
    func set(summary: ChangeSetSummary, rows: [ChangeRow]) {
        lock.withLock {
            summaries = [summary]
            self.rows = rows
        }
    }
}

// MARK: Builders

private func change(
    _ path: String, _ kind: ChangeKind = .modified, flags: Set<ChangeFlag> = [],
    decision: ChangeDecision = .pending, reason: String? = nil
) -> ChangeRow {
    ChangeRow(
        change: Change(
            changesetId: "cs1", path: path, kind: kind, flags: flags, reason: reason,
            baseHash: "sha256:aaaaaaaaaaaaaaaa", agentHash: "sha256:bbbbbbbbbbbbbbbb",
            decision: decision))
}

private func summary(
    state: ChangeSetState = .pending, total: Int, interrupted: [InterruptedApply] = [],
    undoable: String? = nil, warning: String? = nil
) -> ChangeSetSummary {
    ChangeSetSummary(
        changeSet: ChangeSet(
            id: "cs1", runId: RunID(rawValue: "run_01HZX3K5M7N9P2Q4R6S8T0V2W4")!, checkpointN: 1,
            state: state,
            stats: ChangeSetStats(addedLines: 340, removedLines: 58),
            createdAt: 1_796_205_600_000_000),
        total: total, warning: warning, interrupted: interrupted, undoableApplyId: undoable)
}

@MainActor
private func loaded(
    _ rows: [ChangeRow], summary made: ChangeSetSummary? = nil
) async -> (ReviewModel, FakeChangesClient) {
    let client = FakeChangesClient()
    client.set(summary: made ?? summary(total: rows.count), rows: rows)
    let model = ReviewModel(runId: "r1", client: client, timeZone: TimeZone(identifier: "UTC")!)
    await model.load()
    return (model, client)
}

// MARK: Tests

@MainActor
@Suite struct ReviewModelTests {
    @Test func loadTicksTheDefaultRowsOnly() async {
        let rows = [
            change("a.txt"),
            change("package.json", flags: [.protected]),
            change("build/out.js", flags: [.ignored]),
            change("link", flags: [.symlink, .notAppliable]),
            change("done.txt", decision: .applied),
        ]
        let (model, _) = await loaded(rows)
        #expect(model.selection == ["a.txt"])
        #expect(model.isLoaded)
    }

    @Test func pagesAreReadUntilTheLastOne() async {
        let rows = (0..<7).map { change("f\($0).txt") }
        let client = FakeChangesClient()
        client.pageSize = 3
        client.set(summary: summary(total: 7), rows: rows)
        let model = ReviewModel(runId: "r1", client: client)
        await model.load()
        #expect(model.rows.count == 7)
        #expect(client.pageRequests.map(\.after) == [nil, "f2.txt", "f5.txt"])
    }

    @Test func protectedRowNeedsItsDiffShownBeforeItCanBeTicked() async {
        let (model, client) = await loaded([change("package.json", flags: [.protected])])
        #expect(!model.canTick("package.json"))
        #expect(!model.toggle("package.json"))
        #expect(model.selection.isEmpty)
        await model.show("package.json")
        #expect(client.diffRequests == [FileDiffRequest(runId: "r1", path: "package.json")])
        #expect(model.canTick("package.json"))
        #expect(model.toggle("package.json"))
        #expect(model.selection == ["package.json"])
        // Unticking is always possible.
        #expect(model.toggle("package.json"))
        #expect(model.selection.isEmpty)
    }

    @Test func aFailedDiffDoesNotUnlockAProtectedRow() async {
        let (model, client) = await loaded([change("package.json", flags: [.protected])])
        client.failDiff = "gone"
        await model.show("package.json")
        #expect(model.diffError == "gone")
        #expect(!model.canTick("package.json"))
    }

    @Test func notAppliableAndDecidedRowsCannotBeTicked() async {
        let (model, _) = await loaded([
            change("link", flags: [.symlink, .notAppliable], reason: "A symbolic link"),
            change("old.txt", decision: .skipped),
        ])
        #expect(!model.toggle("link"))
        #expect(!model.toggle("old.txt"))
        #expect(model.selection.isEmpty)
        let row = model.row("link")!
        #expect(model.attentionReason(for: row) == "A symbolic link")
    }

    @Test func applyRequestIsTheTickedPathsInOrder() async {
        let (model, _) = await loaded([change("b.txt"), change("a.txt"), change("c.txt")])
        model.toggle("c.txt")
        let request = model.applyRequest()
        #expect(request?.selections == ["a.txt", "b.txt"])
        #expect(request?.changeSetId == "cs1")
        #expect(request?.runId == "r1")
        #expect(request?.resolutions == [:])
        #expect(model.applyTitle == "Apply 2 files")
        model.toggle("a.txt")
        #expect(model.applyTitle == "Apply 1 file")
    }

    @Test func appliedReplyShowsCountsAndOffersUndo() async {
        let rows = [change("a.txt"), change("b.txt"), change("c.txt")]
        let (model, client) = await loaded(rows)
        model.toggle("c.txt")
        var after = rows
        after[0].change.decision = .applied
        after[1].change.decision = .applied
        let done = summary(state: .partial, total: 3, undoable: "ap1")
        client.applyReply = ApplyResult(
            applyId: "ap1", status: .applied,
            rows: [
                ApplyRowResult(path: "a.txt", outcome: .applied, decision: .applied),
                ApplyRowResult(path: "b.txt", outcome: .alreadyEqual, decision: .applied),
            ], changeSet: done)
        client.set(summary: done, rows: after)
        await model.apply()
        #expect(client.applied.first?.selections == ["a.txt", "b.txt"])
        #expect(model.outcome?.kind == .applied)
        #expect(model.outcome?.headline == "Applied 2 files.")
        #expect(model.canUndo)
        // The decided rows are no longer ticked; c.txt was never ticked.
        #expect(model.selection.isEmpty)
        // A part apply: c.txt is still pending, so the window stays and keeps its button.
        #expect(!model.isFullyApplied)
        #expect(model.appliedNotice == nil)
        #expect(model.approveTitle == "Approve and apply 0 files")
    }

    @Test func aFullApplyNamesTheProjectAndMakesANotice() async {
        let rows = [change("a.txt"), change("b.txt")]
        let (model, client) = await loaded(rows)
        model.projectName = "notes-api"
        #expect(model.approveTitle == "Approve and apply 2 files")
        let done = summary(state: .applied, total: 2, undoable: "ap1")
        client.applyReply = ApplyResult(
            applyId: "ap1", status: .applied,
            rows: [
                ApplyRowResult(path: "a.txt", outcome: .applied, decision: .applied),
                ApplyRowResult(path: "b.txt", outcome: .applied, decision: .applied),
            ], changeSet: done)
        client.set(
            summary: done,
            rows: [change("a.txt", decision: .applied), change("b.txt", decision: .applied)])
        await model.apply()
        #expect(model.outcome?.headline == "Applied 2 files to notes-api.")
        #expect(model.isFullyApplied)
        #expect(!model.hasPending)
        #expect(model.approveTitle == nil)
        #expect(
            model.appliedNotice
                == AppliedNotice(runId: "r1", project: "notes-api", count: 2, applyId: "ap1"))
        #expect(model.appliedNotice?.text == "Applied 2 files to notes-api.")
    }

    @Test func noApproveTitleWhenNothingIsPending() async {
        let (model, _) = await loaded(
            [change("a.txt", decision: .skipped), change("b.txt", decision: .discarded)],
            summary: summary(state: .discarded, total: 2))
        #expect(model.approveTitle == nil)
        #expect(!model.isFullyApplied)
        let (held, _) = await loaded([change("a.txt", decision: .held)])
        #expect(held.approveTitle != nil)
    }

    @Test func undoFromOutsideTheWindow() async {
        let client = FakeChangesClient()
        client.undoReply = ApplyResult(applyId: "ap1", status: .undone)
        #expect(await AppliedUndo.run(client: client, runId: "r1", applyId: "ap1") == nil)
        #expect(client.undone == [ApplyRef(runId: "r1", applyId: "ap1")])
        client.undoReply = ApplyResult(applyId: "ap1", status: .undone, undoPending: true)
        #expect(
            await AppliedUndo.run(client: client, runId: "r1", applyId: "ap1")
                == AppliedUndo.failedSentence)
        client.undoReply = ApplyResult(applyId: "ap1", status: .rolledBack)
        #expect(
            await AppliedUndo.run(client: client, runId: "r1", applyId: "ap1")
                == AppliedUndo.failedSentence)
        #expect(
            await AppliedUndo.run(client: nil, runId: "r1", applyId: "ap1")
                == AppliedUndo.unavailableSentence)
    }

    @Test func appliedNoticeText() {
        #expect(AppliedNotice.text(count: 1, project: "p") == "Applied 1 file to p.")
        #expect(AppliedNotice.text(count: 3, project: nil) == "Applied 3 files.")
        #expect(AppliedNotice.text(count: 3, project: "") == "Applied 3 files.")
    }

    @Test func rolledBackReplyNamesTheStoppingRow() async {
        let rows = [change("a.txt"), change("b.txt")]
        let (model, client) = await loaded(rows)
        client.applyReply = ApplyResult(
            applyId: "ap1", status: .rolledBack,
            error: AviaryError(.internal, message: "b.txt changed since the check."),
            rows: [
                ApplyRowResult(path: "a.txt", outcome: .applied),
                ApplyRowResult(
                    path: "b.txt", outcome: .refused, reason: "changed since the check"),
            ])
        await model.apply()
        let outcome = model.outcome
        #expect(outcome?.kind == .rolledBack)
        #expect(outcome?.stoppedRow == ReviewText.quoted("b.txt") + ": changed since the check")
        #expect(outcome?.details.contains("Nothing was applied. The project is as it was.") == true)
        #expect(outcome?.details.contains("Untick that file and apply again.") == true)
        // The selection stays so the person can untick the row.
        #expect(model.selection == ["a.txt", "b.txt"])
        model.toggle("b.txt")
        #expect(model.applyRequest()?.selections == ["a.txt"])
    }

    @Test func rolledBackNamePassesThroughTheHiddenCharacterMarkers() async {
        let (model, client) = await loaded([change("a\u{202E}.txt")])
        client.applyReply = ApplyResult(
            applyId: "ap1", status: .rolledBack,
            rows: [ApplyRowResult(path: "a\u{202E}.txt", outcome: .failed, reason: "no free name")])
        await model.apply()
        #expect(model.outcome?.stoppedRow == ReviewText.quoted("a\\u{202E}.txt") + ": no free name")
    }

    @Test func undoPendingReplyAsksForFinishOrUndo() async {
        let (model, client) = await loaded([change("a.txt")])
        client.applyReply = ApplyResult(
            applyId: "ap1", status: .rolledBack, rows: [],
            kept: [
                KeptFile(path: "x.txt", reason: "changed since the apply")
            ], undoPending: true,
            changeSet: summary(total: 1, interrupted: [InterruptedApply(applyId: "ap1")]))
        client.set(
            summary: summary(total: 1, interrupted: [InterruptedApply(applyId: "ap1")]),
            rows: [change("a.txt")])
        await model.apply()
        #expect(model.outcome?.kind == .undoPending)
        #expect(model.outcome?.kept == [ReviewText.quoted("x.txt") + ": changed since the apply"])
        #expect(model.interrupted?.applyId == "ap1")
        #expect(!model.canApply)
        #expect(!model.canDiscard)
    }

    // Undo must not tick a row the person had left out.
    @Test func undoTicksOnlyTheRowsItRestored() async {
        let done = summary(state: .partial, total: 3, undoable: "ap1")
        let before = [
            change("a.txt", decision: .applied), change("b.txt", decision: .applied),
            change("c.txt"),
        ]
        let (model, client) = await loaded(before, summary: done)
        if model.isTicked("c.txt") { model.toggle("c.txt") }
        #expect(model.selection.isEmpty)
        client.undoReply = ApplyResult(
            applyId: "ap1", status: .undone, changeSet: summary(total: 3))
        client.set(
            summary: summary(total: 3), rows: [change("a.txt"), change("b.txt"), change("c.txt")])
        await model.undo()
        #expect(model.selection == ["a.txt", "b.txt"])
    }

    @Test func undoSendsTheLatestApplyAndReportsWhatWasKept() async {
        let done = summary(state: .applied, total: 1, undoable: "ap9")
        let (model, client) = await loaded([change("a.txt", decision: .applied)], summary: done)
        #expect(model.canUndo)
        client.undoReply = ApplyResult(
            applyId: "ap9", status: .undone, kept: [KeptFile(path: "a.txt", reason: "edited")],
            changeSet: summary(total: 1))
        client.set(summary: summary(total: 1), rows: [change("a.txt")])
        await model.undo()
        #expect(client.undone == [ApplyRef(runId: "r1", applyId: "ap9")])
        #expect(model.outcome?.kind == .undone)
        #expect(model.outcome?.kept == [ReviewText.quoted("a.txt") + ": edited"])
        #expect(model.outcome?.headline == "Undone, except 1 file")
        #expect(model.outcome?.unfinished == true)
        #expect(!model.canUndo)
        #expect(model.selection == ["a.txt"])
    }

    @Test func interruptedStateOffersFinishAndUndoAndBlocksApply() async {
        let pending = summary(total: 1, interrupted: [InterruptedApply(applyId: "ap2")])
        let (model, client) = await loaded([change("a.txt")], summary: pending)
        #expect(model.interrupted?.choices == [.finish, .undo])
        #expect(!model.canApply)
        #expect(!model.canUndo)
        client.resumeReply = ApplyResult(
            applyId: "ap2", status: .applied,
            rows: [
                ApplyRowResult(path: "a.txt", outcome: .applied, decision: .applied)
            ], changeSet: summary(state: .applied, total: 1, undoable: "ap2"))
        client.set(
            summary: summary(state: .applied, total: 1, undoable: "ap2"),
            rows: [change("a.txt", decision: .applied)])
        await model.resume(.finish)
        #expect(
            client.resumed == [ResumeApplyRequest(runId: "r1", applyId: "ap2", choice: .finish)])
        #expect(model.interrupted == nil)
        #expect(model.outcome?.headline == "Applied 1 file.")
    }

    @Test func resumeIsRefusedWithoutAnInterruptedApply() async {
        let (model, client) = await loaded([change("a.txt")])
        await model.resume(.undo)
        #expect(client.resumed.isEmpty)
    }

    @Test func conflictRowsNeedAChoiceBeforeApply() async {
        let rows = [change("a.txt"), change("gone.txt", .deleted)]
        let (model, client) = await loaded(rows)
        client.applyReply = ApplyResult(
            applyId: "ap1", status: .applied,
            rows: [
                ApplyRowResult(path: "a.txt", outcome: .conflict),
                ApplyRowResult(path: "gone.txt", outcome: .conflict),
            ])
        await model.apply()
        #expect(model.conflictPaths == ["a.txt", "gone.txt"])
        #expect(model.group(of: model.row("a.txt")!) == .conflicts)
        #expect(model.conflictChipText == "2 conflicts")
        #expect(model.unresolvedConflicts == ["a.txt", "gone.txt"])
        #expect(!model.canApply)
        #expect(model.resolutionChoices(for: "a.txt") == [.keepMine, .takeAgents, .keepBoth])
        // Keep both is not offered for a deletion.
        #expect(model.resolutionChoices(for: "gone.txt") == [.keepMine, .takeAgents])
        model.resolve("gone.txt", as: .keepBoth)
        #expect(model.resolutions["gone.txt"] == nil)
        model.resolve("a.txt", as: .keepBoth)
        model.resolve("gone.txt", as: .takeAgents)
        #expect(model.canApply)
        let request = model.applyRequest()
        #expect(request?.resolutions == ["a.txt": .keepBoth, "gone.txt": .takeAgents])
        // An unticked conflict does not hold Apply back and sends no choice.
        model.toggle("gone.txt")
        #expect(model.applyRequest()?.resolutions == ["a.txt": .keepBoth])
    }

    @Test func unresolvedUntickedConflictDoesNotBlockApply() async {
        let (model, client) = await loaded([change("a.txt"), change("b.txt")])
        client.applyReply = ApplyResult(
            applyId: "ap1", status: .applied,
            rows: [ApplyRowResult(path: "a.txt", outcome: .conflict)])
        await model.apply()
        model.toggle("a.txt")
        #expect(model.unresolvedConflicts.isEmpty)
        #expect(model.canApply)
    }

    @Test func discardAsksTheDaemonAndClearsTheSelection() async {
        let (model, client) = await loaded([change("a.txt")])
        let after = summary(state: .discarded, total: 1)
        client.discardReply = after
        client.set(summary: after, rows: [change("a.txt", decision: .discarded)])
        await model.discard()
        #expect(client.discarded == [ChangeSetRef(runId: "r1", changeSetId: "cs1")])
        #expect(model.selection.isEmpty)
        #expect(!model.canDiscard)
        #expect(!model.canApply)
    }

    @Test func daemonErrorShowsItsMessageAndKeepsTheSelection() async {
        let (model, client) = await loaded([change("a.txt")])
        client.failApply = "Another apply is running."
        await model.apply()
        #expect(model.errorText == "Another apply is running.")
        #expect(model.selection == ["a.txt"])
        #expect(!model.isBusy)
    }

    @Test func groupsAndChips() async {
        let (model, _) = await loaded([
            change("a.txt"),
            change("package.json", flags: [.protected]),
            change("x\u{200B}y", flags: [.hiddenChars]),
            change("out.js", flags: [.ignored]),
        ])
        let order = model.groups.map(\.group)
        #expect(order == [.attention, .changes, .ignored])
        #expect(model.attentionChipText == "2 need attention")
        #expect(model.conflictChipText == nil)
        #expect(model.headerText == "4 files · +340 \u{2212}58 · checkpoint at 10:00:00")
    }

    @Test func incompleteCheckpointShowsItsWarning() async {
        let (model, _) = await loaded(
            [change("a.txt")],
            summary: summary(total: 1, warning: ChangeSetWarning.incomplete))
        #expect(model.warningText == "The agent's last writes may be missing.")
    }

    @Test func packageJsonReasonIsTheSpecText() async {
        let (model, _) = await loaded([change("package.json", flags: [.protected])])
        #expect(
            model.attentionReason(for: model.row("package.json")!)
                == "package.json scripts run during installs and builds. "
                + "Read this change before applying it.")
    }

    @Test func aLateDiffDoesNotReplaceANewerOne() async {
        let (model, client) = await loaded([change("a.txt"), change("b.txt")])
        client.diffs["b.txt"] = FileDiffReply(
            path: "b.txt",
            hunks: [
                DiffHunk(
                    baseStart: 1, baseLines: 0, headStart: 1, headLines: 1,
                    lines: [DiffLine(op: .added, text: "x")])
            ])
        await model.show("a.txt")
        await model.show("b.txt")
        #expect(model.selectedPath == "b.txt")
        #expect(model.diff?.path == "b.txt")
    }

    @Test func hiddenCharactersInDiffTextBecomeMarkers() {
        #expect(ReviewText.safe("a\u{202E}b\tc") == "a\\u{202E}b\tc")
        #expect(ReviewText.safe("<b>x</b> [l](http://e)") == "<b>x</b> [l](http://e)")
    }

    @Test func letters() {
        #expect(ReviewModel.letter(.added) == "A")
        #expect(ReviewModel.letter(.modified) == "M")
        #expect(ReviewModel.letter(.deleted) == "D")
        #expect(ReviewModel.letter(.renamed) == "R")
    }
}

// MARK: URL

@Suite struct ReviewURLTests {
    @Test func goodForm() {
        #expect(ReviewURL.parse(URL(string: "aviary://review/r-7c1e4a90")!) == "r-7c1e4a90")
        #expect(ReviewURL.parse(URL(string: "AVIARY://REVIEW/01HZX_a-9")!) == "01HZX_a-9")
        #expect(ReviewURL.url(runId: "r-1")?.absoluteString == "aviary://review/r-1")
    }

    @Test(arguments: [
        "aviary://review/", "aviary://review", "aviary://review//r1", "aviary://review/r1/",
        "aviary://review/r1/extra", "aviary://review/r1?x=1", "aviary://review/r1#f",
        "aviary://review/..", "aviary://review/%2e%2e", "aviary://review/r%2F1",
        "aviary://review/r%001", "aviary://review/r 1", "aviary://review/r.1",
        "aviary://evil/r1", "aviary://review:80/r1", "aviary://user@review/r1",
        "aviary://user:pw@review/r1", "http://review/r1", "file:///review/r1",
        "aviary:review/r1", "aviary:///r1", "aviary://review/\u{202E}r1",
        "aviary://review/" + String(repeating: "a", count: 65),
    ])
    func hostileForms(_ text: String) {
        let url =
            URL(string: text)
            ?? URL(string: text.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? "")
        if let url { #expect(ReviewURL.parse(url) == nil) }
    }

    @Test func idRules() {
        #expect(ReviewURL.isValidRunId(String(repeating: "a", count: 64)))
        #expect(!ReviewURL.isValidRunId(""))
        #expect(!ReviewURL.isValidRunId("ü"))
        #expect(ReviewURL.url(runId: "a/b") == nil)
    }
}

// MARK: UX-4

@MainActor
@Suite struct RunChangesModelTests {
    private func run(_ id: String, _ state: RunState) -> RunSummary {
        RunSummary(
            id: id, projectId: "p", agentId: "claude-code", state: state, cwd: "/p",
            profile: "default")
    }

    @Test func chipCountsFollowTheRows() {
        let none = RunChangeChip.make(rows: [])
        #expect(none == .none)
        let pending = RunChangeChip.make(rows: [change("a"), change("b")])
        #expect(pending == RunChangeChip(status: .pending, toReview: 2, applied: 0))
        let partial = RunChangeChip.make(rows: [change("a", decision: .applied), change("b")])
        #expect(partial == RunChangeChip(status: .partial, toReview: 1, applied: 1))
        let applied = RunChangeChip.make(rows: [change("a", decision: .applied)])
        #expect(applied == RunChangeChip(status: .applied, toReview: 0, applied: 1))
        let discarded = RunChangeChip.make(rows: [change("a", decision: .discarded)])
        #expect(discarded.status == .discarded)
    }

    @Test func refreshAsksOnlyAboutEndedRunsAndKeepsFinalChips() async {
        let client = FakeChangesClient()
        client.set(summary: summary(total: 2), rows: [change("a"), change("b")])
        let model = RunChangesModel(client: client)
        await model.refresh(runs: [run("live", .running), run("done", .completed)])
        #expect(model.chips["live"] == nil)
        #expect(model.chip(for: run("done", .completed)).status == .pending)
        // A pending chip is asked about again; an applied one is kept.
        client.set(
            summary: summary(state: .applied, total: 1), rows: [change("a", decision: .applied)])
        await model.refresh(runs: [run("done", .completed)])
        #expect(model.chips["done"]?.status == .applied)
        client.set(summary: summary(total: 1), rows: [change("a")])
        await model.refresh(runs: [run("done", .completed)])
        #expect(model.chips["done"]?.status == .applied)
        model.invalidate("done")
        await model.refresh(runs: [run("done", .completed)])
        #expect(model.chips["done"]?.status == .pending)
    }

    @Test func aRunWithoutAChangeSetHasNoChip() async {
        let client = FakeChangesClient()
        let model = RunChangesModel(client: client)
        await model.refresh(runs: [run("done", .failed)])
        #expect(model.chips["done"] == RunChangeChip.none)
    }
}
