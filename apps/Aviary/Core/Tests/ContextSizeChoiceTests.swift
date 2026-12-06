import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

/// The three choices of the context size control (amendment C70) and the keys each writes.
@MainActor
@Suite struct ContextSizeChoiceTests {
    private let range = ProjectSettingLimits.contextSizeRange
    private typealias W = ContextSizeWrite

    private func rows(size: String? = nil, auto: String? = nil, sizeLimits: RunSettingLimits? = nil)
        -> [RunSettingRow]
    {
        [
            RunSettingRow(
                key: "run.context.size", value: size ?? "auto", level: .default, savable: true,
                projectValue: size, limits: sizeLimits),
            RunSettingRow(
                key: "auto.context", value: auto ?? "off", level: .default, savable: true,
                projectValue: auto),
        ]
    }

    private func model(_ client: FakeRunSettingsClient) -> RunSettingsModel {
        RunSettingsModel(runId: "r1", projectPath: "/Users/me/project", client: client)
    }

    // MARK: Pure mapping

    @Test func theSavedValuesGiveTheChoice() {
        typealias C = ContextSizeChoices
        #expect(C.selection(size: nil, autoContext: nil) == .agentDefault)
        #expect(C.selection(size: "auto", autoContext: "suggest") == .agentDefault)
        #expect(C.selection(size: "auto", autoContext: "apply") == .aviaryDecides)
        #expect(C.selection(size: nil, autoContext: "apply") == .aviaryDecides)
        #expect(C.selection(size: "400000", autoContext: "off") == .tokens(400_000))
        #expect(C.selection(size: "400000", autoContext: "apply") == .tokens(400_000))
    }

    @Test func agentDefaultWritesTheSizeAutoAndLeavesApply() {
        typealias C = ContextSizeChoices
        #expect(
            C.writes(for: .agentDefault, size: "400000", autoContext: "off", range: range)
                == [W(.contextSize, "auto")])
        #expect(
            C.writes(for: .agentDefault, size: "auto", autoContext: "apply", range: range)
                == [W(.autoContext, "suggest")])
        #expect(
            C.writes(for: .agentDefault, size: "auto", autoContext: "suggest", range: range)
                == [])
    }

    @Test func aviaryDecidesWritesApplyAndKeepsTheSizeAuto() {
        typealias C = ContextSizeChoices
        #expect(
            C.writes(for: .aviaryDecides, size: "auto", autoContext: "off", range: range)
                == [W(.autoContext, "apply")])
        #expect(
            C.writes(for: .aviaryDecides, size: nil, autoContext: nil, range: range)
                == [W(.autoContext, "apply")])
        #expect(
            C.writes(for: .aviaryDecides, size: "300000", autoContext: "suggest", range: range)
                == [W(.contextSize, "auto"), W(.autoContext, "apply")])
        #expect(
            C.writes(for: .aviaryDecides, size: "auto", autoContext: "apply", range: range) == [])
    }

    @Test func aNumberWritesTheSizeAndLeavesApply() {
        typealias C = ContextSizeChoices
        #expect(
            C.writes(for: .tokens(500_000), size: "auto", autoContext: "off", range: range)
                == [W(.contextSize, "500000")])
        #expect(
            C.writes(for: .tokens(500_000), size: "auto", autoContext: "apply", range: range)
                == [W(.contextSize, "500000"), W(.autoContext, "suggest")])
    }

    /// Negative: a number outside the range, or any choice for an agent with no size, writes
    /// nothing.
    @Test func aChoiceThatCannotBeSavedWritesNothing() {
        typealias C = ContextSizeChoices
        #expect(C.writes(for: .tokens(99_999), size: nil, autoContext: nil, range: range) == nil)
        #expect(
            C.writes(for: .tokens(1_000_001), size: nil, autoContext: nil, range: range) == nil)
        for choice: ContextSizeChoice in [.agentDefault, .aviaryDecides, .tokens(200_000)] {
            #expect(C.writes(for: choice, size: nil, autoContext: nil, range: nil) == nil)
        }
    }

    @Test func theTextsReadPlainly() {
        #expect(
            ContextSizeChoice.Kind.allCases.map(ContextSizeChoices.title) == [
                "Agent default", "Aviary decides (from the last run)", "A number of tokens",
            ])
        #expect(ContextSizeChoices.notAvailable == "Not available for this agent")
        #expect(ContextSizeChoices.help.hasPrefix("The size holds from the next start."))
    }

    // MARK: The model

    @Test func aviaryDecidesIsSavedAtTheProjectLevel() async {
        let client = FakeRunSettingsClient(rows: rows(size: "300000"))
        let model = model(client)
        await model.load()
        #expect(model.contextSizeChoice == .tokens(300_000))
        #expect(model.canLetAviaryDecideContextSize)
        await model.saveContextSizeChoice(.aviaryDecides)
        #expect(
            client.saves == [
                SetProjectSettingRequest(runId: "r1", key: "run.context.size", value: "auto"),
                SetProjectSettingRequest(runId: "r1", key: "auto.context", value: "apply"),
            ])
        #expect(model.contextSizeChoice == .aviaryDecides)
        await model.saveContextSizeChoice(.agentDefault)
        #expect(
            client.saves.last
                == SetProjectSettingRequest(runId: "r1", key: "auto.context", value: "suggest"))
        #expect(model.contextSizeChoice == .agentDefault)
    }

    /// Codex: the daemon offers no number for the size, so no choice is offered or saved.
    @Test func anAgentWithoutSizeKeysHasNoChoice() async {
        let noNumber = RunSettingLimits(choices: ["auto"])
        let client = FakeRunSettingsClient(rows: rows(sizeLimits: noNumber))
        let model = model(client)
        await model.load()
        #expect(model.contextSizeRange == nil)
        #expect(model.contextSizeChoice == nil)
        #expect(!model.canSaveContextSize)
        await model.saveContextSizeChoice(.aviaryDecides)
        await model.saveContextSizeChoice(.tokens(200_000))
        #expect(client.saves.isEmpty)
    }

    /// Negative: "Aviary decides" is not saved when the daemon marks apply unavailable.
    @Test func aviaryDecidesIsNotSavedWhenApplyIsUnavailable() async {
        var list = rows()
        list[1].limits = RunSettingLimits(
            choices: ["off", "suggest", "apply"], unavailable: ["apply"])
        let client = FakeRunSettingsClient(rows: list)
        let model = model(client)
        await model.load()
        #expect(!model.canLetAviaryDecideContextSize)
        await model.saveContextSizeChoice(.aviaryDecides)
        #expect(client.saves.isEmpty)
    }
}
