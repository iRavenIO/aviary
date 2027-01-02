import AppKit
import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI
import Testing

/// The Runs page of the iRaven design: the list, the head of a run, its tabs, the
/// Terminal tab and the shells, in real windows at every width. The pictures go to
/// `.build/render/t6-*`; looks are judged by a person.
@MainActor @Suite(.serialized) struct DesignRunsRenderTests {
    private static let widths: [CGFloat] = [900, 1024, 1280, 1600]
    private static let longTitle =
        "Move the checkout and the receipt printer to the new price rules and repair the tests"
    private static let output = """
        \u{25CF} Edit src/pay.py
          -     return sum(round(i.price, 2) for i in items)
          +     exact = sum(i.price for i in items)
          +     return round(exact, 2)

        \u{25CF} Bash(pytest tests/test_pay.py)
          14 passed in 0.62s

          Fixed. The total is now rounded once.
        """

    private static func picture(_ window: NSWindow, _ name: String, _ scheme: ColorScheme) throws {
        let view = try #require(window.contentView)
        let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        let png = try #require(rep.representation(using: .png, properties: [:]))
        #expect(png.count > 1000)
        let folder = ShellRenderTests.renderDirectory
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try png.write(
            to: folder.appendingPathComponent(
                "t6-\(name)-\(scheme == .dark ? "dark" : "light").png"))
    }

    private func draw(
        _ view: some View, _ name: String, _ scheme: ColorScheme, width: CGFloat,
        height: CGFloat = 700
    ) async throws {
        let window = DesignFrameRenderTests.window(
            view.background(Color.av.bgWindow), size: CGSize(width: width, height: height),
            scheme: scheme)
        try await DesignFrameRenderTests.settle(window, milliseconds: 500)
        try Self.picture(window, name, scheme)
        window.contentView = nil
    }

    private static func runs(long: Bool) -> [RunSummary] {
        var runs = ModelFixture.sampleRuns
        runs[0].title = long ? longTitle : "Fix the checkout total"
        runs[0].keepRunning = true
        runs[1].title = long ? longTitle : "Release notes"
        runs[1].diskBytes = 12_000_000
        runs[1].pinned = true
        return runs
    }

    private static func shells(_ runId: String, count: Int) -> RunShells {
        let shells = RunShells(client: RunShellRenderTests.NoShells())
        shells.setPreview(
            runId: runId,
            shells: (1...count).map {
                (name: "server \($0)", state: $0 == 2 ? .ended : .open, text: "aviary:/work$ ls\n")
            })
        return shells
    }

