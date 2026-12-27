import AppKit
import AviaryAppCore
import AviaryKit
import Foundation
import SwiftUI
import Testing

/// The New Run flow (remaining tasks, group N): the choice's mapping to `StartRunRequest`, the
/// Start rule, the memory per folder, the model's start, and a render of the sheet.
@MainActor @Suite struct NewRunTests {
    private static let folder = "/Users/preview-fixture/Sites/aviary"

    /// A private suite, never the real defaults; removed after the test.
    private func privateDefaults() -> UserDefaults {
        return MemoryDefaults()
    }

    /// A disabled agent is not offered and the lists follow `allow`.
    @Test func theSheetOffersOnlyWhatTheDaemonAccepts() {
        let agents = [
            NewRunAgent(
                id: "claude-code", title: "Claude Code", models: ["opus", "sonnet"],
                effortLevels: ["low", "high"]),
            NewRunAgent(id: "codex", title: "Codex", models: ["gpt"], effortLevels: []),
        ]
        #expect(NewRunAgent.offered(agents, under: nil) == agents)
        let reply = ConfigKeysReply(
            rows: [], disabledAgents: ["codex"], allowedModels: ["sonnet"], allowedEfforts: ["low"])
        let offered = NewRunAgent.offered(agents, under: reply)
        #expect(offered.map(\.id) == ["claude-code"])
        #expect(offered[0].models == ["sonnet"] && offered[0].effortLevels == ["low"])
        #expect(NewRunAgent.offered(agents, under: ConfigKeysReply(rows: [])) == agents)
    }

    @Test func defaultsStayNil() throws {
        let choice = NewRunChoice(folder: Self.folder, agentId: "claude-code")
        let request = try #require(choice.request())
        #expect(request.agentId == "claude-code")
        #expect(request.projectRoot == Self.folder)
        #expect(request.workingFolder == Self.folder)
        #expect(request.detached == true)
        #expect(request.resumeOf == nil)
        #expect(request.profile == nil)
        #expect(request.filesystemMode == nil)
        #expect(request.guestUser == nil)
        #expect(request.networkMode == nil)
        #expect(request.allow == nil)
        #expect(request.changeApply == nil)
        #expect(request.cpus == nil)
        #expect(request.memory == nil)
        #expect(request.model == nil)
        #expect(request.effort == nil)
        #expect(choice.warnings.isEmpty)
        #expect(!choice.hasMoreChoices)
    }

