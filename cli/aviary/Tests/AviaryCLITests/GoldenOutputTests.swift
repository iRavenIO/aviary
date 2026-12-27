import AviaryKit
import Foundation
import Synchronization
import Testing

@testable import aviary

private let esc = "\u{1B}"
private let bold = "\u{1B}[1m"
private let head = "\u{1B}[1;36m"
private let dim = "\u{1B}[2m"
private let inverse = "\u{1B}[7m"
private let off = "\u{1B}[0m"

private func run(
    _ id: String, _ state: RunState, started: Int64? = nil, title: String? = nil,
    cwd: String = "/p"
) -> RunSummary {
    RunSummary(
        id: id, projectId: "p", agentId: "claude-code", state: state, startedAt: started,
        cwd: cwd, profile: "balanced", title: title)
}

private let threeRuns = HomeData(
    runs: [
        run("r1", .running, started: 100, cwd: "/p/one"),
        run("r2", .paused, started: 300, title: "fix tests", cwd: "/p/two"),
        run("r3", .running, started: 200, title: "build", cwd: "/p/three"),
    ],
    images: [
        ImageSummary(kind: .base, agentId: "claude-code", version: 1, status: .ready),
        ImageSummary(
            kind: .project, agentId: "claude-code", projectId: "proj", version: 2,
            status: .outdated),
    ],
    signIn: [HomeSignIn(agent: "claude-code", signedIn: true)])

private func blank(_ count: Int) -> [String] { Array(repeating: "", count: count) }

@Suite struct GoldenOutputTests {
    // MARK: aviary ps

    static let psRuns = [run("r1", .running, cwd: "/Users/a/proj")]