    /// The page in the place that a window of `width` gives it.
    private func page(
        _ model: AppModel, windowWidth width: CGFloat, shells: RunShells? = nil,
        preview: String = DesignRunsRenderTests.output
    ) -> (view: RunsPage, width: CGFloat) {
        let columns = AppNavigation().columns(windowWidth: width)
        let page = RunsPage(
            model: model, now: { ModelFixture.now }, runListShown: .constant(columns.runList),
            rightPanelShown: .constant(columns.rightPanel == .column),
            traceBuilder: { run in
                RunTracePage(
                    run: run, now: ModelFixture.now, showsPanel: false, timeline: nil, network: nil,
                    feed: nil, tab: .constant(.terminal), changesToReview: 12,
                    terminalPreview: preview, onResume: {}, onDelete: {}, shells: shells)
            })
        return (page, width - columns.sidebar.width)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func everyWidth(scheme: ColorScheme) async throws {
        for width in Self.widths {
            for long in [false, true] {
                let model = try await ModelFixture.model(runs: Self.runs(long: long))
                model.selectedRunID = model.runs[long ? 0 : 1].id
                let shells = long ? Self.shells(model.runs[0].id, count: 8) : nil
                let (view, place) = page(model, windowWidth: width, shells: shells)
                try await draw(
                    view, "runs-\(Int(width))\(long ? "-long" : "")", scheme, width: place)
            }
        }
    }

    /// The tab bar takes the width it has: all tabs stand in it or in its menu, never in a scroll.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func tabsInEveryPlace(scheme: ColorScheme) async throws {
        for width in [320.0, 450, 620, 980] as [CGFloat] {
            let run = ModelFixture.sampleRuns[0]
            let trace = RunTracePage(
                run: run, now: ModelFixture.now, showsPanel: false, timeline: nil, network: nil,
                feed: nil, tab: .constant(.terminal), changesToReview: 12,
                terminalPreview: Self.output, shells: Self.shells(run.id, count: 3))
            try await draw(
                trace.padding(Tokens.Spacing.l), "tabs-\(Int(width))", scheme, width: width,
                height: 480)
        }
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func withoutARun(scheme: ColorScheme) async throws {
        let first = try await ModelFixture.model()
        let away = try await ModelFixture.model(service: .unreachable)
        let hidden = try await ModelFixture.model(runs: Self.runs(long: false))
        hidden.searchText = "invoice"
        #expect(hidden.visibleRuns.isEmpty)
        for (name, model) in [("first-use", first), ("offline", away), ("not-found", hidden)] {
            if name == "not-found" { model.selectedRunID = nil }
            let (view, place) = page(model, windowWidth: 900)
            try await draw(view, name, scheme, width: place, height: 520)
        }
    }

    /// The bar of the Terminal tab and the notices, in a narrow place.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func terminalStates(scheme: ColorScheme) async throws {
        var refused = ModelFixture.sampleRuns[1]
        refused.resumeRefusal = "Its image was deleted."
        var starting = ModelFixture.sampleRuns[0]
        starting.state = .starting
        var standby = starting
        standby.state = .paused
        let states = VStack(spacing: Tokens.Spacing.s) {
            ForEach([starting, standby, ModelFixture.sampleRuns[2], refused], id: \.state) { run in
                RunTerminalTab(run: run, client: nil, preview: "$", onResume: {}, onDelete: {})
            }
            RunTerminalTab(run: ModelFixture.sampleRuns[0], client: nil)
                .frame(height: 260)
            StuckRunNoticeLine(
                text: "The agent's requests to collect.example.net are blocked. "
                    + "It keeps retrying and cannot go on. Stop the run and start a new one.",
                onOpen: {})
        }
        .padding(Tokens.Spacing.l)
        try await draw(states, "terminal-states", scheme, width: 460, height: 960)
    }

