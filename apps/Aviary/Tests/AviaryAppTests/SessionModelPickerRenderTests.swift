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

/// A daemon whose context size row takes 1K to 1M tokens and holds `size`.
private struct SizeSettingsClient: RunSettingsClient {
    let size: String
    func runSettings(runId: String) async throws -> RunSettingsReply {
        RunSettingsReply(
            runId: runId,
            rows: [
                RunSettingRow(
                    key: "run.context.size", value: size, level: .project, savable: true,
                    projectValue: size,
                    limits: RunSettingLimits(minimum: 1_000, maximum: 1_000_000))
            ])
    }
    func setProjectSetting(runId: String, key: String, value: String?, values: [String]?)
        async throws -> SetProjectSettingReply
    { throw AviaryError(.invalidState, message: "not saved") }
}

/// A program that answers the `initialize` request with fixed models; it starts nothing.
private struct PickerCatalogRunner: ModelCatalogProcessRunner {
    let line: String?
    let end: ModelCatalogRunEnd
    func run(
        _ launch: ModelCatalogLaunch, input: Data, timeLimit: Duration,
        output: @escaping @Sendable (Data) -> Bool
    ) async -> ModelCatalogRunEnd {
        if let line, output(Data((line + "\n").utf8)) { return .stoppedByReader }
        return end
    }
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

    /// The top block (model, meter, effort; ruling G11) above the Session settings part, with
    /// the groups named in `open` open.
    private func render(
        model stored: String?, name: String, scheme: ColorScheme,
        catalog: AgentModelCatalog? = nil, effort: String? = "high", open: Set<String> = [],
        policy: RunPolicyReply? = nil, autoPick: ModelAutoPickNote? = nil,
        contextSize: String? = nil, usedWindow: Int64? = nil
    ) async throws {
        var runSettings: RunSettingsModel?
        if let contextSize {
            let model = RunSettingsModel(
                runId: "r", projectPath: "/Users/someone/app",
                client: SizeSettingsClient(size: contextSize))
            await model.load()
            runSettings = model
        }
        var reply = policy ?? Self.policy(model: stored)
        if policy == nil { reply.agentEffort = effort }
        let settings = SessionSettingsModel(
            client: PickerPolicyClient(policy: reply), runId: "r", catalog: catalog)
        await settings.load()
        await settings.loadModelList()
        #expect(settings.canSetModel && settings.canSetEffort)
        let framed = VStack(alignment: .leading, spacing: Tokens.Spacing.xl) {
            SessionTopBlock(
                settings: settings,
                meter: ContextMeter(
                    fraction: 0.42, detail: "84K tokens", percent: "42%"),
                reportedModel: stored, autoPick: autoPick, runSettings: runSettings,
                usedWindow: usedWindow)
            SessionSettingsView(model: settings, openGroups: open)
        }
        .padding(Tokens.Spacing.m)
        .frame(width: 260, height: open.isEmpty ? 560 : 900, alignment: .topLeading)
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

    /// Ruling G11: no effort stored shows the bar with no step filled and the word Default.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func defaultEffort(scheme: ColorScheme) async throws {
        try await render(
            model: "model-one", name: "session-top-default-effort", scheme: scheme, effort: nil)
    }

