import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

/// The Auto choice of the Model picker (amendment C69): offered for an agent whose definition
/// lists models, hidden for one that lists none (Codex today).
@MainActor
@Suite struct ModelAutoOptionTests {
    private static func policy(model: String? = nil, models: [String]?) -> RunPolicyReply {
        RunPolicyReply(
            live: true, profile: "standard", networkMode: .allowlist, rules: [],
            credentialSlots: [], filesystemMode: .isolated, changeApplyMode: .manual,
            agentPermissionMode: .ask, networkModeChangeable: true, agentModel: model,
            agentEffort: nil, agentModels: models, agentEffortLevels: nil)
    }

    private func load(_ policy: RunPolicyReply) async -> (SessionSettingsModel, FakePolicyClient) {
        let client = FakePolicyClient(policy)
        let model = SessionSettingsModel(client: client, runId: "r")
        await model.load()
        return (model, client)
    }

    @Test func anAgentWithModelsOffersAutoAfterDefault() async {
        let (model, _) = await load(Self.policy(models: ["opus", "sonnet"]))
        #expect(model.offersAutoModel)
        #expect(model.modelOptions.map(\.id) == ["", "auto", "opus", "sonnet", "*other"])
        #expect(model.modelOptions[1].title == "Auto (chosen on this Mac)")
    }

    /// Codex: an empty list offers no Auto.
    @Test func anAgentWithAnEmptyListHidesAuto() async {
        let (model, _) = await load(Self.policy(models: []))
        #expect(!model.offersAutoModel)
        #expect(model.modelOptions.map(\.id) == ["", "*other"])
    }

    @Test func anAgentThatTakesNoModelHidesAuto() async {
        let (model, _) = await load(Self.policy(models: nil))
        #expect(!model.offersAutoModel)
        #expect(!model.modelOptions.map(\.id).contains("auto"))
    }

    @Test func aStoredAutoIsShownOnceWithItsTitle() async {
        let (model, _) = await load(Self.policy(model: "auto", models: ["opus"]))
        #expect(model.modelOptions.map(\.id) == ["", "auto", "opus", "*other"])
        #expect(model.modelSelection == "auto")
        #expect(SessionSettingsText.modelValue("auto") == "Auto (chosen on this Mac)")
    }

    @Test func pickingAutoSendsTheWordAuto() async {
        let (model, client) = await load(Self.policy(models: ["opus"]))
        await model.pickModel(SessionSettingsText.autoModelId)
        #expect(client.agentModelCalls.map(\.model) == ["auto"])
    }

    @Test func thePlainListOffersAutoOnlyWhenAsked() {
        let entries = SessionSettingsText.modelEntries(list: ["opus"])
        #expect(
            SessionSettingsText.modelOptions(entries: entries, current: nil).map(\.id)
                == ["", "opus", "*other"])
        #expect(
            SessionSettingsText.modelOptions(entries: entries, current: nil, offersAuto: true)
                .map(\.id) == ["", "auto", "opus", "*other"])
    }

    /// The run's Settings tab offers Auto too, from the same list, without "Other".
    @Test func theSettingsTabPickerOffersAuto() async {
        let client = FakeRunSettingsClient(rows: sampleSettingRows())
        let model = RunSettingsModel(runId: "r1", projectPath: "/p", client: client)
        await model.load()
        let choices = RunSettingChoices(
            models: SessionSettingsText.modelEntries(list: ["opus", "sonnet"]))
        let item = model.sections(choices: choices).flatMap(\.items).first {
            $0.key == .agentModel
        }
        guard case .picker(let options, _)? = item?.control else {
            Issue.record("no picker: \(String(describing: item?.control))")
            return
        }
        #expect(options.map(\.id) == ["", "auto", "opus", "sonnet"])
        let none = model.sections(choices: RunSettingChoices(models: [])).flatMap(\.items).first {
            $0.key == .agentModel
        }
        #expect(none?.control == .readOnly)
    }
}
