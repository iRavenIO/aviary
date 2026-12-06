import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

/// Task G-2 of the premium plan: a model shows by its short name everywhere.
@Suite struct ModelNameTests {
    @Test(arguments: [
        ("claude-haiku-4-5-20251001", "Haiku 4.5"),
        ("claude-haiku-4-5", "Haiku 4.5"),
        ("claude-sonnet-4-6", "Sonnet 4.6"),
        ("claude-opus-4-7", "Opus 4.7"),
        ("claude-opus-4-1-20250805", "Opus 4.1"),
        ("claude-opus-4-20250514", "Opus 4"),
        ("claude-opus-5-5", "Opus 5.5"),
        ("claude-mythos-5-2", "Mythos 5.2"),
        ("claude-opus-4-6[1m]", "Opus 4.6 1M"),
        ("claude-3-5-sonnet-20241022", "Sonnet 3.5"),
        ("claude-3-7-sonnet-latest", "Sonnet 3.7"),
        ("claude-3-opus-20240229", "Opus 3"),
        ("opus", "Opus"),
        ("sonnet[1m]", "Sonnet 1M"),
        ("haiku", "Haiku"),
        ("default", "Default"),
        // Unknown shapes show as they are.
        ("gpt-x", "gpt-x"),
        ("my-model", "my-model"),
        ("claude-opus", "claude-opus"),
        ("claude-opus-4-x", "claude-opus-4-x"),
        ("Opus", "Opus"),
        ("claude-opus-4-6[a-b]", "claude-opus-4-6[a-b]"),
        ("", ""),
    ])
    func shortNames(id: String, expected: String) {
        #expect(ModelName.short(id) == expected)
    }

    @Test func anUnknownLongIdIsCutInTheMiddle() {
        let id = "vendor-model-" + String(repeating: "x", count: 60) + "-tail"
        let short = ModelName.short(id)
        #expect(short.count == ModelName.unknownLimit)
        #expect(short.hasPrefix("vendor-model-"))
        #expect(short.hasSuffix("-tail"))
        #expect(short.contains("\u{2026}"))
    }

    @Test func aControlCharacterIsShownSafely() {
        #expect(ModelName.short("a\u{202E}b") == "a<U+202E>b")
    }

    @Test(arguments: [
        ("claude-haiku-4-5-20251001", true), ("claude-3-5-sonnet-20241022", true),
        ("opus", false), ("my-model", false), ("sonnet[1m]", false),
    ])
    func versions(id: String, expected: Bool) {
        #expect(ModelName.hasVersion(id) == expected)
    }

    /// Task G-4: the run's Settings tab offers the session panel's list, by the same titles.
    @MainActor @Test func theSettingsTabOffersThePanelsList() async {
        let entries = [
            AgentModelEntry(value: "claude-haiku-4-5-20251001", label: "Haiku"),
            AgentModelEntry(value: "opus", label: "Opus (latest)"),
            AgentModelEntry(value: "fable", label: ""),
        ]
        let panel = SessionSettingsText.modelOptions(entries: entries, current: nil)
        #expect(
            panel.map(\.title) == ["Default", "Haiku 4.5", "Opus (latest)", "Fable", "Other"])
        let model = RunSettingsModel(
            runId: "r1", projectPath: "/p",
            client: FakeRunSettingsClient(rows: [
                RunSettingRow(key: "run.agent.model", value: "opus", level: .agent, savable: true)
            ]), cpuRange: 1...2, memoryRange: 1...2)
        await model.load()
        let items = model.sections(choices: RunSettingChoices(models: entries))
            .flatMap(\.items)
        guard case .picker(let options, _)? = items.first(where: { $0.key == .agentModel })?.control
        else {
            Issue.record("no model picker")
            return
        }
        // Amendment C69: the tab offers Auto too, as the panel does for a listing agent.
        let withAuto = SessionSettingsText.modelOptions(
            entries: entries, current: nil, offersAuto: true)
        #expect(
            options.map(\.id)
                == withAuto.map(\.id).filter { $0 != SessionSettingsText.otherModelId })
        #expect(options.map(\.title) == withAuto.map(\.title).dropLast())
    }

    @Test func modelTokenLinesUseShortNamesAndKeepIdsWhenTheyMeet() {
        var use = SessionUse(events: [])
        use.modelTokens = [
            ModelTokens(model: "claude-opus-4-7", total: 10),
            ModelTokens(model: "claude-haiku-4-5-20251001", total: 5),
        ]
        #expect(use.modelTokenLines.map(\.key) == ["Opus 4.7", "Haiku 4.5"])
        use.modelTokens.append(ModelTokens(model: "claude-haiku-4-5", total: 1))
        #expect(
            use.modelTokenLines.map(\.key)
                == ["Opus 4.7", "claude-haiku-4-5-20251001", "claude-haiku-4-5"])
    }
}
