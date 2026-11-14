import Testing

@testable import AviaryDesignSystem

@Suite struct RunRowTextTests {
    @Test func titleIsAgentSeparatorProjectFromOneConstant() {
        #expect(RunTitle.separator == "\u{00B7}")
        #expect(
            RunTitle.title(agent: "Claude Code", project: "dutch-learning")
                == "Claude Code \(RunTitle.separator) dutch-learning")
        #expect(!RunTitle.separator.contains("\u{2014}"))
    }

    @Test func subtitleFormats() {
        #expect(RunRowText.subtitle(state: .running, elapsed: 754) == "Running · 12m 34s")
        #expect(RunRowText.subtitle(state: .completed, endedAgo: 2280) == "Completed · 38m ago")
        #expect(RunRowText.subtitle(state: .failed, endedAgo: 7300) == "Failed · 2h ago")
        #expect(
            RunRowText.subtitle(state: .queued, queueReason: .memory, elapsed: 5)
                == "Queued · memory")
        #expect(RunRowText.subtitle(state: .starting) == "Starting")
        #expect(RunRowText.subtitle(state: .paused, elapsed: 3900) == "Paused · 1h 05m")
    }

    @Test func durationsAndAges() {
        #expect(RunRowText.duration(45) == "45s")
        #expect(RunRowText.duration(60) == "1m 00s")
        #expect(RunRowText.age(10) == "just now")
        #expect(RunRowText.age(90000) == "1d ago")
        #expect(RunRowText.shortElapsed(754) == "12m")
        #expect(RunRowText.shortElapsed(3600) == "1h")
        #expect(RunRowText.shortElapsed(5400) == "1h 30m")
    }

    @Test func postureIconsOnlyForRelaxedSegments() {
        #expect(
            RunRowText.postureIcons(filesDirect: false, networkOpen: false, guestRoot: false)
                .isEmpty)
        #expect(
            RunRowText.postureIcons(filesDirect: true, networkOpen: true, guestRoot: true)
                .map(\.symbol) == ["pencil.line", "globe", "person.badge.key"])
        #expect(
            RunRowText.postureIcons(filesDirect: false, networkOpen: true, guestRoot: false)
                == [.networkOpen])
        for icon in RelaxedPostureIcon.allCases {
            #expect(!icon.tooltip.isEmpty && !icon.spoken.isEmpty)
        }
        #expect(
            RelaxedPostureIcon.filesDirect.spoken
                == "Files: direct, the agent writes your folder")
    }

    @Test func menuEntriesFollowRunStateAndWorkspace() {
        #expect(
            RunRowText.menu(state: .running, isolatedWorkspace: true)
                == [.open, .reviewChanges, .stop, .attach, .copyRunID])
        #expect(
            RunRowText.menu(state: .completed, isolatedWorkspace: false)
                == [.open, .copyRunID, .delete])
    }

    @Test func rowModelWordsComeFromTheSpec() {
        let model = RunRowModel.fixtures[0]
        #expect(model.title == "Claude Code \(RunTitle.separator) dutch-learning")
        #expect(model.subtitle == "Running · 12m 34s")
        #expect(model.spoken.contains("Change status: 12 to review"))
        #expect(RunRowModel.fixtures[2].icons.count == 3)
    }

    @Test func sidebarTexts() {
        #expect(RunRowText.sidebarTrailing(state: .running, elapsed: 754, endedAgo: nil) == "12m")
        #expect(
            RunRowText.sidebarTrailing(state: .completed, elapsed: nil, endedAgo: 2280)
                == "38m ago")
        #expect(RunRowText.recentSymbol(.completed) == "checkmark")
        #expect(RunRowText.recentSymbol(.failed) == "xmark")
        #expect(RunRowText.recentSymbol(.interrupted) == "stop.circle")
    }

    @Test func swimlaneLayout() {
        let tool = SwimlaneItem.type(named: "TOOL")
        #expect(SwimlaneLayout.lanes(for: tool) == [.tools])
        #expect(SwimlaneLayout.lanes(for: SwimlaneItem.type(named: "GAP")).count == 3)
        #expect(SwimlaneLayout.lanes(for: SwimlaneItem.type(named: "NET")).isEmpty)
        // A point event is at least 4 pt wide and stays inside the lane.
        let mark = SwimlaneLayout.frame(start: 600, end: 600, duration: 600, width: 300)
        #expect(mark.width == 4 && mark.x == 296)
        let span = SwimlaneLayout.frame(start: 60, end: 120, duration: 600, width: 300)
        #expect(span.x == 30 && span.width == 30)
        #expect(SwimlaneLayout.frame(start: 0, end: 1, duration: 0, width: 300).width == 0)
        let items = SwimlaneItem.fixtures
        #expect(SwimlaneLayout.items(in: .model, of: items).count == 3)
        #expect(SwimlaneLayout.bands(of: items).count == 1)
        #expect(SwimlaneLayout.spoken(items, duration: 600).contains("1 monitoring gap"))
    }
}
