import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

/// A daemon for the Settings tab: it keeps the project file's values in memory.
final class FakeRunSettingsClient: RunSettingsClient, @unchecked Sendable {
    private let lock = NSLock()
    private var rows: [RunSettingRow]
    private var refusal: AviaryError?
    private var _saves: [SetProjectSettingRequest] = []
    private var _reads = 0

    init(rows: [RunSettingRow]) { self.rows = rows }

    var saves: [SetProjectSettingRequest] { lock.withLock { _saves } }
    var reads: Int { lock.withLock { _reads } }

    func refuse(_ error: AviaryError?) { lock.withLock { refusal = error } }

    func runSettings(runId: String) async throws -> RunSettingsReply {
        lock.withLock {
            _reads += 1
            return RunSettingsReply(runId: runId, rows: rows)
        }
    }

    func setProjectSetting(runId: String, key: String, value: String?, values: [String]?)
        async throws -> SetProjectSettingReply
    {
        try lock.withLock {
            if let refusal { throw refusal }
            _saves.append(
                SetProjectSettingRequest(runId: runId, key: key, value: value, values: values))
            if let index = rows.firstIndex(where: { $0.key == key }) {
                rows[index].projectValue = value
                rows[index].projectValues = values
            }
            return SetProjectSettingReply(runId: runId, key: key, value: value, values: values)
        }
    }
}

/// The rows a daemon of protocol 16 answers for one run.
func sampleSettingRows(projectFolders: [String]? = nil) -> [RunSettingRow] {
    [
        RunSettingRow(key: "run.agent.model", value: "opus", level: .agent, savable: true),
        RunSettingRow(key: "run.agent.effort", level: .default, savable: true),
        RunSettingRow(key: "run.agent.skipPermissions", value: "false", level: .default),
        RunSettingRow(key: "run.vm.profile", value: "standard", level: .default, savable: true),
        RunSettingRow(key: "run.vm.cpus", value: "4", level: .global, savable: true),
        RunSettingRow(key: "run.vm.memory", value: "8GB", level: .project, savable: true),
        RunSettingRow(key: "run.network.mode", value: "allowlist", level: .run, savable: true),
        RunSettingRow(
            key: "run.network.allow", value: "github.com", values: ["github.com"],
            level: .project),
        RunSettingRow(key: "run.filesystem.mode", value: "clone", level: .default),
        RunSettingRow(
            key: "run.filesystem.volumes", value: projectFolders?.joined(separator: ", "),
            values: projectFolders, level: .project, savable: true,
            projectValues: projectFolders),
        RunSettingRow(key: "run.image.version", value: "3", level: .default),
        RunSettingRow(key: "run.future.key", value: "x", level: .default),
    ]
}

@MainActor
@Suite struct RunSettingsModelTests {
    private func model(_ client: FakeRunSettingsClient) -> RunSettingsModel {
        RunSettingsModel(
            runId: "r1", projectPath: "/Users/me/project", client: client, cpuRange: 1...10,
            memoryRange: 1...64)
    }

    private let choices = RunSettingChoices()

    @Test func rowsAreGroupedWithTheirLevels() async {
        let model = model(FakeRunSettingsClient(rows: sampleSettingRows()))
        await model.load()
        let sections = model.sections(choices: choices)
        // The sample rows hold no key of the Firewall or Ports group, so those groups are left
        // out.
        #expect(sections.map(\.group) == [.agent, .virtualMachine, .network, .folders, .image])
        #expect(sections[0].items.map(\.title) == ["Permissions"])
        #expect(sections[1].items.map(\.title) == ["Profile", "CPUs", "Memory"])
        #expect(sections[2].items.map(\.title) == ["Mode", "Allowed hosts"])
        #expect(sections[3].items.map(\.title) == ["Folder access", "Further folders"])
        #expect(sections[4].items.map(\.title) == ["Image"])
        let all = sections.flatMap(\.items)
        #expect(all.count == 9)
        #expect(all.map(\.level).contains("This run"))
        #expect(all.first { $0.key == .vmCpus }?.level == "Global")
        #expect(!all.contains { $0.key == .agentModel || $0.key == .agentEffort })
        #expect(all.first { $0.key == .agentPermissions }?.value == "Ask each time")
        #expect(all.first { $0.key == .networkMode }?.value == "Allow list")
    }