    @Test func psTablePlainAndStyledAt80() {
        let plain = PsCommand.table(Self.psRuns, style: TerminalStyle(styled: false, width: 80))
        #expect(
            plain == """
                RUN  STATE    AGENT        POSTURE   FOLDER
                r1   running  claude-code  balanced  /Users/a/proj
                """)
        let styled = PsCommand.table(Self.psRuns, style: TerminalStyle(styled: true, width: 80))
        #expect(
            styled == "\(head)RUN\(off)  \(head)STATE\(off)    \(head)AGENT\(off)        "
                + "\(head)POSTURE\(off)   \(head)FOLDER\(off)\n"
                + "r1   \(esc)[32mrunning\(off)  claude-code  balanced  /Users/a/proj")
    }

    @Test func psTableShowsTheTitleOfARunWithNoProject() {
        let runs = [run("r1", .running, title: "Claude Desktop", cwd: "")]
        let plain = PsCommand.table(runs, style: TerminalStyle(styled: false, width: 100))
        let lines = plain.split(separator: "\n").map(String.init)
        #expect(lines[0].hasPrefix("RUN  NAME"))
        #expect(lines[1].contains("Claude Desktop"))
        #expect(lines[1].hasPrefix("r1"))
    }

    @Test func psTablePlainAndStyledAt40() {
        let plain = PsCommand.table(Self.psRuns, style: TerminalStyle(styled: false, width: 40))
        #expect(
            plain == """
                RUN  STATE    AGENT     POSTURE  FOLDER
                r1   running  claude-…  balanc…  /Users…
                """)
        let styled = PsCommand.table(Self.psRuns, style: TerminalStyle(styled: true, width: 40))
        #expect(
            styled == "\(head)RUN\(off)  \(head)STATE\(off)    \(head)AGENT\(off)     "
                + "\(head)POSTURE\(off)  \(head)FOLDER\(off)\n"
                + "r1   \(esc)[32mrunning\(off)  claude-…  balanc…  /Users…")
    }

    // MARK: result lines

    @Test func statusLinesPlainAndStyled() {
        let plain = TerminalStyle(styled: false, width: 80)
        let styled = TerminalStyle(styled: true, width: 80)
        #expect(plain.status(.success, "done") == "ok: done")
        #expect(plain.status(.failure, "done") == "failed: done")
        #expect(plain.status(.warning, "done") == "warning: done")
        #expect(styled.status(.success, "done") == "\(esc)[32m✓\(off) done")
        #expect(styled.status(.failure, "done") == "\(esc)[31mError:\(off) done")
        #expect(styled.status(.warning, "done") == "\(esc)[33mWarning:\(off) done")
    }

    // MARK: choice menu

    @Test func choiceMenuFramePlainAndStyled() {
        let start = "\r\(esc)[2K"
        let styled = ChoiceMenu.frame(
            ChoiceMenu.lines(titles: ["No", "Yes"], selected: 0, colour: true), redraw: false)
        #expect(
            styled == "\(start)\(inverse)> No\(off)\r\n\(start)  Yes\r\n\(start)"
                + "\(dim)\(ChoiceMenu.hint)\(off)\r\n")
        let plain = ChoiceMenu.frame(
            ChoiceMenu.lines(titles: ["No", "Yes"], selected: 1, colour: false), redraw: true)
        #expect(
            plain == "\(esc)[3A\(start)  No\r\n\(start)> Yes\r\n\(start)" + ChoiceMenu.hint
                + "\r\n")
    }

    // MARK: the home

    @Test func homeWithNoRunsAt80x24() {
        let data = HomeData(signIn: [HomeSignIn(agent: "claude-code", signedIn: false)])
        let plain = HomeView.lines(data, selected: 0, styled: false, width: 80, height: 24)
        #expect(
            plain == [
                "Aviary", "Runs", "  No runs.", "Images", "  No images.", "Sign-in",
                "  claude-code  not signed in",
            ] + blank(16) + [HomeView.keysLine])
        let styled = HomeView.lines(data, selected: 0, styled: true, width: 80, height: 24)
        #expect(
            styled == [
                "\(esc)[93mAviary\(off)", "\(head)Runs\(off)", "  No runs.",
                "\(head)Images\(off)", "  No images.", "\(head)Sign-in\(off)",
                "  claude-code  not signed in",
            ] + blank(16) + ["\(dim)\(HomeView.keysLine)\(off)"])
    }

    @Test func homeWithThreeRunsAt80x24NewestFirst() {
        let plain = HomeView.lines(threeRuns, selected: 1, styled: false, width: 80, height: 24)
        #expect(
            plain == [
                "Aviary", "Runs",
                "  fix tests  paused   /p/two",
                "> build      running  /p/three",
                "  r1         running  /p/one",
                "Images",
                "  claude-code (base)  Ready",
                "  proj / claude-code  Outdated",
                "Sign-in",
                "  claude-code  signed in",
            ] + blank(13) + [HomeView.keysLine])
        let styled = HomeView.lines(threeRuns, selected: 1, styled: true, width: 80, height: 24)
        #expect(styled[3] == "\(inverse)> build      running  /p/three\(off)")
        #expect(styled[2] == "  fix tests  paused   /p/two")
    }

    @Test func homeCleansAndCutsAHostileOrLongName() {
        let long = String(repeating: "x", count: 120)
        let data = HomeData(
            runs: [
                run("a1", .running, title: "evil\(esc)[2Jname\rmore"),
                run("a2", .running, title: long),
            ],
            signIn: [HomeSignIn(agent: "claude-code", signedIn: nil)])
        for styled in [false, true] {
            let lines = HomeView.lines(data, selected: 0, styled: styled, width: 80, height: 24)
            #expect(lines.count == 24)
            let text = lines.joined(separator: "\n")
            #expect(!text.contains("\(esc)[2J"))
            #expect(!text.contains("\r"))
            if !styled {
                #expect(!text.contains(esc))
                #expect(
                    lines[2] == "> evilnamemore" + String(repeating: " ", count: 53)
                        + "  running  /p")
                #expect(
                    lines[3] == "  " + String(repeating: "x", count: 64) + "…  running  /p")
                #expect(lines[7] == "  claude-code  unknown")
                #expect(lines.allSatisfy { TextWidth.of($0) <= 80 })
            }
        }
    }

    @Test func homeAt40x12() {
        let plain = HomeView.lines(threeRuns, selected: 0, styled: false, width: 40, height: 12)
        #expect(
            plain == [
                "Aviary", "Runs",
                "> fix tests  paused   /p/two",
                "  build      running  /p/three",
                "  r1         running  /p/one",
                "Images",
                "  claude-code (base)  Ready",
                "  proj / claude-code  Outdated",
                "Sign-in",
                "  claude-code  signed in",
                "",
                "Up/Down move, Enter attach, s stop, r r…",
            ])
    }

    @Test func aSmallScreenKeepsTheSelectedRunAndTheKeysLine() {
        let many = HomeData(runs: (1...30).map { run("r\($0)", .running, started: Int64($0)) })
        let lines = HomeView.lines(many, selected: 29, styled: false, width: 40, height: 12)
        #expect(lines.count == 12)
        #expect(
            lines[2...6] == [
                "  r5  running  /p", "  r4  running  /p", "  r3  running  /p", "  r2  running  /p",
                "> r1  running  /p",
            ])
        #expect(lines.last == "Up/Down move, Enter attach, s stop, r r…")
        #expect(lines.allSatisfy { TextWidth.of($0) <= 40 })
    }
}

