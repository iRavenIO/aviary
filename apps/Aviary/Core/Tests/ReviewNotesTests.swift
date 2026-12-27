import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

/// What the Review view says so that nothing of a change stays out of sight. The person decides
/// here what comes into the project, so each rule has a test.
@MainActor @Suite struct ReviewNotesTests {
    private struct Client: ChangesClient {
        var rows: [ChangeRow]
        var total: Int?
        var reply: ApplyResult?

        private var summary: ChangeSetSummary {
            ChangeSetSummary(
                changeSet: ChangeSet(
                    id: "cs1", runId: RunID(rawValue: "run_01HZX3K5M7N9P2Q4R6S8T0V2W4")!,
                    checkpointN: 1, state: .pending, stats: nil, createdAt: 0),
                total: total ?? rows.count)
        }
        func changeSets(runId: String) async throws -> [ChangeSetSummary] { [summary] }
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
            FileDiffReply(path: request.path, hunks: [])
        }
        func resumeApply(_ request: ResumeApplyRequest) async throws -> ApplyResult {
            throw CancellationError()
        }
    }

    private static func row(
        _ path: String, _ kind: ChangeKind = .modified, flags: Set<ChangeFlag> = [],
        mode: Int? = nil, baseMode: Int? = nil
    ) -> ChangeRow {
        ChangeRow(
            change: Change(
                changesetId: "cs1", path: path, kind: kind, flags: flags, mode: mode,
                baseMode: baseMode))
    }

    private static func model(
        _ rows: [ChangeRow], total: Int? = nil, reply: ApplyResult? = nil
    ) async -> ReviewModel {
        let model = ReviewModel(
            runId: "r1", client: Client(rows: rows, total: total, reply: reply))
        await model.load()
        return model
    }

    // MARK: Characters

    @Test(arguments: [
        "\u{2028}", "\u{2029}", "\u{00AD}", "\u{3164}", "\u{115F}", "\u{180E}", "\u{2062}",
        "\u{E0041}", "\u{E0100}", "\u{00A0}", "\u{2003}", "\u{3000}", "\u{2800}", "\u{E000}",
        "\u{202E}", "\u{200B}", "\u{7F}", "\u{1B}",
    ])
    func aCharacterThatDrawsNothingIsShownAsAMarker(hidden: String) {
        let code = String(hidden.unicodeScalars.first!.value, radix: 16, uppercase: true)
        #expect(ReviewText.safe("a\(hidden)b") == "a\\u{\(code)}b")
        #expect(ReviewText.marked("a\(hidden)b") == "a\\u{\(code)}b")
    }

    @Test func plainTextStaysAsItIs() {
        for text in ["let a = 1\t// ok", "caf\u{E9}", "\u{645}\u{631}", "\u{2764}\u{FE0F}", ""] {
            #expect(ReviewText.safe(text) == text)
        }
        // The form mark alone, away from an emoji, carries hidden data.
        #expect(ReviewText.safe("a\u{FE0F}") == "a\\u{FE0F}")
        // The text's own backslashes are doubled, so it cannot write a marker.
        #expect(ReviewText.safe("\\u{202E}") == "\\\\u{202E}")
        // A display form is not doubled again.
        #expect(ReviewText.marked("a\\u{202E}") == "a\\u{202E}")
    }

    /// Right-to-left letters keep their own place, so the code beside them stays in its order.
    @Test func lettersFromRightToLeftDoNotTurnTheLineRound() {
        #expect(ReviewText.inOrder("a = 1 + 2") == "a = 1 + 2")
        #expect(
            ReviewText.inOrder("\u{645}\u{631} \u{645} = 1 + 2")
                == "\u{200E}\u{2067}\u{645}\u{631} \u{645}\u{2069} = 1 + 2")
        #expect(ReviewText.inOrder("1 \u{5D0}") == "\u{200E}1 \u{2067}\u{5D0}\u{2069}")
        // The controls the app adds never come from the text itself.
        #expect(ReviewText.name("\u{2069}\u{5D0}").hasPrefix("\u{200E}\\u{2069}"))
    }

    @Test func theHeadDoesNotSayNoChangesBeforeItIsKnown() async {
        let model = ReviewModel(runId: "r1", client: Client(rows: [Self.row("a")]))
        #expect(model.titleText == "Reading the changes")
        await model.load()
        #expect(model.titleText == model.headerText)
    }

    @Test func aQuotedNameCannotLeaveItsQuotationMarks() {
        let quoted = ReviewText.quoted("a\u{201D} \u{00B7} Applied")
        #expect(quoted == "\u{201C}\u{2068}a\\u{201D} \u{00B7} Applied\u{2069}\u{201D}")
        #expect(quoted.filter { $0 == "\u{201D}" }.count == 1)
    }

    @Test func namesInTheOutcomeAreQuoted() async {
        let name = "x: applied. Nothing left"
        let model = await Self.model(
            [Self.row(name)],
            reply: ApplyResult(
                applyId: "ap1", status: .applied,
                rows: [ApplyRowResult(path: name, outcome: .failed, reason: "no\u{2028}space")]))
        await model.apply()
        #expect(
            model.outcome?.details == [
                "Not written: \(ReviewText.quoted(name)): no\\u{2028}space"
            ])
        #expect(model.outcome?.unfinished == true)
    }

    // MARK: What is not on screen

    @Test func filesThatCouldNotBeListedAreCounted() async {
        #expect(await Self.model([Self.row("a")]).missingRowsText == nil)
        let model = await Self.model([Self.row("a")], total: 9)
        #expect(model.missingRowsText?.hasPrefix("Only 1 of 9 files could be listed.") == true)
        #expect(model.discardMessage.contains("9 files"))
    }

    @Test func tickedFilesTheFilterHidesAreCountedAndStillSent() async {
        let model = await Self.model([Self.row("a.txt"), Self.row("b.txt"), Self.row("c.txt")])
        #expect(model.hiddenTickedText == nil)
        model.filterQuery = "a.t"
        #expect(model.hiddenTickedText == "2 ticked files are hidden. Apply still writes them.")
        model.toggle("b.txt")
        #expect(model.hiddenTickedText == "1 ticked file is hidden. Apply still writes it.")
        #expect(model.applyRequest()?.selections == ["a.txt", "c.txt"])
    }

    @Test func aCutDiffSaysSoAndThatApplyWritesAll() {
        let hunk = DiffHunk(
            baseStart: 1, baseLines: 0, headStart: 1, headLines: 1,
            lines: [DiffLine(op: .added, text: "a\n")])
        let cut = FileDiffReply(path: "a", hunks: [hunk], truncated: true, headSize: 5_000_000)
        #expect(ReviewModel.cutText(cut).contains("1 line is shown, and there are more."))
        #expect(ReviewModel.cutText(cut).contains("Apply writes the whole file ("))
        // Without one line it must not read as "no changes".
        let none = FileDiffReply(path: "a", hunks: [], truncated: true)
        #expect(
            ReviewModel.noLinesText(.modified, diff: none).hasPrefix(
                "This diff is too large to show."))
    }

    @Test func aChangeWithoutLinesSaysWhatChanged() {
        let none = FileDiffReply(path: "a", hunks: [])
        #expect(ReviewModel.noLinesText(.modeChanged, diff: none).contains("permissions"))
        #expect(ReviewModel.noLinesText(.renamed, diff: none).contains("name"))
        #expect(ReviewModel.noLinesText(.modified, diff: none) == "No changed lines.")
        #expect(
            ReviewModel.permissionsText(Self.row("a", mode: 0o100755, baseMode: 0o100644))
                == "Permissions: 644 before, 755 now.")
        #expect(ReviewModel.permissionsText(Self.row("a", mode: 0o644)) == nil)
    }

    /// A protected file that also hides characters says both; the first reason is as before.
    @Test func everyReasonForACarefulReadIsShown() async {
        let row = Self.row("Makefile", flags: [.protected, .hiddenChars, .executableAdded])
        let model = await Self.model([row, Self.row("b")])
        let reasons = model.attentionReasons(for: row)
        #expect(reasons.count == 3 && reasons.first == model.attentionReason(for: row))
        #expect(reasons[1].contains("hidden characters") && reasons[2].contains("executable"))
        #expect(model.attentionReasons(for: Self.row("b")).isEmpty)
    }

    @Test func theNextFileToReadGoesRoundAndTicksNothing() async {
        let model = await Self.model([
            Self.row("a", flags: [.protected]), Self.row("b"), Self.row("c", flags: [.large]),
        ])
        let before = model.selection
        #expect(model.nextAttention == "a")
        model.reveal("a")
        #expect(model.nextAttention == "c")
        model.reveal("c")
        #expect(model.nextAttention == "a")
        // The filter hides no risk: the file is still counted, with a way to it.
        model.filterQuery = "b"
        #expect(model.attentionCount == 2 && model.nextAttention == "a")
        #expect(model.selection == before)
    }

    // MARK: The question and the hints

    @Test func theDiscardQuestionNamesTheNumberOfFiles() async {
        #expect(
            await Self.model([Self.row("a")]).discardMessage
                == "The agent's changes to 1 file are dropped. Your project stays as it is.")
        #expect(
            await Self.model([Self.row("a"), Self.row("b")]).discardMessage.contains("2 files"))
    }

    @Test func theHintSaysWhyApplyWaits() async {
        let model = await Self.model(
            [Self.row("a")],
            reply: ApplyResult(
                applyId: "ap1", status: .applied,
                rows: [ApplyRowResult(path: "a", outcome: .conflict)]))
        #expect(model.applyHint == nil && model.canApply)
        await model.apply()
        #expect(model.applyHint == "Choose what to do with 1 conflict first." && !model.canApply)
        model.toggle("a")
        #expect(model.applyHint == "Tick the files to apply." && !model.canApply)
    }

    // MARK: Lines

    @Test func linesThatDifferOnlyInTheirEndingSaySo() {
        func endings(_ lines: [DiffLine]) -> [String?] {
            DiffRows.rows(
                for: DiffHunk(baseStart: 1, baseLines: 1, headStart: 1, headLines: 1, lines: lines)
            ).map(\.ending)
        }
        #expect(
            endings([DiffLine(op: .removed, text: "a\r\n"), DiffLine(op: .added, text: "a\n")])
                == ["ends with a Windows line ending", nil])
        #expect(
            endings([DiffLine(op: .removed, text: "a"), DiffLine(op: .added, text: "a\n")])
                == ["ends without a line ending", nil])
        // A file that ends its lines the Windows way everywhere needs no word on each line.
        #expect(
            endings([DiffLine(op: .removed, text: "a\r\n"), DiffLine(op: .added, text: "b\r\n")])
                == [nil, nil])
    }

    @Test func aVeryLongLineIsCutAndCounted() {
        #expect(DiffRows.cut("abc", limit: 3) == ("abc", 0))
        #expect(DiffRows.cut("abcd", limit: 3) == ("abc", 1))
        #expect(DiffRows.cut("\u{E9}\u{E9}", limit: 2) == ("\u{E9}\u{E9}", 0))
        // One letter with many marks is one character, and is cut all the same.
        let pile = "e" + String(repeating: "\u{301}", count: 5_000)
        #expect(DiffRows.cut(pile, limit: 2_000).left == 3_001)
    }

    @Test func twoThousandFilesKeepTheirOrderAndCount() async {
        let rows = (0..<2_000).map { Self.row("dir\($0 % 40)/file\($0).txt") }
        let model = await Self.model(rows)
        #expect(model.columnRows.count == 2_000 && model.selection.count == 2_000)
        #expect(model.approveTitle == "Approve and apply 2000 files")
    }
}