    @Test func controlsFollowTheFixedSetsAndReadOnlyRows() async {
        let model = model(FakeRunSettingsClient(rows: sampleSettingRows()))
        await model.load()
        let all = model.sections(choices: choices).flatMap(\.items)
        func control(_ key: RunSettingKey) -> RunSettingControl? {
            all.first { $0.key == key }?.control
        }
        #expect(control(.agentPermissions) == .readOnly)
        #expect(control(.networkAllow) == .readOnly)
        #expect(control(.image) == .readOnly)
        #expect(control(.filesystemMode) == .readOnly)
        #expect(control(.filesystemVolumes) == .folders)
        #expect(
            control(.vmCpus) == .stepper(range: 1...10, unit: nil, value: 4, changed: false))
        #expect(
            control(.vmMemory) == .stepper(range: 1...64, unit: "GB", value: 8, changed: false))
        guard case .picker(let options, let selection)? = control(.networkMode) else {
            Issue.record("no picker")
            return
        }
        #expect(options.map(\.id) == ["allowlist", "open", "blocked"])
        #expect(selection == "allowlist")
    }

    @Test func aSaveCallsTheDaemonAndReloads() async {
        let client = FakeRunSettingsClient(rows: sampleSettingRows())
        let model = model(client)
        await model.load()
        await model.save(.vmProfile, value: "large")
        #expect(
            client.saves == [
                SetProjectSettingRequest(runId: "r1", key: "run.vm.profile", value: "large")
            ])
        #expect(client.reads == 2)
        let item = model.sections(choices: choices).flatMap(\.items).first { $0.key == .vmProfile }
        #expect(item?.savedNext == "Saved for the next start: large")
        #expect(item?.error == nil)
    }

    @Test func anAllowedSetOfAPolicyMakesAPickerOfTheValuesThisMacCanGive() async {
        var rows = sampleSettingRows()
        for index in rows.indices {
            switch rows[index].key {
            case "run.vm.cpus": rows[index].limits = RunSettingLimits(choices: ["2", "4", "32"])
            case "run.vm.memory":
                rows[index].limits = RunSettingLimits(choices: ["8GB", "16GB", "512GB"])
            default: break
            }
        }
        let model = model(FakeRunSettingsClient(rows: rows))
        await model.load()
        let items = model.sections(choices: choices).flatMap(\.items)
        func offered(_ key: RunSettingKey) -> [String] {
            guard case .picker(let options, _) = items.first(where: { $0.key == key })?.control
            else { return [] }
            return options.map(\.id)
        }
        #expect(offered(.vmCpus) == ["2", "4"])
        #expect(offered(.vmMemory) == ["8GB", "16GB"])
    }

    @Test func aStepperDraftIsHeldInBoundsAndSaved() async {
        let client = FakeRunSettingsClient(rows: sampleSettingRows())
        let model = model(client)
        await model.load()
        model.setDraft(.vmMemory, 500)
        #expect(model.drafts[.vmMemory] == 64)
        await model.saveDraft(.vmMemory)
        #expect(client.saves.last?.value == "64GB")
        #expect(model.drafts[.vmMemory] == nil)
        model.setDraft(.vmCpus, 0)
        await model.saveDraft(.vmCpus)
        #expect(client.saves.last?.value == "1")
    }

    @Test func aRefusalShowsOnItsRowInPlainWords() async {
        let client = FakeRunSettingsClient(rows: sampleSettingRows())
        let model = model(client)
        await model.load()
        client.refuse(
            AviaryError(.invalidState, message: "run.vm.profile was not saved: no such profile."))
        await model.save(.vmProfile, value: "huge")
        #expect(model.rowErrors[.vmProfile] == "run.vm.profile was not saved: no such profile.")
        #expect(client.reads == 1)
        let items = model.sections(choices: choices).flatMap(\.items)
        #expect(items.first { $0.key == .vmProfile }?.error != nil)
        #expect(items.first { $0.key == .vmCpus }?.error == nil)
    }

    @Test func aRowThatIsNotSavableIsNeverSent() async {
        let client = FakeRunSettingsClient(rows: sampleSettingRows())
        let model = model(client)
        await model.load()
        await model.save(.agentPermissions, value: "true")
        await model.save(.image, value: "4")
        #expect(client.saves.isEmpty)
    }

    @Test func foldersAreAddedAndRemovedAsAWholeList() async {
        let client = FakeRunSettingsClient(rows: sampleSettingRows())
        let model = model(client)
        await model.load()
        await model.addFolders(["/Users/me/lib/", "/Users/me/docs"])
        #expect(client.saves.last?.key == "run.filesystem.volumes")
        #expect(client.saves.last?.values == ["/Users/me/lib", "/Users/me/docs"])
        #expect(model.projectFolders == ["/Users/me/lib", "/Users/me/docs"])
        await model.removeFolder("/Users/me/lib")
        #expect(client.saves.last?.values == ["/Users/me/docs"])
        await model.removeFolder("/Users/me/docs")
        #expect(client.saves.last?.values == nil)
        #expect(model.projectFolders.isEmpty)
    }

    @Test func aDuplicateOrTheProjectFolderIsRefusedBeforeTheCall() async {
        let client = FakeRunSettingsClient(rows: sampleSettingRows(projectFolders: ["/a"]))
        let model = model(client)
        await model.load()
        await model.addFolders(["/a/"])
        #expect(model.rowErrors[.filesystemVolumes] == "This folder is already in the list: /a.")
        await model.addFolders(["/Users/me/project"])
        #expect(model.rowErrors[.filesystemVolumes] != nil)
        await model.addFolders(["relative/path"])
        #expect(
            model.rowErrors[.filesystemVolumes]?.hasPrefix("This folder cannot be used") == true)
        await model.addFolders(["/b", "/b"])
        #expect(model.rowErrors[.filesystemVolumes] == "This folder is already in the list: /b.")
        #expect(client.saves.isEmpty)
    }

    @Test func atMostEightFolders() async {
        let seven = (1...7).map { "/f\($0)" }
        let client = FakeRunSettingsClient(rows: sampleSettingRows(projectFolders: seven))
        let model = model(client)
        await model.load()
        await model.addFolders(["/g", "/h"])
        #expect(model.rowErrors[.filesystemVolumes] == RunSettingsText.tooManyFolders)
        #expect(client.saves.isEmpty)
        await model.addFolders(["/g"])
        #expect(client.saves.last?.values?.count == 8)
        #expect(model.rowErrors[.filesystemVolumes] == nil)
    }

    @Test func thePickerGivesPathsToTheModel() async {
        @MainActor final class FakePicker: FolderPicking {
            var calls = 0
            func pickFolders() async -> [String] {
                calls += 1
                return ["/picked"]
            }
        }
        let client = FakeRunSettingsClient(rows: sampleSettingRows())
        let model = model(client)
        await model.load()
        let picker = FakePicker()
        await model.addFolders(using: picker)
        #expect(picker.calls == 1)
        #expect(client.saves.last?.values == ["/picked"])
    }

    @Test func aLoadFailureIsOneSentence() async {
        struct Down: RunSettingsClient {
            func runSettings(runId: String) async throws -> RunSettingsReply {
                throw URLError(.cannotConnectToHost)
            }
            func setProjectSetting(runId: String, key: String, value: String?, values: [String]?)
                async throws -> SetProjectSettingReply
            {
                throw URLError(.cannotConnectToHost)
            }
        }
        let model = RunSettingsModel(runId: "r1", projectPath: "/p", client: Down())
        await model.load()
        #expect(model.loadError == RunSettingsText.loadFailed)
        #expect(!model.isLoaded)
    }

    @Test func memoryTextIsReadAsWholeGigabytes() {
        #expect(RunSettingsModel.gigabytes("16GB") == 16)
        #expect(RunSettingsModel.gigabytes("16 GB") == 16)
        #expect(RunSettingsModel.gigabytes("2048 MB") == 2)
        #expect(RunSettingsModel.gigabytes("20 MB") == 1)
        #expect(RunSettingsModel.gigabytes("lots") == nil)
    }

    @Test func longTextIsCutInTheMiddle() {
        let long = "/Users/me/" + String(repeating: "a", count: 200) + "/end.txt"
        let cut = RunSettingsText.middleCut(long, limit: 40)
        #expect(cut.count == 40)
        #expect(cut.hasPrefix("/Users/me/"))
        #expect(cut.hasSuffix("/end.txt"))
        #expect(RunSettingsText.middleCut("/short") == "/short")
    }
}