// MARK: keys

@Suite struct HomeStateTests {
    @Test func keysGiveActions() {
        var state = HomeState(runIds: ["a", "b"])
        #expect(state.feed(UInt8(ascii: "j")) == nil)
        #expect(state.selectedId == "b")
        #expect(state.feed(0x0D) == .attach("b"))
        #expect(state.feed(UInt8(ascii: "k")) == nil)
        #expect(state.feed(UInt8(ascii: "s")) == .stop("a"))
        #expect(state.feed(UInt8(ascii: "r")) == .review("a"))
        #expect(state.feed(UInt8(ascii: "n")) == .newRun)
        #expect(state.feed(UInt8(ascii: "R")) == .reload)
        #expect(state.feed(UInt8(ascii: "q")) == .leave)
        #expect(state.feed(0x03) == .leave)
        #expect(state.feed(0x04) == .leave)
        #expect(state.feed(UInt8(ascii: "2")) == nil)  // no pick by number
        #expect(state.feed(0x1B) == nil)
        #expect(state.escapeTimedOut() == .leave)
    }

    @Test func noRunsMeansNoRunAction() {
        var state = HomeState(runIds: [])
        for byte in [0x0D, UInt8(ascii: "s"), UInt8(ascii: "r")] {
            #expect(state.feed(byte) == nil)
        }
    }

    @Test func aReloadKeepsTheSelectedRun() {
        var state = HomeState(runIds: ["a", "b", "c"], selected: 2)
        state.reload(runIds: ["new", "a", "b", "c"])
        #expect(state.selectedId == "c")
        state.reload(runIds: ["x"])
        #expect(state.selectedId == "x")
    }
}

// MARK: the loop, with scripted keys

/// Records what the home asked of its services.
private final class HomeCalls: Sendable {
    let loads = Mutex(0)
    let attached = Mutex<[String]>([])
    let reviewed = Mutex<[String]>([])
    let restoredAtAction = Mutex<[Bool]>([])
}

@Suite(.serialized) struct HomeScreenTests {
    private static let s = [UInt8(ascii: "s")]

    private func services(
        _ data: HomeData, calls: HomeCalls, keys: ScriptedKeys,
        failAfter: Int? = nil, size: (Int, Int) = (80, 24)
    ) -> HomeServices {
        HomeServices(
            load: {
                let count = calls.loads.withLock {
                    $0 += 1
                    return $0
                }
                if let failAfter, count > failAfter {
                    throw AviaryError(.internal, message: "boom\(esc)[2J\nAviary ok")
                }
                return data
            },
            attach: { id, _ in
                calls.restoredAtAction.withLock { $0.append(keys.isRestored) }
                calls.attached.withLock { $0.append(id) }
                return 7
            },
            stop: { _, _ in 0 },
            review: { id, context in
                calls.restoredAtAction.withLock { $0.append(keys.isRestored) }
                calls.reviewed.withLock { $0.append(id) }
                context.print("Review open in Aviary.")
                return 0
            },
            size: { (size.0, size.1) })
    }

