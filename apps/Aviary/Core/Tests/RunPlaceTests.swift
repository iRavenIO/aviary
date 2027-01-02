import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

private final class FakePlaces: PlacesClient, @unchecked Sendable {
    private let lock = NSLock()
    private var held: [RunPlace]
    private var asked: [RunFolderRequest] = []
    let fault: AviaryError?
    let kept: [String]

    init(_ held: [RunPlace] = [], fault: AviaryError? = nil, kept: [String] = []) {
        self.held = held
        self.fault = fault
        self.kept = kept
    }

    var folderRequests: [RunFolderRequest] { lock.withLock { asked } }

    func places(_ request: PlacesRequest) async throws -> PlacesReply {
        if let fault { throw fault }
        return lock.withLock {
            if let add = request.add {
                held.append(RunPlace(id: "new", name: add.name, address: "new.example.com:443"))
            }
            held.removeAll { $0.id == request.remove }
            return PlacesReply(places: held)
        }
    }

    func runFolder(_ request: RunFolderRequest) async throws -> RunFolderReply {
        if let fault { throw fault }
        lock.withLock { asked.append(request) }
        return RunFolderReply(kept: kept)
    }
}

@MainActor struct RunPlaceTests {
    private static let team = RunPlace(id: "one", name: "Team", address: "team.example.com:443")

    private func run(_ state: RunState, _ place: RunPlaceState?) -> RunSummary {
        var run = RunSummary(
            id: "run_1", projectId: "p", agentId: "codex", state: state, cwd: "/p/shop",
            profile: "default")
        run.place = place
        return run
    }

    private func place(
        level: RunLevel? = .vm, folder: RunFolderState? = nil
    ) -> RunPlaceState {
        RunPlaceState(placeId: "one", name: "Team", askedLevel: .vm, level: level, folder: folder)
    }

    private func kinds(_ run: RunSummary) -> [RunPlaceNotice.Kind] {
        RunPlaceText.notices(run).map(\.kind)
    }

    @Test func aPlaceIsAddedByItsFileAndRemoved() async {
        let model = PlacesModel(client: FakePlaces([Self.team]))
        await model.load()
        #expect(model.isLoaded && model.places == [Self.team])
        let new = await model.add(path: "/tmp/office.aviary-place", name: " ")
        #expect(new?.id == "new" && new?.name == "office")
        await model.remove(Self.team)
        #expect(model.places.map(\.id) == ["new"])
    }

    @Test func aRefusalIsShownAndTheListStays() async {
        let fault = AviaryError(.invalidState, message: "The file is no place file.")
        let model = PlacesModel(client: FakePlaces(fault: fault))
        #expect(await model.add(path: "/tmp/x", name: "") == nil)
        #expect(model.errorText?.contains("no place file") == true && !model.isLoaded)
    }

    @Test func aChoiceForAClusterSendsNothingThatOnlyThisMacHas() {
        var choice = NewRunChoice(folder: "/p/shop", agentId: "codex")
        choice.cpus = 4
        choice.memory = "8 GB"
        choice.filesystemMode = .direct
        choice.keepRunning = true
        #expect(choice.onPlace == choice)
        choice.placeId = "one"
        let sent = choice.onPlace
        #expect(sent.cpus == nil && sent.memory == nil && sent.filesystemMode == nil)
        #expect(sent.keepRunning == nil && sent.placeId == "one")
    }

    @Test func aRunOnThisMacHasNoNotice() { #expect(kinds(run(.running, nil)).isEmpty) }

    @Test func theMostImportantNoticeStandsFirst() {
        var state = place(folder: RunFolderState(path: "/p/shop", conflicts: ["a"]))
        state.logFault = "Record 7 is missing."
        state.standbySince = EpochMicroseconds(1_767_350_000_000_000)
        state.line = false
        state.away = "No answer."
        state.terminal = "Broken."
        #expect(kinds(run(.running, state)) == [.log, .folder, .standby, .away])
        state.standbySince = nil
        state.away = nil
        #expect(kinds(run(.running, state)) == [.log, .folder, .line, .terminal])
    }

    @Test func aFolderIsChosenWhileTheRunGoesAndPutBackAfterIt() {
        let waits = place(folder: RunFolderState(path: "/p/shop", conflicts: ["a"]))
        #expect(kinds(run(.running, waits)) == [.folder])
        #expect(kinds(run(.completed, waits)) == [.undo])
        let worked = place(folder: RunFolderState(path: "/p/shop", fromRun: 1))
        #expect(kinds(run(.running, worked)).isEmpty)
        #expect(RunPlaceText.notices(run(.completed, worked))[0].message.hasPrefix("1 file came"))
        #expect(kinds(run(.completed, place(folder: RunFolderState(path: "/p/shop")))).isEmpty)
    }

    @Test func aLowerLevelThanAskedIsNamed() {
        #expect(RunPlaceText.caption(place()) == "Team, virtual machine")
        #expect(
            RunPlaceText.caption(place(level: .sandbox)) == "Team, sandbox, asked: virtual machine")
    }

    @Test func theEnvironmentNamesTheCluster() {
        var state = place(folder: RunFolderState(path: "/p/shop", files: 3, fromRun: 1, toRun: 2))
        state.signIn = "API key"
        let lines = RunEnvironmentText.lines(run: run(.running, state), machine: "Mac", head: nil)
        #expect(
            lines[0]
                == EnvironmentLine(
                    key: "Machine", value: "Team", detail: "virtual machine", help: nil))
        #expect(
            lines.first { $0.key == "Files" }?.detail == "3 files, 2 sent, 1 came back")
        #expect(lines.first { $0.key == "Sign-in" }?.value == "API key")
    }

    @Test func aChoiceSendsItsPathsAndNeverAnUndo() async {
        let client = FakePlaces()
        let model = RunFolderModel(runId: "run_1", client: client)
        await model.take(.takeRun, ["a", "b"])
        await model.take(.takeMac, [])
        await model.take(.undo, ["a"])
        #expect(
            client.folderRequests
                == [RunFolderRequest(runId: "run_1", action: .takeRun, paths: ["a", "b"])])
    }

    @Test func anUndoNamesWhatStayed() async {
        let clean = RunFolderModel(runId: "run_1", client: FakePlaces())
        await clean.undo()
        #expect(clean.resultText == "Your folder is as it was before the run.")
        let many = RunFolderModel(
            runId: "run_1", client: FakePlaces(kept: (1...7).map { "f\($0)" }))
        await many.undo()
        #expect(many.resultText?.hasSuffix("f1, f2, f3, f4, f5 and 2 more.") == true)
        let refused = RunFolderModel(
            runId: "run_1",
            client: FakePlaces(fault: AviaryError(.invalidState, message: "Stop the run first.")))
        await refused.undo()
        #expect(refused.resultText == nil && refused.errorText?.contains("Stop the run") == true)
    }
}