private func notice(id: Int, count: Int, paths: [MacCopyChange.Path]) -> Event {
    var event = MacCopyChange(runId: "run_01HZX3K5M7N9P2Q4R6S8T0V2W4", count: count, paths: paths)
        .event(at: Int64(id))!
    event.id = id
    return event
}

/// The notice of a changed Mac copy.
@Suite struct MacCopyNoticeTests {
    @Test func theNewestNoticeWins() throws {
        let events = [
            notice(id: 3, count: 1, paths: [.init(folder: "/p", path: "a.txt")]),
            notice(
                id: 7, count: 2,
                paths: [.init(folder: "/p", path: "a.txt"), .init(folder: "/q", path: "b/c.txt")]),
            notice(id: 5, count: 9, paths: []),
        ]
        let shown = try #require(MacCopyNotice.latest(in: events))
        #expect(shown.count == 2)
        #expect(shown.paths == ["/p/a.txt", "/q/b/c.txt"])
        #expect(shown.line == "The Mac's copy changed after this run started: 2 files")
        #expect(shown.moreLine == nil)
    }

    @Test func zeroClearsTheNotice() {
        let events = [
            notice(id: 1, count: 4, paths: [.init(folder: "/p", path: "a.txt")]),
            notice(id: 2, count: 0, paths: []),
        ]
        #expect(MacCopyNotice.latest(in: events) == nil)
        #expect(MacCopyNotice.latest(in: []) == nil)
    }

