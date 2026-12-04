import AppKit
import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI
import Testing

/// A daemon that gives one fixed policy and accepts every change.
private struct PickerPolicyClient: RunPolicyClient {
    let policy: RunPolicyReply
    func runPolicy(runId: String) async throws -> RunPolicyReply { policy }
    func addHost(runId: String, ruleId: String, host: String) async throws -> AllowRuleReply {
        AllowRuleReply(runId: runId, ruleId: ruleId, file: "f")
    }
    func removeRule(runId: String, ruleId: String) async throws -> RemoveRuleReply {
        RemoveRuleReply(runId: runId, ruleId: ruleId)
    }
    func setNetworkMode(runId: String, mode: NetworkMode) async throws -> SetNetworkModeReply {
        SetNetworkModeReply(runId: runId, mode: mode)
    }
    func setAgentPermissions(runId: String, mode: AgentPermissionMode) async throws
        -> SetAgentPermissionsReply
    { SetAgentPermissionsReply(runId: runId, mode: mode) }
    func setAgentModel(runId: String, model: String?, effort: String?) async throws
        -> SetAgentModelReply
    { SetAgentModelReply(runId: runId, model: model, effort: effort) }
}

/// Renders the Session settings part with the Model and Effort pickers (ruling G3), in both
/// colour schemes, to `.build/render/`. It checks only that each image is a non-empty PNG and
/// that the model holds the pickers; looks are judged by a person.
@MainActor @Suite struct SessionModelPickerRenderTests {
    private static var renderDirectory: URL {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { url.deleteLastPathComponent() }
        return url.appendingPathComponent(".build/render", isDirectory: true)
    }

    /// The lists stand in for what the daemon reads from the agent's definition.
    private static func policy(model: String?) -> RunPolicyReply {
        RunPolicyReply(
            live: true, profile: "standard", networkMode: .allowlist,
            rules: [RunPolicyRule(id: "base", host: "api.example.com", port: 443)],
            credentialSlots: ["anthropic"], filesystemMode: .isolated, changeApplyMode: .manual,
            agentPermissionMode: .ask, networkModeChangeable: true, agentModel: model,
            agentEffort: "high", agentModels: ["model-one", "model-two"],
            agentEffortLevels: ["low", "medium", "high"])
    }

    private func render(model stored: String?, name: String, scheme: ColorScheme) async throws {
        let settings = SessionSettingsModel(
            client: PickerPolicyClient(policy: Self.policy(model: stored)), runId: "r")
        await settings.load()
        #expect(settings.canSetModel && settings.canSetEffort)
        let framed = SessionSettingsView(model: settings)
            .padding(Tokens.Spacing.m)
            .frame(width: 320, height: 520, alignment: .topLeading)
            .background(Color(nsColor: scheme == .dark ? .black : .white))
            .environment(\.colorScheme, scheme)
            .environment(\.avStaticLayout, true)
        let renderer = ImageRenderer(content: framed)
        renderer.scale = 2
        let image = try #require(renderer.nsImage)
        let tiff = try #require(image.tiffRepresentation)
        let rep = try #require(NSBitmapImageRep(data: tiff))
        let png = try #require(rep.representation(using: .png, properties: [:]))
        #expect(png.count > 1000)
        try FileManager.default.createDirectory(
            at: Self.renderDirectory, withIntermediateDirectories: true)
        try png.write(
            to: Self.renderDirectory.appendingPathComponent(
                "\(name)-\(scheme == .dark ? "dark" : "light").png"))
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func modelAndEffortPickers(scheme: ColorScheme) async throws {
        try await render(model: "model-two", name: "session-model-picker", scheme: scheme)
    }

    /// A stored model that the list does not hold is its own entry.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func storedModelOutsideTheList(scheme: ColorScheme) async throws {
        try await render(model: "model-old", name: "session-model-picker-other", scheme: scheme)
    }

    /// Ruling H2: the form behind "Other", with a name that fails the check and its sentence.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func otherModelForm(scheme: ColorScheme) async throws {
        let settings = SessionSettingsModel(
            client: PickerPolicyClient(policy: Self.policy(model: nil)), runId: "r")
        await settings.load()
        await settings.pickModel(SessionSettingsText.otherModelId)
        settings.otherModelInput = "bad name"
        await settings.submitOtherModel()
        #expect(settings.otherModelError == SessionSettingsText.otherModelInvalid)
        let framed = OtherModelForm(model: settings)
            .background(Color(nsColor: scheme == .dark ? .black : .white))
            .environment(\.colorScheme, scheme)
            .environment(\.avStaticLayout, true)
        let renderer = ImageRenderer(content: framed)
        renderer.scale = 2
        let image = try #require(renderer.nsImage)
        let tiff = try #require(image.tiffRepresentation)
        let rep = try #require(NSBitmapImageRep(data: tiff))
        let png = try #require(rep.representation(using: .png, properties: [:]))
        #expect(png.count > 1000)
        try FileManager.default.createDirectory(
            at: Self.renderDirectory, withIntermediateDirectories: true)
        try png.write(
            to: Self.renderDirectory.appendingPathComponent(
                "session-model-other-form-\(scheme == .dark ? "dark" : "light").png"))
    }
}
