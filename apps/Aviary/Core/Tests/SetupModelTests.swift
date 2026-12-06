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

    /// The agent definitions the app bundles, read from the source tree.
    private var bundledAgentsFolder: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/agents")
    }

    /// The rows after the agent step, with an agent chosen, so the older tests keep their rows.
    private func steps(
        service: ServiceState = .running(daemonVersion: "1", protocolVersion: 1),
        base: ImageSummary? = nil, creds: [CredentialSummary]? = nil, linked: Bool = false,
        text: String? = "cmd", failed: Bool = false
    ) -> [SetupStep] {
        Array(
            allSteps(
                service: service, base: base, creds: creds, linked: linked, text: text,
                failed: failed, agent: claude
            ).dropFirst())
    }

    private func allSteps(
        service: ServiceState = .running(daemonVersion: "1", protocolVersion: 1),
        base: ImageSummary? = nil, creds: [CredentialSummary]? = nil, linked: Bool = false,
        text: String? = "cmd", failed: Bool = false, agent: SetupAgent?
    ) -> [SetupStep] {
        SetupModel.steps(
            agent: agent, service: service, baseImage: base, credentials: creds,
            commandLinked: linked,
            commandText: text, credentialCheckFailed: failed)
    }

    private func open(_ rows: [SetupStep], hide: Bool = false, handled: Bool = false) -> Bool {
        SetupModel.shouldOpenAtLaunch(steps: rows, hideAtLaunch: hide, alreadyHandled: handled)
    }

    @Test func failedCredentialCheckIsACouldNotCheckState() {
        let row = steps(creds: nil, failed: true)[2]
        #expect(!row.done)
        #expect(row.couldNotCheck)
        #expect(row.sentence.hasPrefix("Could not check"))
        // A stored credential from an earlier good answer still counts.
        let kept = steps(creds: [slot("anthropic", secret: true)], failed: true)[2]
        #expect(kept.done)
        #expect(!kept.couldNotCheck)
        #expect(!steps(creds: nil)[2].couldNotCheck)
    }

    @Test func launchOpensForAnyOfTheThreeSteps() {
        #expect(open(steps(base: image(.ready), creds: [slot("anthropic", secret: true)])) == false)
        #expect(open(steps(base: nil, creds: [slot("anthropic", secret: true)])))
        #expect(open(steps(base: image(.ready), creds: [])))
        #expect(
            open(
                steps(
                    service: .starting, base: image(.ready),
                    creds: [slot("anthropic", secret: true)])))
    }

    @Test func commandStepAloneDoesNotOpenAtLaunch() {
        let rows = steps(
            base: image(.ready), creds: [slot("anthropic", secret: true)], linked: false)
        #expect(!rows[3].done)
        #expect(!open(rows))
    }

    @Test func couldNotCheckDoesNotOpenAtLaunch() {
        let rows = steps(base: image(.ready), creds: nil, failed: true)
        #expect(!open(rows))
    }

    @Test func hideChoiceAndOncePerLaunch() {
        let rows = steps(base: nil)
        #expect(open(rows))
        #expect(!open(rows, hide: true))
        #expect(!open(rows, handled: true))
    }

    @Test func nothingDoneOnANewMac() {
        let rows = steps(base: nil)
        #expect(rows.map(\.id) == Array(SetupStepID.allCases.dropFirst()))
        #expect(rows.map(\.done) == [true, false, false, false])
        #expect(rows[1].action == .openImages)
        #expect(rows[2].action == .openCredentials)
        #expect(rows[3].action == .command("cmd"))
    }

    @Test func allDone() {
        let rows = steps(
            base: image(.ready), creds: [slot("anthropic", secret: true)], linked: true)
        #expect(rows.allSatisfy { $0.done })
        #expect(rows.allSatisfy { $0.action == .none })
    }

    @Test func serviceStates() {
        #expect(!steps(service: .starting)[0].done)
        #expect(!steps(service: .building)[0].done)
        let down = steps(service: .unreachable("no answer"))[0]
        #expect(!down.done)
        #expect(down.sentence.contains("no answer"))
    }

    @Test func baseImageStates() {
        for status in [ImageDisplayState.ready, .outdated, .inUse] {
            #expect(steps(base: image(status))[1].done)
        }
        for status in [ImageDisplayState.missing, .building, .buildFailed] {
            #expect(!steps(base: image(status))[1].done)
        }
    }

    @Test func credentialNeedsTheSlotWithASecret() {
        #expect(!steps(creds: nil)[2].done)
        #expect(!steps(creds: [slot("other", secret: true)])[2].done)
        #expect(!steps(creds: [slot("anthropic", secret: false)])[2].done)
        #expect(steps(creds: [slot("anthropic", secret: true)])[2].done)
    }

    @Test func noWrapperMeansNoCommandAction() {
        #expect(steps(text: nil)[3].action == .none)
        #expect(!steps(text: nil)[3].done)
    }

    @Test func linkCommandQuotesPaths() {
        let text = SetupModel.linkCommand(wrapper: "/a b/it's/aviary", link: "/h/.local/bin/aviary")
        #expect(
            text
                == "mkdir -p '/h/.local/bin' && ln -sf '/a b/it'\\''s/aviary' '/h/.local/bin/aviary'"
        )
    }

    // MARK: The link on disk, in a temporary folder

    private func temp() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("setup-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test func linkResolvesOnlyToTheWrapper() throws {
        let dir = try temp()
        defer { try? FileManager.default.removeItem(at: dir) }
        let wrapper = dir.appendingPathComponent("bin/aviary")
        try FileManager.default.createDirectory(
            at: wrapper.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\n".utf8).write(to: wrapper)
        let other = dir.appendingPathComponent("other")
        try Data("x".utf8).write(to: other)
        let link = dir.appendingPathComponent("local/aviary")
        try FileManager.default.createDirectory(
            at: link.deletingLastPathComponent(), withIntermediateDirectories: true)

        #expect(!SetupModel.resolves(link: link, to: wrapper))  // nothing there
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: other)
        #expect(!SetupModel.resolves(link: link, to: wrapper))  // another target
        try FileManager.default.removeItem(at: link)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: wrapper)
        #expect(SetupModel.resolves(link: link, to: wrapper))
        #expect(!SetupModel.resolves(link: link, to: nil))
        try FileManager.default.removeItem(at: link)
        try FileManager.default.copyItem(at: wrapper, to: link)
        #expect(!SetupModel.resolves(link: link, to: wrapper))  // a copy is not a link
    }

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
        let setup = SetupModel(
            app: makeModel(), client: creds, wrapper: nil,
            link: URL(fileURLWithPath: "/nonexistent/aviary"), agents: [claude],
            defaults: defaults)
        let made = setup.makeCredentialsModel()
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
        let setup = SetupModel(
            app: app, client: creds, wrapper: nil,
            link: URL(fileURLWithPath: "/nonexistent/aviary"), agents: [claude],
            defaults: defaults)
        let box = CheckingBox()
        creds.duringList = { await MainActor.run { box.value = setup.isChecking } }
        #expect(!setup.isChecking)
        await setup.refresh()
        #expect(box.value == true)
        #expect(!setup.isChecking)
        // A failed check also ends the flag.
        creds.failList = true
        await setup.refresh()
        #expect(setup.credentialCheckFailed)
        #expect(!setup.isChecking)
    }

    @Test func theAgentStepComesFirstAndBlocksTheImageAndCredentialSteps() {
        let rows = allSteps(agent: nil)
        #expect(rows.map(\.id) == [.agent, .service, .baseImage, .credential, .command])
        #expect(rows[0].title == "Choose your agent")
        #expect(rows[0].sentence == "Aviary builds the base image for this agent.")
        #expect(!rows[0].done)
        #expect(rows[0].action == .chooseAgent)
        #expect(rows.map(\.blocked) == [false, false, true, true, false])
        #expect(SetupModel.chooseFirstSentence == "Choose your agent first.")
        #expect(open(rows))
        let chosen = allSteps(agent: claude)
        #expect(chosen[0].done)
        #expect(chosen[0].action == .none)
        #expect(chosen.allSatisfy { !$0.blocked })
    }

    @MainActor private func isolatedDefaults() -> (UserDefaults, String) {
        let name = "aviary.test.setup.\(UUID().uuidString)"
        return (UserDefaults(suiteName: name)!, name)
    }

    @MainActor private func setup(agents: [SetupAgent], defaults: UserDefaults) -> SetupModel {
        SetupModel(
            app: makeModel(), client: nil, wrapper: nil,
            link: URL(fileURLWithPath: "/nonexistent/aviary"), agents: agents,
            defaults: defaults)
    }

    @MainActor @Test func oneAgentIsPreselectedAndTheChoiceIsStoredAndReadBack() {
        let (defaults, name) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        let first = setup(agents: [claude], defaults: defaults)
        #expect(first.chosenAgentId == nil)
        #expect(first.selectedAgentId == "claude-code")
        #expect(first.steps[0].id == .agent)
        #expect(!first.steps[0].done)
        #expect(first.steps[2].blocked && first.steps[3].blocked)
        first.useSelectedAgent()
        #expect(first.chosenAgentId == "claude-code")
        #expect(defaults.string(forKey: SetupModel.chosenAgentKey) == "claude-code")
        #expect(first.steps[0].done)
        #expect(first.steps.allSatisfy { !$0.blocked })
        // A new model reads it back.
        let again = setup(agents: [claude], defaults: defaults)
        #expect(again.chosenAgentId == "claude-code")
        #expect(again.steps[0].done)
    }

    @MainActor @Test func twoAgentsChooseTheSelectedOneAndItReachesTheCredentialModel() {
        let (defaults, name) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        let model = setup(agents: [claude, other], defaults: defaults)
        #expect(model.selectedAgentId == "claude-code")
        #expect(model.activeAgentId == "claude-code")
        model.selectedAgentId = "other-agent"
        #expect(model.chosenAgentId == nil)  // picking in the list is not yet a choice
        model.useSelectedAgent()
        #expect(model.chosenAgentId == "other-agent")
        #expect(model.activeAgentId == "other-agent")
        #expect(model.makeCredentialsModel().agentId == "other-agent")
        #expect(
            setup(agents: [claude, other], defaults: defaults).selectedAgentId == "other-agent")
    }

    @MainActor @Test func aStoredChoiceForAnUnknownAgentCountsAsNoChoice() {
        let (defaults, name) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set("gone", forKey: SetupModel.chosenAgentKey)
        let model = setup(agents: [claude], defaults: defaults)
        #expect(model.chosenAgentId == nil)
        #expect(!model.steps[0].done)
    }

    @Test func builtInAgentsReadIdAndNameFromDefinitionFiles() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("aviary-setup-agents-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data(#"{"id":"b-agent","name":"B Agent"}"#.utf8)
            .write(to: folder.appendingPathComponent("b.json"))
        try Data(#"{"id":"a-agent","name":"A Agent"}"#.utf8)
            .write(to: folder.appendingPathComponent("a.json"))
        try Data("not json".utf8).write(to: folder.appendingPathComponent("c.json"))
        #expect(SetupModel.builtInAgents(folder: folder).map(\.id) == ["a-agent", "b-agent"])
        #expect(SetupModel.builtInAgents(folder: nil).map(\.id) == ["claude-code"])
        #expect(SetupModel.builtInAgents(folder: nil).map(\.slots) == [["anthropic"]])
    }

    @Test func theBundledDefinitionsListClaudeCodeAndCodexWithTheirSlots() {
        let agents = SetupModel.builtInAgents(folder: bundledAgentsFolder)
        #expect(agents.contains(claude))
        #expect(agents.contains(codex))
    }

    @Test func setupWithCodexAsksForTheOpenAIKey() {
        let missing = allSteps(creds: [slot("anthropic", secret: true)], agent: codex)[3]
        #expect(missing.id == .credential)
        #expect(!missing.done)
        #expect(missing.action == .openCredentials)
        #expect(!allSteps(creds: [slot("openai", secret: false)], agent: codex)[3].done)
        let stored = allSteps(creds: [slot("openai", secret: true)], agent: codex)[3]
        #expect(stored.done)
        #expect(stored.action == .none)
        // With the daemon's ways, the Codex key is named as the way to set up.
        let way = SignInWay(
            credential: "openai", id: "api-key", title: "API key", setup: .paste,
            slot: "openai", header: "Authorization", format: "Bearer {secret}",
            hosts: ["api.openai.com"], state: .empty)
        let asked = SetupModel.steps(
            agent: codex, service: .running(daemonVersion: "1", protocolVersion: 1),
            baseImage: nil, credentials: [], commandLinked: true, commandText: "cmd",
            ways: SignInWaysReply(ways: [way]))[3]
        #expect(!asked.done)
        #expect(asked.sentence == "Set up API key in Settings.")
    }

    @Test func claudeCodeSetupIsUnchangedNextToCodex() {
        #expect(allSteps(creds: [slot("anthropic", secret: true)], agent: claude)[3].done)
        #expect(!allSteps(creds: [slot("openai", secret: true)], agent: claude)[3].done)
        // Before a choice the default agent's slot counts, as before.
        #expect(allSteps(creds: [slot("anthropic", secret: true)], agent: nil)[3].done)
        #expect(!allSteps(creds: [slot("openai", secret: true)], agent: nil)[3].done)
    }

    @MainActor @Test func choosingCodexReachesTheAppAndTheCredentialModel() {
        let (defaults, name) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        let app = makeModel()
        #expect(app.agentId == "claude-code")
        let model = SetupModel(
            app: app, client: nil, wrapper: nil,
            link: URL(fileURLWithPath: "/nonexistent/aviary"), agents: [claude, codex],
            defaults: defaults)
        #expect(app.agentId == "claude-code")
        model.selectedAgentId = "codex"
        model.useSelectedAgent()
        #expect(app.agentId == "codex")
        #expect(model.makeCredentialsModel().agentId == "codex")
        #expect(SetupModel.defaultAgentId(defaults: defaults, agents: [claude, codex]) == "codex")
        // A new launch reads the choice back into a new app model.
        let again = makeModel()
        _ = SetupModel(
            app: again, client: nil, wrapper: nil,
            link: URL(fileURLWithPath: "/nonexistent/aviary"), agents: [claude, codex],
            defaults: defaults)
        #expect(again.agentId == "codex")
        // A kept id the catalog does not know gives the default agent.
        #expect(SetupModel.defaultAgentId(defaults: defaults, agents: [claude]) == "claude-code")
    }
}

/// What a fake saw of the model while its call was open.
@MainActor private final class CheckingBox {
    var value: Bool?
}
