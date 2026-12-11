import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

@Suite struct SetupModelTests {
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
        service: ServiceState? = nil, command: CommandStepInput? = nil,
        creds: [CredentialSummary]? = nil, failed: Bool = false, skipped: Bool = false,
        agents: [SetupAgent]? = nil, ways: [String: SignInWaysReply] = [:]
    ) -> [SetupStep] {
        SetupModel.steps(
            agents: agents ?? [claude], service: service ?? running,
            command: command ?? CommandStepInput(available: true, installed: false),
            credentials: creds, credentialCheckFailed: failed, signInSkipped: skipped, ways: ways)
    }

    private func reply(current: String?) -> SignInWaysReply {
        SignInWaysReply(
            ways: [
                SignInWay(
                    credential: "anthropic", id: "api-key", title: "API key", setup: .paste,
                    slot: "anthropic-api-key", header: "x-api-key", format: "{secret}",
                    hosts: ["api.anthropic.com"], state: current == nil ? .empty : .stored)
            ], current: current)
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

    // MARK: The three steps and their states

    @Test func theThreeStepsInOrderWithNoImageStep() {
        let rows = steps()
        #expect(rows.map(\.id) == [.service, .command, .signIn])
        #expect(rows.map(\.id) == SetupStepID.allCases)
        // Point 22: Setup builds no image; the step says the first run does.
        #expect(rows[2].title == "Connect agents")
        #expect(rows[2].sentence.contains(SetupModel.imageLine))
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

    @Test func connectStates() {
        #expect(steps(creds: nil)[2].state == .toDo)
        #expect(steps(creds: nil)[2].canSkip)
        #expect(steps(creds: nil)[2].action == .signIn)
        #expect(steps(creds: [slot("other", secret: true)])[2].state == .toDo)
        #expect(steps(creds: [slot("anthropic", secret: false)])[2].state == .toDo)
        let done = steps(creds: [slot("anthropic", secret: true)])[2]
        #expect(done.state == .done)
        // The list stays, so more agents can be connected.
        #expect(done.action == .signIn)
        #expect(done.sentence.hasPrefix("Connected: Claude Code."))
        #expect(steps(creds: [], skipped: true)[2].state == .skipped)
        let unchecked = steps(creds: nil, failed: true)[2]
        #expect(unchecked.couldNotCheck)
        if case .failed = unchecked.state {} else { Issue.record("expected failed") }
        // A stored credential from an earlier good answer still counts.
        #expect(steps(creds: [slot("anthropic", secret: true)], failed: true)[2].state == .done)
    }

    @Test func skippedStepsCountAsDone() {
        let rows = steps(
            command: CommandStepInput(available: true, installed: false, skipped: true),
            creds: [], skipped: true)
        #expect(rows.allSatisfy { $0.done })
        #expect(!steps(creds: [], skipped: true).allSatisfy { $0.done })
    }

    @Test func anyConnectedAgentCompletesTheStepAndEachIsNamed() {
        let none = steps(creds: [], agents: [claude, codex])[2]
        #expect(none.state == .toDo)
        let codexOnly = steps(creds: [slot("openai", secret: true)], agents: [claude, codex])[2]
        #expect(codexOnly.state == .done)
        #expect(codexOnly.sentence.hasPrefix("Connected: Codex."))
        let both = steps(
            creds: [slot("openai", secret: true), slot("anthropic", secret: true)],
            agents: [claude, codex])[2]
        #expect(both.sentence.hasPrefix("Connected: Claude Code and Codex."))
        // With the daemon's ways, only a current way counts, not a bare slot.
        let ways = ["claude-code": reply(current: nil), "codex": reply(current: "api-key")]
        let byWays = steps(
            creds: [slot("anthropic", secret: true)], agents: [claude, codex], ways: ways)[2]
        #expect(byWays.sentence.hasPrefix("Connected: Codex."))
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
        #expect(first.steps[2].state == .skipped)
        let again = setup(agents: [claude], defaults: defaults)
        #expect(again.commandSkipped && again.signInSkipped)
        // The service still holds the setup open.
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
        let again = setup(agents: [codex, claude], defaults: defaults)
        #expect(again.chosenAgentId == "codex")
        #expect(again.selectedAgentId == "codex")
    }

    @MainActor @Test func theConnectPickStartsEmptyAndIsSeparateFromTheRunAgent() {
        let (defaults, name) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        let fresh = setup(agents: [claude, codex], defaults: defaults)
        #expect(fresh.signInAgentId == nil)
        #expect(fresh.ways == nil)
        defaults.set("codex", forKey: SetupModel.chosenAgentKey)
        let model = setup(agents: [claude, codex], defaults: defaults)
        // No agent is selected at first, even when new runs use one.
        #expect(model.signInAgentId == nil)
        #expect(model.makeCredentialsModel().agentId == "codex")
        model.pickSignInAgent("claude-code")
        #expect(model.signInAgentId == "claude-code")
        #expect(model.makeCredentialsModel().agentId == "claude-code")
        // Picking an agent to connect does not change the agent of new runs.
        #expect(model.chosenAgentId == "codex")
        model.pickSignInAgent("gone")
        #expect(model.signInAgentId == "claude-code")
        // A catalog without the default agent starts with no pick too.
        let (other, otherName) = isolatedDefaults()
        defer { other.removePersistentDomain(forName: otherName) }
        #expect(setup(agents: [codex], defaults: other).signInAgentId == nil)
    }

    @MainActor @Test func refreshReadsEveryAgentsWaysAndMarksTheConnectedOnes() async {
        let creds = FakeCredentialsClient()
        creds.waysReply = reply(current: "api-key")
        let (defaults, name) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        let app = makeModel()
        await app.start()
        let model = setup(agents: [claude, codex], defaults: defaults, app: app, client: creds)
        #expect(model.connectedAgentIds.isEmpty)
        await model.refresh()
        #expect(Set(model.waysByAgent.keys) == ["claude-code", "codex"])
        #expect(model.connectedAgentIds == ["claude-code", "codex"])
        #expect(model.isConnected("codex"))
        #expect(model.ways == nil)
        model.pickSignInAgent("claude-code")
        #expect(model.ways?.current == "api-key")
        #expect(model.steps[2].state == .done)
    }

    @MainActor @Test func aConnectedAgentBecomesTheRunAgentOnlyWithoutAChoice() async {
        let creds = FakeCredentialsClient()
        creds.waysReply = nil
        creds.slots = [slot("openai", secret: true)]
        let (defaults, name) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        let app = makeModel()
        await app.start()
        let model = setup(agents: [claude, codex], defaults: defaults, app: app, client: creds)
        await model.refresh()
        #expect(model.chosenAgentId == "codex")
        #expect(app.agentId == "codex")
        // A kept choice is never changed.
        let (kept, keptName) = isolatedDefaults()
        defer { kept.removePersistentDomain(forName: keptName) }
        kept.set("claude-code", forKey: SetupModel.chosenAgentKey)
        let other = setup(agents: [claude, codex], defaults: kept, app: app, client: creds)
        await other.refresh()
        #expect(other.chosenAgentId == "claude-code")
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
        #expect(agents.first { $0.id == "codex" }?.slots == ["openai", "openai-chatgpt"])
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