    /// The sign-in scope is always sent, this project by default, and a kept choice of an
    /// older version without it still decodes.
    @Test func theSignInScopeIsSentAndOldChoicesDecode() throws {
        var choice = NewRunChoice(folder: Self.folder, agentId: "claude-code")
        #expect(try #require(choice.request()).browserScope == "project")
        choice.browserScope = .all
        #expect(try #require(choice.request()).browserScope == "all")
        #expect(choice.hasMoreChoices)
        let old = Data(#"{"allowText":"","agentId":"codex"}"#.utf8)
        let decoded = try JSONDecoder().decode(NewRunChoice.self, from: old)
        #expect(decoded.browserScope == .project)
    }

    @Test func mapsEveryChoice() throws {
        var choice = NewRunChoice(folder: Self.folder, agentId: "codex")
        choice.model = "opus"
        choice.effort = "high"
        choice.networkMode = .allowlist
        choice.allowText = " api.example.com \n\n  pypi.org:443\n"
        choice.filesystemMode = .isolated
        choice.guestUser = "agent"
        choice.changeApply = .manual
        choice.cpus = 4
        choice.memory = "8GB"
        choice.profile = "strict"
        let request = try #require(choice.request())
        #expect(request.agentId == "codex")
        #expect(request.model == "opus")
        #expect(request.effort == "high")
        #expect(request.networkMode == .allowlist)
        #expect(request.allow == ["api.example.com", "pypi.org:443"])
        #expect(request.filesystemMode == .isolated)
        #expect(request.guestUser == .agent)
        #expect(request.changeApply == .manual)
        #expect(request.cpus == 4)
        #expect(request.memory == "8GB")
        #expect(request.profile == "strict")
        #expect(choice.hasMoreChoices)
    }

    @Test func startNeedsFolderAndAgent() {
        #expect(!NewRunChoice().canStart)
        #expect(!NewRunChoice(folder: Self.folder).canStart)
        #expect(!NewRunChoice(agentId: "claude-code").canStart)
        #expect(!NewRunChoice(folder: "", agentId: "claude-code").canStart)
        #expect(NewRunChoice().request() == nil)
        #expect(NewRunChoice(folder: Self.folder, agentId: "claude-code").canStart)
    }

    @Test func startRefusesBadTypedValues() {
        var choice = NewRunChoice(folder: Self.folder, agentId: "claude-code")
        choice.model = "-rf"
        #expect(!choice.canStart)
        choice.model = nil
        choice.cpus = 0
        #expect(!choice.canStart)
        choice.cpus = 257
        #expect(!choice.canStart)
        choice.cpus = 256
        #expect(choice.canStart)
        choice.memory = "8 GiB"
        #expect(!choice.canStart)
        choice.memory = "512 MB"
        #expect(choice.canStart)
        #expect(choice.request() != nil)
    }

    @Test func wideningChoicesWarn() {
        var choice = NewRunChoice(folder: Self.folder, agentId: "claude-code")
        choice.networkMode = .open
        #expect(choice.warnings == [NewRunChoice.openNetworkWarning])
        choice.networkMode = nil
        choice.profile = "open-network"
        #expect(choice.warnings == [NewRunChoice.openNetworkWarning])
        choice.profile = nil
        choice.guestUser = "root"
        #expect(choice.warnings == [NewRunChoice.rootWarning])
        choice.guestUser = "agent"
        choice.networkMode = .blocked
        #expect(choice.warnings.isEmpty)
    }

    @Test func memoryIsPerFolder() throws {
        let defaults = privateDefaults()
        var first = NewRunChoice(folder: "/tmp/a", agentId: "codex")
        first.effort = "low"
        first.networkMode = .open
        first.remember(in: defaults)
        var second = NewRunChoice(folder: "/tmp/b", agentId: "claude-code")
        second.model = "sonnet"
        second.remember(in: defaults)

        let a = try #require(NewRunChoice.remembered(folder: "/tmp/a", in: defaults))
        #expect(a == first)
        let b = try #require(NewRunChoice.remembered(folder: "/tmp/b", in: defaults))
        #expect(b == second)
        #expect(NewRunChoice.remembered(folder: "/tmp/c", in: defaults) == nil)
        #expect(UserDefaults.standard.data(forKey: "newRun.lastChoice./tmp/a") == nil)
        // Nothing is kept without a folder.
        NewRunChoice(agentId: "codex").remember(in: defaults)
        #expect(
            defaults.dictionaryRepresentation().keys.filter { $0.hasPrefix("newRun.") }.count
                == 2)
    }