    /// Ruling G11: the Claude Code levels, at the top step, and every group open.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func groupsOpen(scheme: ColorScheme) async throws {
        var reply = Self.policy(model: "model-two")
        reply.agentEffortLevels = ["low", "medium", "high", "xhigh", "max"]
        reply.agentEffort = "max"
        reply.rules.append(
            RunPolicyRule(
                id: "added", host: "registry.npmjs.org", port: 443, addedDuringRun: true,
                removable: true))
        let open: Set<String> = [
            SessionSettingsView.runGroup, SessionSettingsView.networkGroup,
            SessionSettingsView.agentGroup,
        ]
        try await render(
            model: "model-two", name: "session-groups-open", scheme: scheme, open: open,
            policy: reply)
    }

    /// Amendment C69: the model Auto chose, with its reason, under the model.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func autoPickLine(scheme: ColorScheme) async throws {
        let note = ModelAutoPickNote(model: "model-two", reason: .chosenFromPrompt)
        #expect(note.line == "Auto chose model-two: the model on this Mac chose it from the task.")
        try await render(
            model: "model-two", name: "session-model-auto-pick", scheme: scheme, autoPick: note)
    }

    /// Amendment C78 and the owner's requests of 6 December 2026: real Claude models, Model
    /// above Effort, the model's name beside its steps, the effort's word beside its own.
    private static func claudePolicy(model: String?) -> RunPolicyReply {
        var reply = policy(model: model)
        reply.agentModels = [
            "claude-fable-5-2", "claude-opus-5-5", "claude-sonnet-5-5", "claude-haiku-5-5",
        ]
        reply.agentEffortLevels = ["low", "medium", "high", "xhigh", "max"]
        reply.agentEffort = "high"
        return reply
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func claudeModelsUnderAuto(scheme: ColorScheme) async throws {
        let note = ModelAutoPickNote(model: "claude-sonnet-5-5", reason: .middleDefault)
        try await render(
            model: "claude-sonnet-5-5", name: "owner-panel-auto", scheme: scheme,
            policy: Self.claudePolicy(model: "auto"), autoPick: note, contextSize: "auto",
            usedWindow: 200_000)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func claudeModelSet(scheme: ColorScheme) async throws {
        try await render(
            model: "claude-fable-5-2", name: "owner-panel-fable", scheme: scheme,
            policy: Self.claudePolicy(model: "claude-fable-5-2"), contextSize: "600000")
    }

    /// The owner's test of preview .6: Default with a run that once chose by Auto. The box
    /// says Default with the run's model in its steps, and no Auto line shows.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func claudeModelDefault(scheme: ColorScheme) async throws {
        let note = ModelAutoPickNote(model: "claude-fable-5-2", reason: .firstListed)
        try await render(
            model: "claude-fable-5-2", name: "owner-panel-default", scheme: scheme,
            policy: Self.claudePolicy(model: nil), autoPick: note, contextSize: "400000")
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func dropToast(scheme: ColorScheme) throws {
        let framed = ZStack(alignment: .bottom) {
            Color(nsColor: scheme == .dark ? .black : .white)
            ToastView(text: RunFileDrop.notRunning).padding(Tokens.Spacing.l)
        }
        .frame(width: 640, height: 200)
        .environment(\.colorScheme, scheme)
        .environment(\.avStaticLayout, true)
        let renderer = ImageRenderer(content: framed)
        renderer.scale = 2
        let image = try #require(renderer.nsImage)
        let tiff = try #require(image.tiffRepresentation)
        let rep = try #require(NSBitmapImageRep(data: tiff))
        let png = try #require(rep.representation(using: .png, properties: [:]))
        try FileManager.default.createDirectory(
            at: Self.renderDirectory, withIntermediateDirectories: true)
        try png.write(
            to: Self.renderDirectory.appendingPathComponent(
                "owner-drop-toast-\(scheme == .dark ? "dark" : "light").png"))
    }

    /// The groups, their titles and their summaries (ruling G11).
    @Test func groupSummaries() {
        let reply = Self.policy(model: nil)
        let groups = SessionSettingsView.groups(
            lines: SessionSettingsText.lines(reply), policy: reply, ruleCount: 1)
        #expect(groups.map(\.title) == ["Run", "Network", "Agent"])
        #expect(
            groups.map(\.summary) == [
                "standard \u{00B7} Isolated", "Allowlist \u{00B7} 1 rule", "Ask each time",
            ])
        #expect(groups[1].holdsRules)
    }

    /// A stored model that the list does not hold is its own entry.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func storedModelOutsideTheList(scheme: ColorScheme) async throws {
        try await render(model: "model-old", name: "session-model-picker-other", scheme: scheme)
    }

    private static func catalog(answer: String?, end: ModelCatalogRunEnd) -> AgentModelCatalog {
        AgentModelCatalog(
            fallbackModels: ["model-one", "model-two"],
            runner: PickerCatalogRunner(line: answer, end: end),
            home: URL(fileURLWithPath: "/nonexistent-aviary-test-home"), environment: [:],
            temporaryRoot: FileManager.default.temporaryDirectory,
            isExecutable: { $0.path == "/usr/local/bin/claude" })
    }

    /// Ruling I1: the list read from Claude Code, with its caption and Refresh.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func readModelList(scheme: ColorScheme) async throws {
        let answer =
            #"{"type":"control_response","response":{"subtype":"success","request_id":"r1","#
            + #""response":{"claude_code_version":"2.1.326","#
            + #""models":[{"value":"default","displayName":"Default"},"#
            + #"{"value":"claude-mythos-5-2","displayName":"Mythos 5.2"},"#
            + #"{"value":"model-two","displayName":"Model two"}]}}}"#
        let catalog = Self.catalog(answer: answer, end: .exited(0))
        let list = await catalog.list()
        #expect(list.source == .claudeCode)
        #expect(
            SessionSettingsText.modelListCaption(list) == "From Claude Code 2.1.326 on this Mac")
        try await render(
            model: "claude-mythos-5-2", name: "session-model-list-read", scheme: scheme,
            catalog: catalog)
    }

    /// Ruling I1: no answer in time, so the built-in list with its caption.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func builtInModelList(scheme: ColorScheme) async throws {
        let catalog = Self.catalog(answer: nil, end: .timedOut)
        #expect(await catalog.list().source == .builtIn(.timedOut))
        try await render(
            model: "model-one", name: "session-model-list-built-in", scheme: scheme,
            catalog: catalog)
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
