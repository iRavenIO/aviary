import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

@Suite struct SetupModelTests {
    private func image(_ status: ImageDisplayState) -> ImageSummary {
        ImageSummary(kind: .base, agentId: "claude", version: 1, status: status)
    }

    private func slot(_ name: String, secret: Bool) -> CredentialSummary {
        CredentialSummary(
            slot: name, label: "x", kind: .header, header: "authorization",
            formatPrefix: "Bearer ", hosts: ["api.anthropic.com"], placeholderPrefix: "p",
            hasSecret: secret, createdAt: 0)
    }

    private let claude = SetupAgent(id: "claude-code", title: "Claude Code", slots: ["anthropic"])
    private let other = SetupAgent(id: "other-agent", title: "Other Agent")
    private let codex = SetupAgent(id: "codex", title: "Codex", slots: ["openai"])
    private let running = ServiceState.running(daemonVersion: "1", protocolVersion: 1)

    /// The agent definitions the app bundles, read from the source tree.
    private var bundledAgentsFolder: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/agents")
    }

    private func steps(
        service: ServiceState? = nil, base: ImageSummary? = nil, building: Bool = false,
        buildError: String? = nil, command: CommandStepInput? = nil,
        creds: [CredentialSummary]? = nil, failed: Bool = false, skipped: Bool = false,
        agent: SetupAgent? = nil, ways: SignInWaysReply? = nil
    ) -> [SetupStep] {
        SetupModel.steps(
            agent: agent ?? claude, service: service ?? running, baseImage: base,
            isBuilding: building, buildError: buildError,
            command: command ?? CommandStepInput(available: true, installed: false),
            credentials: creds, credentialCheckFailed: failed, signInSkipped: skipped, ways: ways)
    }

    @MainActor private func isolatedDefaults() -> (UserDefaults, String) {
        let name = "aviary.test.setup.\(UUID().uuidString)"
        return (UserDefaults(suiteName: name)!, name)
    }

    @MainActor private func setup(
        agents: [SetupAgent], defaults: UserDefaults, app: AppModel? = nil,
        command: CommandSetup? = nil, client: (any CredentialsClient)? = nil
    ) -> SetupModel {
        SetupModel(
            app: app ?? makeModel(), client: client, command: command, agents: agents,
            defaults: defaults)
    }

    // MARK: The four steps and their states

    @Test func theFourStepsInOrder() {
        let rows = steps()
        #expect(rows.map(\.id) == [.service, .command, .baseImage, .signIn])
        #expect(rows.map(\.id) == SetupStepID.allCases)
    }

    @Test func serviceStates() {
        #expect(steps(service: running)[0].state == .done)
        #expect(steps(service: .starting)[0].state == .doing)
        #expect(steps(service: .building)[0].state == .doing)
        let down = steps(service: .unreachable("no answer"))[0]
        #expect(down.state == .failed("no answer"))
        #expect(down.action == .retryService)
        // From a disk image there is nothing to try again.
        let image = steps(service: .unreachable(InstallLocation.dragSentence))[0]
        #expect(image.state == .failed(InstallLocation.dragSentence))
        #expect(image.sentence == InstallLocation.dragSentence)
        #expect(image.action == .none)
    }

    @Test func commandStates() {
        let todo = steps(command: CommandStepInput(available: true, installed: false))[1]
        #expect(todo.state == .toDo)
        #expect(todo.action == .installCommand)
        #expect(todo.canSkip)
        #expect(todo.sentence.contains("~/.zshrc"))
        #expect(todo.sentence.contains("~/.aviary/bin"))
        let bash = steps(
            command: CommandStepInput(
                available: true, installed: false, startupFile: "~/.bash_profile"))[1]
        #expect(bash.sentence.contains("~/.bash_profile"))
        #expect(
            steps(command: CommandStepInput(available: true, installed: false, installing: true))[
                1
            ].state == .doing)
        let failed = steps(
            command: CommandStepInput(available: true, installed: false, error: "broken block"))[1]
        #expect(failed.state == .failed("broken block"))
        #expect(failed.action == .installCommand)
        #expect(
            steps(command: CommandStepInput(available: true, installed: false, skipped: true))[1]
                .state == .skipped)
        let installed = CommandStepInput(available: true, installed: true)
        #expect(steps(command: installed)[1].state == .done)
        let none = steps(command: CommandStepInput(available: false, installed: false))[1]
        #expect(none.action == .none)
        #expect(none.state == .toDo)
    }

    @Test func baseImageStates() {
        for status in [ImageDisplayState.ready, .outdated, .inUse] {
            #expect(steps(base: image(status))[2].state == .done)
        }
        #expect(steps(base: image(.building))[2].state == .doing)
        #expect(steps(base: nil, building: true)[2].state == .doing)
        #expect(steps(base: image(.buildFailed))[2].state == .failed("The last build failed."))
        let refused = steps(base: nil, buildError: "Not enough disk.")[2]
        #expect(refused.state == .failed("Not enough disk."))
        #expect(refused.action == .buildBaseImage)
        let missing = steps(base: image(.missing))[2]
        #expect(missing.state == .toDo)
        #expect(missing.action == .buildBaseImage)
    }

    @Test func signInStates() {
        #expect(steps(creds: nil)[3].state == .toDo)
        #expect(steps(creds: nil)[3].canSkip)
        #expect(steps(creds: [slot("other", secret: true)])[3].state == .toDo)
        #expect(steps(creds: [slot("anthropic", secret: false)])[3].state == .toDo)
        #expect(steps(creds: [slot("anthropic", secret: true)])[3].state == .done)
        #expect(steps(creds: [], skipped: true)[3].state == .skipped)
        let unchecked = steps(creds: nil, failed: true)[3]
        #expect(unchecked.couldNotCheck)
        if case .failed = unchecked.state {} else { Issue.record("expected failed") }
        // A stored credential from an earlier good answer still counts.
        #expect(steps(creds: [slot("anthropic", secret: true)], failed: true)[3].state == .done)
    }

    @Test func skippedStepsCountAsDone() {
        let rows = steps(
            base: image(.ready),
            command: CommandStepInput(available: true, installed: false, skipped: true),
            creds: [], skipped: true)
        #expect(rows.allSatisfy { $0.done })
        #expect(!steps(base: image(.ready), creds: [], skipped: true).allSatisfy { $0.done })
    }

    @Test func codexSignInAsksForTheOpenAIKey() {
        let missing = steps(creds: [slot("anthropic", secret: true)], agent: codex)[3]
        #expect(missing.state == .toDo)
        #expect(missing.title == "Sign in to Codex")
        #expect(steps(creds: [slot("openai", secret: true)], agent: codex)[3].state == .done)
        let way = SignInWay(
            credential: "openai", id: "api-key", title: "API key", setup: .paste,
            slot: "openai", header: "Authorization", format: "Bearer {secret}",
            hosts: ["api.openai.com"], state: .empty)
        let asked = steps(creds: [], agent: codex, ways: SignInWaysReply(ways: [way]))[3]
        #expect(asked.state == .toDo)
        #expect(asked.sentence == "Set up API key so runs can use Codex.")
    }

    // MARK: The model

    @MainActor @Test func theWindowGetsACredentialModelForTheSameAgentAndClient() async {
        let creds = FakeCredentialsClient()
        creds.waysReply = SignInWaysReply(
            ways: [
                SignInWay(
                    credential: "anthropic", id: "api-key", title: "Key", setup: .paste,
                    slot: "anthropic-api-key", header: "x-api-key", format: "{secret}",
                    hosts: ["api.anthropic.com"], state: .empty)
            ])
        let (defaults, name) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        let model = setup(agents: [claude], defaults: defaults, client: creds)
        let made = model.makeCredentialsModel()
        #expect(made.isAvailable)
        #expect(made.agentId == SetupModel.agentId)
        await made.refresh()
        #expect(made.ways.map(\.id) == ["api-key"])
    }

    @MainActor @Test func checkingIsTrueOnlyWhileTheCheckRuns() async {
        let creds = FakeCredentialsClient()
        let (defaults, name) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        let app = makeModel()
        await app.start()
        #expect(app.service.isRunning)
        let model = setup(agents: [claude], defaults: defaults, app: app, client: creds)
        let box = CheckingBox()
        creds.duringList = { await MainActor.run { box.value = model.isChecking } }
        #expect(!model.isChecking)
        await model.refresh()
        #expect(box.value == true)
        #expect(!model.isChecking)
        creds.failList = true
        await model.refresh()
        #expect(model.credentialCheckFailed)
        #expect(!model.isChecking)
    }

    @MainActor @Test func skipsAreKeptAndReadBack() {
        let (defaults, name) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        let first = setup(agents: [claude], defaults: defaults)
        first.skipCommand()
        first.skipSignIn()
        #expect(first.steps[1].state == .skipped)
        #expect(first.steps[3].state == .skipped)
        let again = setup(agents: [claude], defaults: defaults)
        #expect(again.commandSkipped && again.signInSkipped)
        // The service and the base image still hold the setup open.
        #expect(!again.allDone)
        #expect(!defaults.bool(forKey: SetupModel.finishedKey))
    }

    @MainActor @Test func theCommandStepRunsTheInstallerOnlyWhenAsked() async throws {
        let home = try temp()
        defer { try? FileManager.default.removeItem(at: home) }
        let calls = RunnerLog()
        let command = CommandSetup(
            program: URL(fileURLWithPath: "/app/wrapper"), home: home, shell: "zsh",
            runner: { _, arguments in
                await calls.add(arguments)
                if arguments.contains("--yes") {
                    // What the real installer writes, in the temporary home.
                    let bin = home.appendingPathComponent(".aviary/bin")
                    try? FileManager.default.createDirectory(
                        at: bin, withIntermediateDirectories: true)
                    FileManager.default.createFile(
                        atPath: bin.appendingPathComponent("aviary").path,
                        contents: Data("#!/bin/sh\n".utf8),
                        attributes: [.posixPermissions: 0o755])
                    try? Data("# >>> aviary >>>\nexport PATH\n# <<< aviary <<<\n".utf8)
                        .write(to: home.appendingPathComponent(".zshrc"))
                    return .init(status: 0, output: "Done.")
                }
                return .init(
                    status: 0,
                    output: "Would write \(home.path)/.zshrc:\n    # >>> aviary >>>\n"
                        + "    export PATH=\"$HOME/.aviary/bin:$PATH\"\n    # <<< aviary <<<\n"
                        + "Nothing was written. Run again with --yes to write.\n")
            })
        let (defaults, name) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        let model = setup(agents: [claude], defaults: defaults, command: command)
        await model.refresh()
        // A refresh reads the plan and writes nothing.
        #expect(await calls.all.allSatisfy { !$0.contains("--yes") })
        #expect(model.commandPlan?.first?.path == home.path + "/.zshrc")
        #expect(model.commandPlan?.first?.lines.first == "# >>> aviary >>>")
        #expect(model.steps[1].state == .toDo)
        #expect(!FileManager.default.fileExists(atPath: home.appendingPathComponent(".zshrc").path))
        await model.installCommand()
        #expect(
            await calls.all.last == [
                "shims", "install", "--shell", "zsh", "--command", "/app/wrapper", "--yes",
            ])
        #expect(model.commandInstalled)
        #expect(model.steps[1].state == .done)
    }

    @MainActor @Test func aFailedInstallShowsTheReason() async throws {
        let home = try temp()
        defer { try? FileManager.default.removeItem(at: home) }
        let command = CommandSetup(
            program: URL(fileURLWithPath: "/app/wrapper"), home: home, shell: "zsh",
            runner: { _, arguments in
                arguments.contains("--yes")
                    ? .init(
                        status: 1, output: "",
                        error: "~/.zshrc has a marker without its partner.\n")
                    : .init(status: 0, output: "")
            })
        let (defaults, name) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        let model = setup(agents: [claude], defaults: defaults, command: command)
        await model.installCommand()
        #expect(model.steps[1].state == .failed("~/.zshrc has a marker without its partner."))
        #expect(model.steps[1].action == .installCommand)
    }

    @MainActor @Test func theRecommendedAgentIsPreselectedAndTheChoiceIsKept() {
        let (defaults, name) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        let first = setup(agents: [codex, claude], defaults: defaults)
        #expect(first.chosenAgentId == nil)
        #expect(first.selectedAgentId == "claude-code")
        first.selectedAgentId = "codex"
        #expect(first.chosenAgentId == nil)  // picking in the list is not yet a choice
        first.useSelectedAgent()
        #expect(first.chosenAgentId == "codex")
        #expect(defaults.string(forKey: SetupModel.chosenAgentKey) == "codex")
        #expect(first.makeCredentialsModel().agentId == "codex")
        #expect(first.baseChoices.first { $0.recommended }?.id == "codex")
        let again = setup(agents: [codex, claude], defaults: defaults)
        #expect(again.chosenAgentId == "codex")
        #expect(again.selectedAgentId == "codex")
    }

    @MainActor @Test func aStoredChoiceForAnUnknownAgentCountsAsNoChoice() {
        let (defaults, name) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set("gone", forKey: SetupModel.chosenAgentKey)
        let model = setup(agents: [claude], defaults: defaults)
        #expect(model.chosenAgentId == nil)
    }

    @Test func builtInAgentsReadIdNameAndVersionFromDefinitionFiles() throws {
        let folder = try temp()
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data(#"{"id":"b-agent","name":"B Agent","install":{"version":"1.2"}}"#.utf8)
            .write(to: folder.appendingPathComponent("b.json"))
        try Data(#"{"id":"a-agent","name":"A Agent"}"#.utf8)
            .write(to: folder.appendingPathComponent("a.json"))
        try Data("not json".utf8).write(to: folder.appendingPathComponent("c.json"))
        let agents = SetupModel.builtInAgents(folder: folder)
        #expect(agents.map(\.id) == ["a-agent", "b-agent"])
        #expect(agents.map(\.version) == [nil, "1.2"])
        #expect(SetupModel.builtInAgents(folder: nil).map(\.id) == ["claude-code"])
        #expect(SetupModel.builtInAgents(folder: nil).map(\.slots) == [["anthropic"]])
    }

    @Test func theBundledDefinitionsListClaudeCodeAndCodexWithTheirSlots() {
        let agents = SetupModel.builtInAgents(folder: bundledAgentsFolder)
        #expect(agents.map(\.id).contains("claude-code"))
        #expect(agents.first { $0.id == "codex" }?.slots == ["openai"])
        #expect(agents.allSatisfy { $0.version != nil })
    }

    @MainActor @Test func choosingCodexReachesTheAppAndANewLaunch() {
        let (defaults, name) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        let app = makeModel()
        let model = setup(agents: [claude, codex], defaults: defaults, app: app)
        #expect(app.agentId == "claude-code")
        model.selectedAgentId = "codex"
        model.useSelectedAgent()
        #expect(app.agentId == "codex")
        #expect(SetupModel.defaultAgentId(defaults: defaults, agents: [claude, codex]) == "codex")
        let again = makeModel()
        _ = setup(agents: [claude, codex], defaults: defaults, app: again)
        #expect(again.agentId == "codex")
        #expect(SetupModel.defaultAgentId(defaults: defaults, agents: [claude]) == "claude-code")
    }

    private func temp() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("setup-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}

/// What a fake saw of the model while its call was open.
@MainActor private final class CheckingBox {
    var value: Bool?
}

/// The argument lists a fake runner got.
private actor RunnerLog {
    private(set) var all: [[String]] = []
    func add(_ arguments: [String]) { all.append(arguments) }
}
