import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import Testing

/// Test UX-4: run state and change status are separate, and pending and directly written
/// changes can be told apart (spec 4.3). Also the texts of the Review window's diff pane.
@MainActor @Suite struct ReviewChipTests {
    private let completed = RunSummary(
        id: "run_01HZX3K5M7N9P2Q4R6S8T0V2W4", projectId: "p", agentId: "claude-code",
        state: .completed, exitCode: 0, cwd: "/p", profile: "default")

    @Test func stateAndChangeStatusStaySeparate() {
        let chip = RunChangeChip(status: .pending, toReview: 12, applied: 0)
        let model = RunsRowMapper.model(completed, now: .distantPast, chip: chip)
        #expect(model.state == .completed)
        #expect(model.change == .pending)
        #expect(model.toReview == 12)
        #expect(RunsRowMapper.changeText(chip) == "12 to review")
        #expect(model.spoken.contains("12 to review"))
    }

    @Test func eachStatusHasItsOwnText() {
        let texts = [
            RunsRowMapper.changeText(.none),
            RunsRowMapper.changeText(RunChangeChip(status: .pending, toReview: 12, applied: 0)),
            RunsRowMapper.changeText(RunChangeChip(status: .partial, toReview: 3, applied: 9)),
            RunsRowMapper.changeText(RunChangeChip(status: .applied, toReview: 0, applied: 12)),
            RunsRowMapper.changeText(RunChangeChip(status: .discarded, toReview: 0, applied: 0)),
            RunsRowMapper.changeText(RunChangeChip(status: .direct, toReview: 0, applied: 12)),
        ]
        #expect(
            texts == [
                "No changes", "12 to review", "9 applied · 3 to review", "Applied 12",
                "Discarded", "Written directly · 12",
            ])
        #expect(Set(texts).count == texts.count)
        #expect(ChangeStatus.pending.symbol != ChangeStatus.direct.symbol)
    }

    @Test func reviewEntryAppearsOnlyWhenThereIsAChangeSet() {
        #expect(!RunsRowMapper.hasChanges(.none))
        #expect(RunsRowMapper.hasChanges(RunChangeChip(status: .pending, toReview: 1, applied: 0)))
        #expect(RunsRowMapper.hasChanges(RunChangeChip(status: .applied, toReview: 0, applied: 1)))
    }

    @Test func titleNamesAgentAndProject() {
        #expect(
            ReviewTitle.text(run: completed, runId: completed.id)
                == "Review changes - Claude Code - p")
        #expect(ReviewTitle.text(run: nil, runId: "x") == "Review changes - x")
    }

    @Test func diffLinesAreTextWithMarkers() {
        #expect(ReviewDiffText.line(DiffLine(op: .added, text: "a\u{202E}b")) == "+a\\u{202E}b")
        #expect(ReviewDiffText.line(DiffLine(op: .removed, text: "x")) == "-x")
        #expect(ReviewDiffText.line(DiffLine(op: .context, text: "y")) == " y")
        let binary = FileDiffReply(path: "a.bin", hunks: [], binary: true, headSize: 1_200_000)
        #expect(ReviewDiffText.binary(binary).hasPrefix("Binary file, "))
    }
}