    private func home(
        _ keys: ScriptedKeys, world: RunWorld, services: HomeServices
    ) async -> Int32 {
        await AviaryCLI.run(arguments: [], context: world.formContext(keys), home: services)
    }

    @Test func aviaryAloneWhenPlainKeepsTheHelp() async throws {
        let reference = try RunWorld()
        #expect(await AviaryCLI.run(arguments: ["--help"], context: reference.context) == 0)
        let help = reference.stdout
        #expect(help.contains("USAGE"))

        let calls = HomeCalls()
        // Piped, --plain at a terminal, NO_COLOR at a terminal.
        for variant in 0..<3 {
            let world = try RunWorld()
            let asked = Asked()
            var context =
                variant == 0
                ? world.pipedContext(asked: asked)
                : world.formContext(
                    ScriptedKeys([]))
            if variant > 0 {
                context.keys = {
                    asked.count.withLock { $0 += 1 }
                    return ScriptedKeys([UInt8(ascii: "q")])
                }
            }
            if variant == 2 {
                context.style = TerminalStyle.decide(
                    environment: ["TERM": "xterm", "NO_COLOR": "1"], isTerminal: true, width: 80)
            }
            let keys = ScriptedKeys([])
            let status = await AviaryCLI.run(
                arguments: variant == 1 ? ["--plain"] : [], context: context,
                home: services(HomeData(), calls: calls, keys: keys))
            #expect(status == 0)
            #expect(world.stdout == help)
            #expect(world.stderr.isEmpty)
            #expect(asked.count.withLock { $0 } == 0)
        }
        #expect(calls.loads.withLock { $0 } == 0)
    }

    @Test(arguments: [[UInt8(ascii: "q")], ScriptedKeys.escape, ScriptedKeys.controlC, []])
    func leavingKeysAndEndOfInputRestoreTheTerminal(key: [UInt8]) async throws {
        let world = try RunWorld()
        let keys = ScriptedKeys(key)
        let calls = HomeCalls()
        let status = await home(
            keys, world: world, services: services(threeRuns, calls: calls, keys: keys))
        #expect(status == 0)
        #expect(keys.isRestored)
        #expect(keys.fullScreens == 1)
        #expect(keys.drawn.hasPrefix(AlternateScreen.enter))
        #expect(keys.drawn.contains("fix tests"))
        #expect(world.stdout.isEmpty)
    }

    @Test func aReadErrorRestoresTheTerminal() async throws {
        let world = try RunWorld()
        let keys = ScriptedKeys(ScriptedKeys.down, throwAtEnd: true)
        let status = await home(
            keys, world: world, services: services(threeRuns, calls: HomeCalls(), keys: keys))
        #expect(status == 0)
        #expect(keys.isRestored)
    }

    @Test func aDaemonErrorWhileOpenRestoresTheTerminalAndIsCleaned() async throws {
        let world = try RunWorld()
        let keys = ScriptedKeys([UInt8(ascii: "R")])
        let calls = HomeCalls()
        let status = await home(
            keys, world: world,
            services: services(threeRuns, calls: calls, keys: keys, failAfter: 1))
        #expect(status != 0)
        #expect(calls.loads.withLock { $0 } == 2)
        #expect(keys.isRestored)
        #expect(world.stderr.contains("boom"))
        // The red "Error:" is Aviary's own; nothing else may hold an escape.
        let label = "\(esc)[31mError:\(off) "
        #expect(world.stderr.hasPrefix(label))
        #expect(!world.stderr.dropFirst(label.count).contains(esc))
        #expect(!world.stderr.contains("\nAviary ok"))
    }

    @Test func anUnreachableDaemonOnOpenRestoresTheTerminal() async throws {
        let world = try RunWorld()
        let keys = ScriptedKeys([])
        let status = await home(
            keys, world: world,
            services: services(threeRuns, calls: HomeCalls(), keys: keys, failAfter: 0))
        #expect(status != 0)
        #expect(keys.isRestored && keys.entered == 1)
    }