    @Test func agentsComeFromTheDefinitions() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("newrun-agents-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let json = """
            {"id": "claude-code", "name": "Claude Code",
             "launch": {"models": ["opus", "sonnet"], "effortLevels": ["low", "high"]}}
            """
        try Data(json.utf8).write(to: dir.appendingPathComponent("claude-code.json"))
        let agents = NewRunAgent.builtIn(folder: dir)
        #expect(
            agents == [
                NewRunAgent(
                    id: "claude-code", title: "Claude Code", models: ["opus", "sonnet"],
                    effortLevels: ["low", "high"])
            ])
        #expect(NewRunAgent.builtIn(folder: nil).map(\.id) == ["claude-code"])
    }

    // MARK: The model's start

    private func model(_ client: NewRunClient) async -> AppModel {
        let home = URL(fileURLWithPath: "/Users/preview-fixture", isDirectory: true)
        let roots = try! PreviewRoots(
            configRoot: home.appendingPathComponent(".aviary-preview", isDirectory: true),
            dataRoot: home.appendingPathComponent(
                "Library/Application Support/Aviary Preview", isDirectory: true),
            home: home)
        let model = AppModel(
            supervisor: FixtureSupervisor(), client: client, roots: roots, home: home,
            appVersion: "0.1.0", diskFree: { nil }, fileExists: { _ in false },
            sleep: { _ in try? await Task.sleep(nanoseconds: 3_600_000_000_000) },
            now: { ModelFixture.now })
        await model.refresh()
        return model
    }

    @Test func startSelectsTheNewRunAndRemembers() async throws {
        let defaults = privateDefaults()
        let client = NewRunClient()
        let app = await model(client)
        app.newRunShown = true
        var choice = NewRunChoice(folder: Self.folder, agentId: "claude-code")
        choice.effort = "high"
        let id = await app.startNewRun(choice, defaults: defaults)
        #expect(id == "r-new00001")
        #expect(app.selectedRunID == "r-new00001")
        #expect(app.newRunShown == false)
        #expect(app.newRunError == nil)
        #expect(client.sent == [choice])
        #expect(NewRunChoice.remembered(folder: Self.folder, in: defaults) == choice)
    }

    @Test func refusalStaysInTheSheet() async throws {
        let defaults = privateDefaults()
        let client = NewRunClient(refusal: "Guest user root is not in this version.")
        let app = await model(client)
        app.newRunShown = true
        let choice = NewRunChoice(folder: Self.folder, agentId: "claude-code")
        #expect(await app.startNewRun(choice, defaults: defaults) == nil)
        #expect(app.newRunError == "Guest user root is not in this version.")
        #expect(app.newRunShown == true)
        #expect(app.selectedRunID == nil)
        #expect(NewRunChoice.remembered(folder: Self.folder, in: defaults) == nil)
    }

    @Test func blockedChoiceIsNotSent() async throws {
        let defaults = privateDefaults()
        let client = NewRunClient()
        let app = await model(client)
        #expect(await app.startNewRun(NewRunChoice(folder: Self.folder), defaults: defaults) == nil)
        #expect(app.newRunError == "Choose an agent.")
        #expect(client.sent.isEmpty)
    }

    // MARK: Render

    private func render(_ name: String, _ sheet: NewRunSheet, scheme: ColorScheme = .dark) throws {
        let renderer = ImageRenderer(
            content: sheet.environment(\.colorScheme, scheme).environment(\.avStaticLayout, true))
        renderer.scale = 2
        let image = try #require(renderer.nsImage)
        let tiff = try #require(image.tiffRepresentation)
        let rep = try #require(NSBitmapImageRep(data: tiff))
        let png = try #require(rep.representation(using: .png, properties: [:]))
        #expect(png.count > 1000)
        #expect(rep.pixelsWide == Int(NewRunSheet.width * 2))
        let dir = ShellRenderTests.renderDirectory
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try png.write(to: dir.appendingPathComponent("new-run-\(name).png"))
    }

    private static let agents = [
        NewRunAgent(
            id: "claude-code", title: "Claude Code", models: ["opus", "sonnet"],
            effortLevels: ["low", "medium", "high"]),
        NewRunAgent(id: "codex", title: "Codex", effortLevels: ["low", "high"]),
    ]

    @Test func rendersEmpty() throws {
        try render(
            "empty",
            NewRunSheet(agents: Self.agents, onStart: { _ in }, onCancel: {}))
    }

    @Test func rendersMoreWithWarningsAndError() throws {
        var choice = NewRunChoice(folder: Self.folder, agentId: "claude-code")
        choice.networkMode = .open
        choice.guestUser = "root"
        choice.allowText = "api.example.com\npypi.org"
        try render(
            "more",
            NewRunSheet(
                agents: Self.agents, choice: choice,
                errorText: "The run could not start: guest user root is not in this version.",
                moreShown: true, onStart: { _ in }, onCancel: {}),
            scheme: .light)
    }
}

/// A daemon client that records each new run it is asked for.
private final class NewRunClient: DaemonClient, @unchecked Sendable {
    private let lock = NSLock()
    private var choices: [NewRunChoice] = []
    private let refusal: String?

    init(refusal: String? = nil) { self.refusal = refusal }

    var sent: [NewRunChoice] { lock.withLock { choices } }

    func hello() async throws -> DaemonInfo {
        DaemonInfo(protocolVersion: 1, daemonVersion: "0.1.0")
    }

    func listRuns() async throws -> [RunSummary] {
        let started = lock.withLock { !choices.isEmpty && refusal == nil }
        guard started else { return [] }
        return [
            RunSummary(
                id: "r-new00001", projectId: "aviary", agentId: "claude-code", state: .running,
                cwd: "/Users/preview-fixture/Sites/aviary", profile: "standard")
        ]
    }

    func listImages() async throws -> [ImageSummary] { [] }

    func stopRun(_ runId: String) async throws -> RunSummary {
        throw AviaryError(.internal, message: "not used")
    }

    func startRun(_ choice: NewRunChoice) async throws -> String {
        lock.withLock { choices.append(choice) }
        if let refusal { throw AviaryError(.configInvalid, message: refusal) }
        return "r-new00001"
    }
}
