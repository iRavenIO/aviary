import AviaryKit
import Foundation
import Testing

@testable import aviary

private let esc = "\u{1B}"
private let off = "\u{1B}[0m"
private let styled = TerminalStyle(styled: true, width: 80)

/// What the lines look like at a styled terminal: which colour, and always a word beside it.
@Suite(.serialized) struct StyledOutputTests {
    @Test func anErrorSaysErrorInRedAndWhatToDoNow() {
        #expect(
            styled.problem(RunText.prefix + "that is not a run id")
                == "\(esc)[31mError:\(off) that is not a run id\n"
                + "\(esc)[2mSee the run ids with: aviary ps\(off)")
        #expect(
            styled.problem("aviary: --list takes no run id")
                == "\(esc)[31mError:\(off) --list takes no run id")
        #expect(
            styled.problem("Error: Unknown option\nUsage: x")
                == "\(esc)[31mError:\(off) Unknown option\nUsage: x")
        #expect(styled.problem("  a file name") == "  a file name")
    }

    @Test func onlyTheLinesOfAviaryAreYellow() {
        #expect(
            styled.note(RunText.prefix + "run r1 goes on")
                == "\(esc)[93m\(RunText.prefix)run r1 goes on\(off)")
        #expect(styled.note("a line of the agent") == "a line of the agent")
    }

    @Test func anEmptyListNamesTheNextCommand() {
        #expect(
            styled.empty("No active runs.")
                == "No active runs.\n\(esc)[2mStart a run with: aviary run\(off)")
        #expect(styled.empty("No settings.") == "No settings.")
    }

    @Test func aVerdictIsJudgedByItsOwnWordsAndNotByTheNameOfTheRun() {
        #expect(styled.verdict("All: ok (runs: 2)") == "All: \(esc)[32mok\(off) (runs: 2)")
        #expect(
            styled.verdict("Installation log: FAILED")
                == "Installation log: \(esc)[31mFAILED\(off)")
        #expect(
            styled.verdict("Run \"a\": ok, b\": FAILED")
                == "Run \"a\": ok, b\": \(esc)[31mFAILED\(off)")
        #expect(
            styled.verdict("Run \"a\": no fault, but nobody has compared the keys")
                == "Run \"a\": \(esc)[33mno fault, but nobody has compared the keys\(off)")
        #expect(styled.verdict("  fault: gap") == "  \(esc)[31mfault:\(off) gap")
        #expect(styled.verdict("  12 records") == "  12 records")
    }

    @Test func aStateTakesTheColourOfItsWord() {
        #expect(CellRole.of(title: "STATE", cell: "running") == .success)
        #expect(CellRole.of(title: "State", cell: "Build failed") == .failure)
        #expect(CellRole.of(title: "STATE", cell: "paused") == .warning)
        #expect(CellRole.of(title: "STATE", cell: "completed") == nil)
        #expect(CellRole.of(title: "STATE", cell: "exited (0)") == nil)
        #expect(CellRole.of(title: "STATE", cell: "exited (2)") == .failure)
        #expect(CellRole.of(title: "BLOCKED", cell: "0") == nil)
        #expect(CellRole.of(title: "BLOCKED", cell: "3") == .failure)
        // A name is never judged.
        #expect(CellRole.of(title: "NAME", cell: "failed") == nil)
    }

    /// Every command: only the named colours, nothing from a run, and under them the plain words
    /// of the table.
    @Test func theCommandsWriteOnlyTheNamedColours() async throws {
        var sample = try OutputSample(environment: ["TERM": "xterm-256color"], style: styled)
        try await sample.all()
        var bare = sample.text
        for role in TerminalStyle.Role.allCases {
            bare = bare.replacingOccurrences(of: "\(esc)[\(role.code)m", with: "")
        }
        bare = bare.replacingOccurrences(of: off, with: "")
        #expect(!bare.utf8.contains(0x1B))
        #expect(!bare.utf8.contains(0x07))

        var plain = try OutputSample(environment: [:], style: .plain)
        plain.world.daemon.state.withLock {
            $0.runs = sample.world.daemon.state.withLock { $0.runs }
        }
        try await plain.run(["ps"])
        let table = try #require(plain.text.split(separator: "--- err").first)
        #expect(bare.contains(table))
        sample.text = ""
        for words in [["ps"], ["activity"], ["access", "list"], ["credential", "list"]] {
            try await sample.run(words)
        }
        try Pictures.keep("list", sample.text)
    }

    /// The screens a person sees, kept for the pictures when `AVIARY_CLI_DUMP` names a folder.
    @Test func theScreensOfTheDesign() throws {
        let home = HomeData(
            runs: [
                RunSummary(
                    id: "r1", projectId: "p", agentId: "claude-code", state: .running,
                    startedAt: 3, cwd: "/Users/robin/code/shop", profile: "balanced",
                    title: "Fix the checkout total"),
                RunSummary(
                    id: "r3", projectId: "p", agentId: "codex", state: .paused, startedAt: 2,
                    cwd: "/Users/robin/code/website", profile: "strict", title: "Release notes"),
            ],
            images: [
                ImageSummary(kind: .base, agentId: "claude-code", version: 1, status: .ready)
            ],
            signIn: [HomeSignIn(agent: "claude-code", signedIn: true)])
        for width in [80, 40] {
            let lines = HomeView.lines(
                home, selected: 1, note: "Stopped run r2 (completed).", styled: true,
                width: width, height: 14)
            #expect(lines[0] == "\(esc)[93mAviary\(off)")
            #expect(
                lines.allSatisfy { TextWidth.of(TerminalControl.withoutColour($0)) <= width })
            try Pictures.keep("home-\(width)", lines.joined(separator: "\n"))
        }
        let question = styled.title("Delete the golden image cimg_1?")
        let menu = ChoiceMenu.lines(
            titles: ["Keep the image", "Delete the image"], selected: 0, colour: true)
        try Pictures.keep("question", ([question] + menu).joined(separator: "\n"))
        let steps = [
            StepBar.Step("Fetch the base", state: .done),
            StepBar.Step("Copy the disk", state: .active), StepBar.Step("Seal"),
            StepBar.Step("Check", state: .failed),
        ]
        let progress =
            [Spinner.line(sentence: "Starting the run", tick: 0, style: styled)]
            + StepBar.lines(steps, tick: 2, style: styled)
            + [styled.success("Image built."), styled.warning("The base image is old.")]
        try Pictures.keep("progress", progress.joined(separator: "\n"))
        let words =
            RunText.detachLines(runId: "r1", elapsed: "12m 34s").map(styled.note) + [
                "",
                styled.problem(RunText.prefix + "the Aviary daemon is not available: no answer"),
                "", styled.empty("No active runs."), "",
                styled.title("Secret for github (not shown):"), "",
                styled.verdict("Installation log: ok"), styled.verdict("  fault: gap at record 4"),
                styled.verdict("All: FAILED (runs: 2, with faults: 1)"),
            ]
        try Pictures.keep("words", words.joined(separator: "\n"))
    }
}

/// Texts with their escapes, kept only when `AVIARY_CLI_DUMP` names a folder.
private enum Pictures {
    static func keep(_ name: String, _ text: String) throws {
        guard let folder = ProcessInfo.processInfo.environment["AVIARY_CLI_DUMP"] else { return }
        try text.write(toFile: "\(folder)/\(name).ansi", atomically: false, encoding: .utf8)
    }
}