    /// The parts of the list: the section names, a row in every state and the opened row.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func rows(scheme: ColorScheme) async throws {
        let runs = Self.runs(long: true)
        let parts = VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
            RunCompactRow(
                run: runs[0], now: ModelFixture.now, selected: true,
                chainCount: 3)
            RunDisclosure(
                run: runs[0], duration: "12 min 34 s",
                chip: RunChangeChip(status: .pending, toReview: 12, applied: 0), onReview: {},
                onStop: {}, onPin: {}, onRename: {})
            RunCompactRow(run: runs[1], now: ModelFixture.now, selected: false)
            RunCompactRow(run: runs[2], now: ModelFixture.now, selected: false)
            RunCompactRow(
                run: runs[2], now: ModelFixture.now, selected: false,
                draft: .constant("A new name"))
            LoadingStateView(sentence: RunsPage.loadingSentence, shape: .rows(2))
        }
        .padding(Tokens.Spacing.m)
        try await draw(parts, "rows", scheme, width: 244, height: 900)
    }

    // MARK: What the page decides

    /// Option-Command-L closes and opens the list, and the choice stays through every width.
    @Test func theRunListAnswersItsKey() async throws {
        let model = try await ModelFixture.model(runs: Self.runs(long: false))
        let navigation = AppNavigation()
        let window = DesignFrameRenderTests.window(
            RootView(model: model, navigation: navigation), size: CGSize(width: 1280, height: 700),
            scheme: .light)
        try await DesignFrameRenderTests.settle(window)
        for shown in [false, true] {
            let key = try #require(
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [.command, .option],
                    timestamp: 0, windowNumber: window.windowNumber, context: nil,
                    characters: "l", charactersIgnoringModifiers: "l", isARepeat: false,
                    keyCode: 37))
            #expect(window.performKeyEquivalent(with: key))
            try await DesignFrameRenderTests.settle(window, milliseconds: 400)
            #expect(navigation.runListShown == shown)
            for width in Self.widths {
                #expect(navigation.columns(windowWidth: width).runList == shown)
            }
        }
        window.contentView = nil
    }

    /// The chosen shell keeps its tab when only some have room.
    @Test func theChosenShellAlwaysHasATab() {
        let list = Self.shells("r", count: 5).shells(of: "r")
        #expect(RunShellPanel.shown(list, room: 5, keeps: list[4].id) == list)
        #expect(RunShellPanel.shown(list, room: 2, keeps: list[4].id) == [list[0], list[4]])
        #expect(RunShellPanel.shown(list, room: 1, keeps: list[3].id) == [list[3]])
        #expect(RunShellPanel.shown(list, room: 2, keeps: list[1].id) == [list[0], list[1]])
        #expect(RunShellPanel.shown([], room: 0, keeps: nil).isEmpty)
    }

    /// No kind of an entry has the colour of a run's state (change 4). An agent has none: its name
    /// says who it is.
    @Test func noKindHasTheColourOfAState() {
        #expect(!Tokens.allColors.contains { $0.name.hasPrefix("agent") })
        for kind in Tokens.kindColors {
            for state in Tokens.stateColors {
                #expect(kind.darkColor != state.darkColor)
                #expect(kind.lightColor != state.lightColor)
            }
        }
    }

    /// The chart of the context draws the three largest parts and one "Other".
    @Test func theContextChartHasFourColoursAtMost() {
        let timeline = ContextTimeline(
            series: ContextSeries(events: ContextTimelineRenderTests.events))
        let drawn = ContextChartBands(timeline)
        #expect(timeline.bands.count > 4)
        #expect(drawn.bands.map(\.part) == [.first, .second, .third, .rest])
        #expect(drawn.bands.last?.label == MeterParts.otherName)
        // Nothing is lost: the bands of a request still add up to its tokens.
        for point in timeline.points {
            let sum = drawn.rows.filter { $0.x == Double(point.ordinal) }.reduce(0) {
                $0 + $1.tokens
            }
            #expect(sum == Double(point.tokens))
        }
        #expect(ContextChartBands(ContextTimeline(series: ContextSeries(events: []))).bands.isEmpty)
    }

    /// Whether the run list is open is kept, and read back by the next start.
    @Test func theRunListStaysAsItWasLeft() throws {
        let defaults = MemoryDefaults()
        let first = AppNavigation(defaults: defaults)
        #expect(first.runListShown)
        first.showRunList(false)
        #expect(!AppNavigation(defaults: defaults).runListShown)
        first.showRunList(true)
        #expect(AppNavigation(defaults: defaults).runListShown)
        // Without a place to keep it the choice is this window's alone.
        #expect(AppNavigation().runListShown)
    }

    private struct Terminals: TerminalClient {
        /// Nil waits for ever, as a service that does not answer.
        let refusal: String?

        func attachTerminal(runId: String) async throws -> TerminalLink {
            guard let refusal else {
                try await Task.sleep(for: .seconds(3600))
                throw CancellationError()
            }
            throw AviaryError(.invalidState, message: refusal)
        }
        func stopRun(_ runId: String) async throws -> RunSummary { throw CancellationError() }
        func pauseRun(runId: String) async throws {}
    }

    /// A terminal that connects and one that cannot be reached: the words stand once, in the
    /// middle of the dark ground, with no caret and with the shell button in the foot line.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func aTerminalWithoutItsRun(scheme: ColorScheme) async throws {
        let run = Self.runs(long: false)[0]
        let shells = Self.shells(run.id, count: 1)
        if shells.isShown(run.id) { shells.toggle(runId: run.id, state: run.state) }
        let refusal = "The run \(run.id) is not Running. Only a Running run can be attached."
        for (name, words) in [("connecting", nil), ("unreachable", refusal)] {
            try await draw(
                RunTerminalTab(run: run, client: Terminals(refusal: words), shells: shells)
                    .padding(Tokens.Spacing.m),
                "terminal-\(name)", scheme, width: 494, height: 580)
        }
        try await draw(
            TerminalUnreachable(words: refusal, runId: run.id, showsDetails: true) {}
                .terminalGround(),
            "terminal-details", scheme, width: 470, height: 420)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func aQueuedRunLeadsToTheBuildOfItsImage(scheme: ColorScheme) async throws {
        var run = Self.runs(long: false)[0]
        run.state = .queued
        func text(_ building: Bool) -> String {
            TerminalStatus.of(run, phase: .idle, available: true, building: building).text
        }
        #expect(
            text(true)
                == "The Linux image is being built. The first time this takes several minutes.")
        #expect(text(false) == "The run waits for its turn.")
        var starting = run
        starting.state = .starting
        #expect(
            TerminalStatus.of(starting, phase: .idle, available: true, building: true).text
                == "The machine is starting.")
        try await draw(
            RunTerminalTab(run: run, client: Terminals(refusal: nil))
                .environment(\.showBuild) {}
                .padding(Tokens.Spacing.m),
            "terminal-image-build", scheme, width: 494, height: 420)
    }

    @Test func theTerminalBarSaysWhatTheRunDoes() {
        let live = ModelFixture.sampleRuns[0]
        let ended = ModelFixture.sampleRuns[2]
        func text(
            _ run: RunSummary, _ phase: RunTerminalModel.Phase = .attached, problem: String? = nil
        ) -> String {
            TerminalStatus.of(run, phase: phase, available: true, problem: problem).text
        }
        #expect(text(live) == "The run is live. Type to talk to the agent.")
        // The middle of the terminal says that it connects, or why it cannot; the bar only once.
        #expect(text(live, .connecting) == "The run is live.")
        #expect(text(live, .failed("No answer.")) == "The terminal is not connected.")
        #expect(
            TerminalUnreachable.details("No answer.", runId: live.id)
                == "No answer.\nRun \(live.id)")
        let named = "The run \(live.id) is not Running."
        #expect(TerminalUnreachable.details(named, runId: live.id) == named)
        #expect(text(live, .ended(nil)) == "The terminal closed.")
        #expect(text(live, problem: "Not stopped.") == "Not stopped.")
        // What failed while the run was live does not hide that it has ended.
        #expect(text(ended, .failed("No answer.")) == "The run has ended. Resume it to go on.")
        for (reason, words) in [
            (RunEndReason.stopped, "You stopped this run."),
            (.daemonStopped, "The background service stopped this run."),
            (.daemonRestarted, "The background service restarted."),
            (.gatewayStopped, "The network gateway of this run ended."),
            (.timeLimit, "The run reached its time limit."),
            (.modelCallLimit, "The run reached its limit of model calls."),
        ] {
            var run = ended
            run.endReason = reason
            run.startedAt = 1
            #expect(text(run, .ended("The run ended.")) == words + " Resume it to go on.")
            run.startedAt = nil
            #expect(
                text(run) == words
                    + " It ended before its machine started. Resume it to go on.")
        }
        var refused = ended
        refused.resumeRefusal = "Its image was deleted."
        #expect(
            text(refused) == "Cannot resume: Its image was deleted. Start a new run.")
        var standby = live
        standby.state = .paused
        #expect(text(standby) == "Paused. Type to wake it.")
        #expect(
            !TerminalStatus.of(live, phase: .idle, available: false).text.contains("live"))
    }
}