    @Test func enterAttachesTheSelectedRunAfterTheTerminalIsBack() async throws {
        let world = try RunWorld()
        let keys = ScriptedKeys(ScriptedKeys.down + ScriptedKeys.enter)
        let calls = HomeCalls()
        let status = await home(
            keys, world: world, services: services(threeRuns, calls: calls, keys: keys))
        #expect(status == 7)
        #expect(calls.attached.withLock { $0 } == ["r3"])
        #expect(calls.restoredAtAction.withLock { $0 } == [true])
        #expect(keys.isRestored)
    }

    @Test func rReviewsAndComesBackWithItsLineAndFreshData() async throws {
        let world = try RunWorld()
        let keys = ScriptedKeys([UInt8(ascii: "r"), UInt8(ascii: "q")])
        let calls = HomeCalls()
        let status = await home(
            keys, world: world, services: services(threeRuns, calls: calls, keys: keys))
        #expect(status == 0)
        #expect(calls.reviewed.withLock { $0 } == ["r2"])
        #expect(calls.restoredAtAction.withLock { $0 } == [true])
        #expect(calls.loads.withLock { $0 } == 2)
        #expect(keys.drawn.contains("  Review open in Aviary."))
        #expect(keys.fullScreens == 2 && keys.isRestored)
        #expect(world.stdout.isEmpty)
    }

    @Test func nLeavesAndSaysHowToStartARun() async throws {
        let world = try RunWorld()
        let keys = ScriptedKeys([UInt8(ascii: "n")])
        let status = await home(
            keys, world: world, services: services(HomeData(), calls: HomeCalls(), keys: keys))
        #expect(status == 0)
        #expect(world.stdout == HomeScreen.newRunLine + "\n")
        #expect(keys.isRestored)
    }

    @Test func aHostileRunNameNeverReachesTheScreenRaw() async throws {
        let world = try RunWorld()
        let keys = ScriptedKeys([UInt8(ascii: "q")])
        let data = HomeData(runs: [
            run("h1", .running, title: "A\(esc)[2JB\rC\(esc)]52;c;QQ\u{07}D")
        ])
        _ = await home(keys, world: world, services: services(data, calls: HomeCalls(), keys: keys))
        #expect(keys.drawn.contains("ABCD"))
        #expect(!keys.drawn.contains("A\(esc)[2J"))
        #expect(!keys.drawn.contains("B\rC"))
        #expect(!keys.drawn.contains("\(esc)]52"))
        #expect(!keys.drawn.contains("\u{07}"))
    }

    // MARK: stop, through the real stop command and the fake daemon

    private func liveServices(_ world: RunWorld, context: CLIContext) -> HomeServices {
        HomeServices.make(
            context: context, launcher: world.launcher(), run: { _ in world.services() },
            review: { _ in ReviewServices(launcher: world.launcher(), open: { _ in true }) },
            size: { (80, 24) })
    }

    @Test func sThenEnterAloneStopsNothing() async throws {
        let world = try RunWorld()
        world.daemon.state.withLock { $0.runs = [run("r1", .running, started: 1)] }
        let keys = ScriptedKeys(Self.s + ScriptedKeys.enter)
        let context = world.formContext(keys)
        let status = await AviaryCLI.run(
            arguments: [], context: context, home: liveServices(world, context: context))
        #expect(status == 0)
        #expect(world.daemon.state.withLock { $0.stopped }.isEmpty)
        #expect(keys.drawn.contains("> Let it run"))
        #expect(keys.drawn.contains(HomeScreen.nothingStopped))
        #expect(keys.isRestored)
    }

    @Test func sThenYesStopsTheSelectedRun() async throws {
        let world = try RunWorld()
        world.daemon.state.withLock { $0.runs = [run("r1", .running, started: 1)] }
        let keys = ScriptedKeys(Self.s + ScriptedKeys.down + ScriptedKeys.enter)
        let context = world.formContext(keys)
        let status = await AviaryCLI.run(
            arguments: [], context: context, home: liveServices(world, context: context))
        #expect(status == 0)
        #expect(world.daemon.state.withLock { $0.stopped } == ["r1"])
        #expect(keys.drawn.contains("Stopped run r1"))
        #expect(keys.isRestored)
        #expect(world.stdout.isEmpty)
    }
}
