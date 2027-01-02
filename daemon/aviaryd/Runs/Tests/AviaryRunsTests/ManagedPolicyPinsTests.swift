import AviaryConfig
import AviaryImages
import AviaryKit
import Foundation
import Testing

@testable import AviaryRuns

/// The managed settings file pins what the policy governs,
/// and an effort rule that matches none of the agent's levels refuses the start.
@Suite struct ManagedPolicyPinsTests {
    static let path = ManagedRunSettingsTests.path
    static let models = ["opus", "sonnet", "haiku"]

    static func policy(_ sections: String) throws -> ActivePolicy {
        let text = #"{"schema": 1, "kind": "Policy", "id": "acme", "version": 7, "# + sections + "}"
        guard
            case .document(let document) = YAMLPass.run(
                Data(text.utf8), fileURL: URL(fileURLWithPath: "/test/policy.yaml"))
        else { throw CancellationError() }
        let parsed = PolicyDocument.parse(document)
        return ActivePolicy(
            document: try #require(parsed.document), source: .person, path: "/test/policy.yaml",
            sha384: "x", notices: [])
    }

    private static func config(
        _ sections: String?, model: String? = nil, skip: Bool = false
    ) throws -> FrozenRunConfig {
        var config = FrozenRunConfig(configHash: "h")
        config.policy = try sections.map(policy)
        config.agentModel = model
        config.skipPermissions = skip
        return config
    }

    private static func file(_ pins: ManagedRunSettings.PolicyPins) throws -> [String: Any] {
        let file = try #require(
            try ManagedRunSettings.render(path: path, allow: nil, hookSet: nil, pins: pins))
        let object = try JSONSerialization.jsonObject(with: Data(file.data))
        return try #require(object as? [String: Any])
    }

    /// Security negative test: a policy that forces `skipPermissions: false` pins the
    /// bypass mode off in the managed file, so a project's `.claude/settings.json` with
    /// `defaultMode: bypassPermissions` cannot turn it on.
    @Test func aForcedSkipPermissionsFalseDisablesBypass() throws {
        let config = try Self.config(#""force": {"run": {"agent": {"skipPermissions": false}}}"#)
        let pins = ManagedRunSettings.PolicyPins.make(config: config, models: Self.models)
        #expect(pins.disableBypass)
        let object = try Self.file(pins)
        let permissions = try #require(object["permissions"] as? [String: Any])
        #expect(permissions["disableBypassPermissionsMode"] as? String == "disable")
        #expect(object["model"] == nil && object["availableModels"] == nil)
    }

    /// Security negative test: an `allow` on `skipPermissions` without `true` also pins
    /// the bypass mode off; one that allows `true` does not.
    @Test func anAllowWithoutTrueDisablesBypass() throws {
        let barred = try Self.config(#""allow": {"run.agent.skipPermissions": [false]}"#)
        #expect(ManagedRunSettings.PolicyPins.make(config: barred, models: []).disableBypass)
        let open = try Self.config(#""allow": {"run.agent.skipPermissions": [true, false]}"#)
        #expect(!ManagedRunSettings.PolicyPins.make(config: open, models: []).disableBypass)
    }

    /// Security negative test: a policy that limits the model pins `model` to the run's
    /// model and `availableModels` to the allowed ones, so `/model` or a project's settings
    /// cannot pick another.
    @Test func anAllowedModelListIsPinned() throws {
        let config = try Self.config(
            #""allow": {"run.agent.model": ["sonnet", "haiku"]}"#, model: "sonnet")
        let pins = ManagedRunSettings.PolicyPins.make(config: config, models: Self.models)
        let object = try Self.file(pins)
        #expect(object["model"] as? String == "sonnet")
        #expect(object["availableModels"] as? [String] == ["sonnet", "haiku"])
        #expect(object["permissions"] as? [String: String] == ["disableAutoMode": "disable"])
    }

    /// Security negative test: a forced model is the only available one.
    @Test func aForcedModelIsTheOnlyOne() throws {
        let config = try Self.config(
            #""force": {"run": {"agent": {"model": "haiku"}}}"#, model: "haiku")
        let object = try Self.file(
            ManagedRunSettings.PolicyPins.make(config: config, models: Self.models))
        #expect(object["model"] as? String == "haiku")
        #expect(object["availableModels"] as? [String] == ["haiku"])
    }

    /// With no policy, or a policy that governs neither key, nothing is pinned and the file
    /// is the same bytes as before the pins.
    @Test func noPolicyLeavesTheFileAsItWas() throws {
        for sections in [nil, #""allow": {"run.agent.effort": ["low"]}"#] {
            let config = try Self.config(sections, model: "opus")
            let pins = ManagedRunSettings.PolicyPins.make(config: config, models: Self.models)
            #expect(pins == .none)
            for allow in [nil, ["github"]] as [[String]?] {
                let pinned = try ManagedRunSettings.render(
                    path: Self.path, allow: allow, hookSet: nil, pins: pins)
                let plain = try ManagedRunSettings.render(
                    path: Self.path, allow: allow, hookSet: nil)
                #expect(pinned == plain)
            }
        }
        let empty = try ManagedRunSettings.render(path: Self.path, allow: nil, hookSet: nil)
        #expect(
            empty.map { String(decoding: $0.data, as: UTF8.self) }
                == #"{"permissions":{"disableAutoMode":"disable"}}"# + "\n")
    }

    /// An agent with no managed settings file (Codex) gets no file, pins or not.
    @Test func noManagedFileMeansNoPins() throws {
        let pins = ManagedRunSettings.PolicyPins(disableBypass: true, model: "o3")
        #expect(
            try ManagedRunSettings.render(path: nil, allow: nil, hookSet: nil, pins: pins) == nil)
    }

    /// The start path: both files, with and without the report hook, carry the pins.
    @Test func bothStartFilesCarryThePins() throws {
        let launch = RunAgentLaunch(
            displayName: "Claude Code", argv: ["claude"], context: ManagedRunSettingsTests.context,
            hooks: ShippedAgents.hooks("claude-code"))
        let pins = ManagedRunSettings.PolicyPins(disableBypass: true)
        let load: (String) throws(AviaryError) -> Data = { _ in Data(#"{"hooks":{}}"#.utf8) }
        let start = try #require(
            try launch.managedSettingsStart(hookSet: nil, allow: nil, pins: pins, loadHookSet: load)
        )
        let report = try #require(
            launch.managedSettingsWithReport(
                hookSet: nil, allow: nil, pins: pins, loadHookSet: load
            )
            .file)
        for file in [start, report] {
            #expect(
                String(decoding: file.data, as: UTF8.self).contains(
                    #""permissions":{"disableAutoMode":"disable","disableBypassPermissionsMode":"disable"}"#
                ))
        }
    }

    /// An effort rule that shares no level with the agent refuses the start, naming the
    /// policy, rather than leaving the agent at its own default.
    @Test func noOfferedEffortUnderAllowRefusesTheStart() throws {
        var config = try Self.config(#""allow": {"run.agent.effort": ["ultra"]}"#)
        var launch = RunAgentLaunch(
            displayName: "Agent", argv: ["agent"],
            modelOptions: AgentModelOptions(
                effortArgs: ["--effort", "{effort}"], effortLevels: ["low", "high"]))
        do {
            try launch.applyPolicyFills(to: &config)
            Issue.record("the start was not refused")
        } catch {
            #expect(error.code == .configInvalid)
            #expect(error.message.contains("acme") && error.message.contains("ultra"))
        }
        #expect(config.agentEffort == nil)
    }
}
