import Testing

@testable import AviaryDesignSystem

@Suite struct RunRowTextTests {
    @Test func titleIsProjectSeparatorAgentFromOneConstant() {
        #expect(RunTitle.separator == "\u{00B7}")
        #expect(
            RunTitle.title(agent: "Claude Code", project: "dutch-learning")
                == "dutch-learning \(RunTitle.separator) Claude Code")
        #expect(!RunTitle.separator.contains("\u{2014}"))
    }

    @Test func subtitleFormats() {
        #expect(RunRowText.subtitle(state: .running, elapsed: 754) == "Running · 12 min")
        #expect(RunRowText.subtitle(state: .completed, endedAgo: 2280) == "Completed · 38 min ago")
        #expect(RunRowText.subtitle(state: .failed, endedAgo: 7300) == "Failed · 2 h ago")
        #expect(
            RunRowText.subtitle(state: .queued, queueReason: .memory, elapsed: 5)
                == "Queued · memory")
        #expect(RunRowText.subtitle(state: .starting) == "Starting")
        #expect(RunRowText.subtitle(state: .paused, elapsed: 3900) == "Paused · 1 h 05 min")
    }

    @Test func durationsAndAges() {
        #expect(RunRowText.duration(45) == "45 s")
        #expect(RunRowText.duration(60) == "1 min 0 s")
        #expect(RunRowText.duration(754) == "12 min 34 s")
        #expect(RunRowText.duration(3900) == "1 h 05 min")
        #expect(RunRowText.brief(754) == "12 min")
        #expect(RunRowText.age(10) == "just now")
        #expect(RunRowText.age(7300) == "2 h ago")
        #expect(RunRowText.age(263_000) == "3 days ago")
        #expect(RunRowText.age(90000) == "1 day ago")
    }

    @Test func postureIconsOnlyForRelaxedSegments() {
        #expect(
            RunRowText.postureIcons(filesDirect: false, networkOpen: false, guestRoot: false)
                .isEmpty)
        #expect(
            RunRowText.postureIcons(filesDirect: true, networkOpen: true, guestRoot: true)
                .map(\.symbol) == ["pencil.line", "network", "person.badge.key"])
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
        #expect(model.title == "dutch-learning \(RunTitle.separator) Claude Code")
        #expect(model.subtitle == "Running · 12 min")
        #expect(model.spoken.contains("Change status: 12 to review"))
        #expect(RunRowModel.fixtures[2].icons.count == 3)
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

@Suite struct RunRowLegacyTests {
    private func model(legacy: Bool) -> RunRowModel {
        RunRowModel(
            id: "r", agentName: "claude-code", projectName: "p",
            state: .completed, endedAgo: 60, legacy: legacy)
    }

    @Test func aLegacyRunSaysSoWhenSpokenAndAChainedOneDoesNot() {
        #expect(model(legacy: true).spoken.contains("Old log"))
        #expect(!model(legacy: false).spoken.contains("Old log"))
        #expect(
            model(legacy: false).spoken
                == RunRowText.spoken(
                    title: model(legacy: false).title, subtitle: model(legacy: false).subtitle,
                    change: model(legacy: false).changeText, icons: model(legacy: false).icons))
    }
}
