import AppKit
import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI
import Testing

/// A daemon with one fixed policy whose permission change answers with `reply`'s live parts.
private struct LivePolicyClient: RunPolicyClient {
    let policy: RunPolicyReply
    let liveAsked: AgentLiveMode?
    let liveRefusal: String?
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
    {
        SetAgentPermissionsReply(
            runId: runId, mode: mode, liveAsked: liveAsked, liveRefusal: liveRefusal)
    }
    func setAgentModel(runId: String, model: String?, effort: String?) async throws
        -> SetAgentModelReply
    { SetAgentModelReply(runId: runId, model: model, effort: effort) }
}

/// Amendment C66, tier 2: the Agent group of the Session settings with the live mode ("Now"),
/// a live set that waits, and a refusal, in both colour schemes, to `.build/render/`. It
/// checks that each image is a non-empty PNG and that the panel's text holds the line; looks
/// are judged by a person.
@MainActor @Suite struct LivePermissionRenderTests {
    private static let refusal =
        "Waiting for the agent to confirm the last change, so its live mode was not changed. "
        + "Try again after the agent's next turn."

    private static let policy = RunPolicyReply(
        live: true, profile: "standard", networkMode: .allowlist,
        rules: [RunPolicyRule(id: "base", host: "api.example.com", port: 443)],
        credentialSlots: ["anthropic"], filesystemMode: .isolated, changeApplyMode: .manual,
        agentPermissionMode: .ask, networkModeChangeable: true)

    private func render(
        name: String, scheme: ColorScheme, asked: AgentLiveMode?, refusal: String?,
        expect line: String
    ) async throws {
        let settings = SessionSettingsModel(
            client: LivePolicyClient(policy: Self.policy, liveAsked: asked, liveRefusal: refusal),
            runId: "r", agentId: "claude-code", startPermissionMode: .ask,
            permissionMode: .default)
        await settings.load()
        if asked != nil || refusal != nil { await settings.setAgentPermissions(.skip) }
        let text = SessionSettingsModel.permissionFacts(
            started: settings.startPermissionMode, next: .ask, now: settings.permissionMode,
            asked: settings.permissionModeAsked, notTaken: settings.liveNotTaken,
            refusal: settings.liveRefusal)
        #expect(text.contains(line), "\(text)")
        try ShellRenderTests.render(
            SessionSettingsView(model: settings, openGroups: [SessionSettingsView.agentGroup])
                .padding(Tokens.Spacing.m)
                .background(Color(nsColor: scheme == .dark ? .black : .white))
                .environment(\.avStaticLayout, true),
            name: name, scheme: scheme, width: 320, height: 700)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func now(scheme: ColorScheme) async throws {
        try await render(
            name: "session-live-mode-now", scheme: scheme, asked: nil, refusal: nil,
            expect: "Now: Ask")
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func waiting(scheme: ColorScheme) async throws {
        try await render(
            name: "session-live-mode-waiting", scheme: scheme, asked: .bypassPermissions,
            refusal: nil, expect: "Asked for Allow all, waiting for the agent to confirm.")
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func refused(scheme: ColorScheme) async throws {
        try await render(
            name: "session-live-mode-refused", scheme: scheme, asked: nil,
            refusal: Self.refusal, expect: Self.refusal)
    }
}