    @Test func moreThanTwentyFiles() throws {
        let paths = (1...20).map { MacCopyChange.Path(folder: "/p", path: "f\($0).txt") }
        let shown = try #require(
            MacCopyNotice.latest(in: [notice(id: 1, count: 57, paths: paths)]))
        #expect(shown.paths.count == 20)
        #expect(shown.more == 37)
        #expect(shown.moreLine == "and 37 more")
        #expect(shown.line.hasSuffix(": 57 files"))
    }

    @Test func oneFileIsSingular() throws {
        let shown = try #require(
            MacCopyNotice.latest(in: [
                notice(id: 1, count: 1, paths: [.init(folder: "/p", path: "a")])
            ]))
        #expect(shown.line == "The Mac's copy changed after this run started: 1 file")
    }
}

/// "Golden image for this project" in the Image group of run Settings.
@MainActor
@Suite struct RunSettingsGoldenChoiceTests {
    typealias Golden = GoldenImagesModelTests

    private func model(_ golden: Golden.FakeClient?, agent: String? = "claude-code")
        -> RunSettingsModel
    {
        RunSettingsModel(
            runId: "r1", projectPath: Golden.root,
            client: FakeRunSettingsClient(rows: sampleSettingRows()), cpuRange: 1...10,
            memoryRange: 1...64, agentId: agent, golden: golden)
    }

    @Test func theRowOffersNewestNoneAndTheTagsOfProjectAndAgent() async {
        let golden = Golden.FakeClient()
        golden.images = [
            Golden.image(Golden.first, tag: "python", version: "v0.1.0"),
            Golden.image(Golden.second, tag: "python", version: "v0.1.1"),
            Golden.image(Golden.third, tag: "node", version: "v0.0.1"),
            Golden.image(Golden.first, agent: "codex", tag: "rust", version: "v0.0.1"),
            Golden.image(Golden.second, tag: "other", version: "v0.0.1", path: "/elsewhere"),
            Golden.image(Golden.third, tag: nil, version: "v0.0.2"),
        ]
        let model = model(golden)
        await model.load()
        #expect(model.showsGoldenRow)
        #expect(model.goldenChoice == nil)
        #expect(
            model.goldenOptions.map(\.rawValue) == ["newest", "none", "tag:node", "tag:python"])
        let labels = model.goldenOptions.map(GoldenChoiceText.label)
        #expect(labels == ["Newest", "None", "Tag node", "Tag python"])
    }

    @Test func aPickIsSavedForProjectAndAgent() async throws {
        let golden = Golden.FakeClient()
        let model = model(golden)
        await model.load()
        let tag = try #require(CustomImageTag("python"))
        await model.saveGoldenChoice(.tag(tag))
        let sent = golden.read { $0.choices }
        #expect(sent.count == 1)
        #expect(sent.first?.projectRoot == Golden.root)
        #expect(sent.first?.agentId == "claude-code")
        #expect(sent.first?.choice == .tag(tag))
        #expect(model.goldenChoice == .tag(tag))
        #expect(model.goldenOptions.contains(.tag(tag)))
        #expect(model.goldenError == nil)
        await model.saveGoldenChoice(.none)
        #expect(golden.read { $0.choices }.last?.choice == CustomImageChoice.none)
    }

    @Test func noRowWithoutAClientOrAnAgent() async {
        #expect(!model(nil).showsGoldenRow)
        let golden = Golden.FakeClient()
        let model = model(golden, agent: nil)
        await model.load()
        await model.saveGoldenChoice(.newest)
        #expect(!model.showsGoldenRow)
        #expect(golden.read { $0.listCalls } == 0)
        #expect(golden.read { $0.choices }.isEmpty)
    }

    @Test func theRowIsNotASettingKey() {
        #expect(RunSettingKey(rawValue: "run.image.golden") == nil)
        #expect(RunSettingKey.allCases.allSatisfy { !$0.rawValue.contains("golden") })
    }
}
