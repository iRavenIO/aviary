import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

/// Holds a call until the test opens it.
actor BuildGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        for waiter in waiters { waiter.resume() }
        waiters = []
    }
}

private func base(_ state: BaseImageState?, version: Int = 3) -> ImageSummary {
    ImageSummary(
        kind: .base, agentId: "claude-code", version: version,
        status: state == .missing ? .missing : .ready, baseState: state)
}

private func build(_ id: String, _ state: BuildState, step: String? = nil) -> BuildSummary {
    BuildSummary(
        id: id, kind: .base, agentId: "claude-code", trigger: .manual, state: state,
        failedStep: step)
}

private func chunk(_ id: String, _ text: String, next: Int, ended: Bool) -> BuildLogChunk {
    BuildLogChunk(buildId: id, bytes: Data(text.utf8), nextOffset: next, ended: ended)
}

/// Ruling K2 of the wave 11 plan of M5: the app builds the base image through the daemon.
@MainActor
@Suite struct BaseBuildTests {
    @Test func theButtonBuildsThroughTheDaemonWhileARunIsActive() async {
        let client = FakeClient()
        client.runs = [run("r1", .running, started: 1)]
        client.images = [base(.current)]
        client.baseBuildReply = .success(
            BuildStartReply(build: build("b1", .running), joined: false))
        client.buildLogByOffset = [
            "b1": [
                0: chunk("b1", "one\ntw", next: 6, ended: false),
                6: chunk("b1", "o\r\nthree", next: 14, ended: true),
            ]
        ]
        client.baseBuilds = [build("b1", .succeeded)]
        let model = makeModel(FakeSupervisor(), client)
        await model.start()
        #expect(model.activeRunCount == 1)
        #expect(model.baseState == .current)
        await model.buildBase()
        #expect(client.baseBuildCalls == ["claude-code"])
        #expect(model.buildLog == ["one", "two", "three"])
        #expect(model.baseBuild?.state == .succeeded)
        #expect(!model.isBuilding)
        #expect(model.baseBuildError == nil)
        #expect(model.service.isRunning)
        #expect(BaseBuildText.ended(model.baseBuild!) == "The last build finished.")
        await model.shutdown()
    }

    @Test func aRefusalShowsTheDaemonsSentence() async {
        let client = FakeClient()
        client.images = [base(.current)]
        let sentence = "The base image needs 4 GB of memory and only 2 GB are free. Stop a run."
        client.baseBuildReply = .failure(AviaryError(.capacity, message: sentence))
        let model = makeModel(FakeSupervisor(), client)
        await model.start()
        await model.buildBase()
        #expect(model.baseBuildError == sentence)
        #expect(!model.isBuilding)
        #expect(model.baseBuild == nil)
        await model.shutdown()
    }

    @Test func nothingToBuildShowsTheDaemonsReason() async {
        let client = FakeClient()
        client.images = [base(.current)]
        client.baseBuildReply = .success(BuildStartReply(nothingBuilt: "The base is up to date."))
        let model = makeModel(FakeSupervisor(), client)
        await model.start()
        await model.buildBase()
        #expect(model.baseBuildError == "The base is up to date.")
        await model.shutdown()
    }

    @Test func aMissingBaseStartsOneBuildByItself() async {
        let client = FakeClient()
        client.images = [base(.missing, version: 0)]
        client.baseBuildReply = .success(
            BuildStartReply(build: build("b1", .running), joined: false))
        client.buildLog = ["b1": chunk("b1", "done\n", next: 5, ended: true)]
        client.baseBuilds = [build("b1", .succeeded)]
        let gate = BuildGate()
        client.onBuildBase = { await gate.wait() }
        client.onReadLog = { [client] _, _ in client.images = [base(.current)] }
        let model = makeModel(FakeSupervisor(), client)
        await model.start()
        for _ in 0..<200 where client.baseBuildCalls.isEmpty { await Task.yield() }
        #expect(client.baseBuildCalls == ["claude-code"])
        #expect(model.isBuilding)
        #expect(model.baseState == .building)
        #expect(model.automaticBuildReason == .missing)
        #expect(
            model.automaticBuildReason.map(BaseBuildText.automatic)
                == "Building by itself: the base image is missing.")
        await gate.open()
        await model.waitForBaseBuild()
        #expect(model.baseState == .current)
        #expect(model.automaticBuildReason == nil)
        await model.refresh()
        await model.waitForBaseBuild()
        #expect(client.baseBuildCalls.count == 1)
        await model.shutdown()
    }

    @Test func anOutOfDateBaseStartsByItselfAndSaysWhy() async {
        let client = FakeClient()
        client.images = [base(.outOfDate)]
        client.baseBuildReply = .success(
            BuildStartReply(build: build("b1", .running), joined: false))
        client.buildLog = ["b1": chunk("b1", "", next: 0, ended: false)]
        let model = makeModel(FakeSupervisor(), client)
        await model.start()
        for _ in 0..<200 where model.baseBuild == nil { await Task.yield() }
        #expect(model.automaticBuildReason == .outOfDate)
        #expect(
            BaseBuildText.automatic(.outOfDate)
                == "Building by itself: the base image is out of date.")
        await model.shutdown()
    }

    @Test func aRefusedAutomaticBuildIsNotRepeatedUntilTheButton() async {
        let client = FakeClient()
        client.images = [base(.outOfDate)]
        client.baseBuildReply = .failure(
            AviaryError(.capacity, message: "Less than 20 GB would be free after the build."))
        let model = makeModel(FakeSupervisor(), client)
        await model.start()
        await model.waitForBaseBuild()
        #expect(client.baseBuildCalls.count == 1)
        #expect(model.baseBuildError == "Less than 20 GB would be free after the build.")
        await model.refresh()
        await model.refresh()
        await model.waitForBaseBuild()
        #expect(client.baseBuildCalls.count == 1)
        await model.buildBase()
        #expect(client.baseBuildCalls.count == 2)
        await model.shutdown()
    }

    @Test func aFailedAutomaticBuildIsNotRepeated() async {
        let client = FakeClient()
        client.images = [base(.missing, version: 0)]
        client.baseBuildReply = .success(
            BuildStartReply(build: build("b1", .running), joined: false))
        client.buildLog = ["b1": chunk("b1", "step 3 broke\n", next: 13, ended: true)]
        client.baseBuilds = [build("b1", .failed, step: "packages")]
        let model = makeModel(FakeSupervisor(), client)
        await model.start()
        await model.waitForBaseBuild()
        #expect(model.baseBuild?.state == .failed)
        #expect(
            BaseBuildText.ended(model.baseBuild!) == "The last build failed at the step packages.")
        await model.refresh()
        await model.waitForBaseBuild()
        #expect(client.baseBuildCalls.count == 1)
        await model.shutdown()
    }

    @Test func aRunningBuildIsJoinedWithItsLog() async {
        let client = FakeClient()
        client.images = [base(.building)]
        client.baseBuilds = [build("b9", .running)]
        client.buildLogByOffset = [
            "b9": [
                0: chunk("b9", "\u{1B}[32mfetching\u{1B}[0m\n", next: 18, ended: false),
                18: chunk("b9", "", next: 18, ended: false),
            ]
        ]
        let model = makeModel(FakeSupervisor(), client)
        await model.start()
        for _ in 0..<200 where model.buildLog.isEmpty { await Task.yield() }
        #expect(model.isBuilding)
        #expect(model.baseBuild?.id == "b9")
        #expect(model.buildLog == ["fetching"])
        #expect(model.automaticBuildReason == nil)
        #expect(client.baseBuildCalls.isEmpty)
        await model.shutdown()
    }

    @Test func theButtonJoinsARunningBuild() async {
        let client = FakeClient()
        client.images = [base(.current)]
        client.baseBuildReply = .success(
            BuildStartReply(build: build("b2", .running), joined: true))
        client.buildLog = ["b2": chunk("b2", "x\n", next: 2, ended: true)]
        client.baseBuilds = [build("b2", .succeeded)]
        let model = makeModel(FakeSupervisor(), client)
        await model.start()
        await model.buildBase()
        #expect(model.buildLog == ["x"])
        #expect(model.baseBuild?.id == "b2")
        await model.shutdown()
    }

    @Test func theLogKeepsTheLast500Lines() async {
        let client = FakeClient()
        client.images = [base(.current)]
        client.baseBuildReply = .success(
            BuildStartReply(build: build("b1", .running), joined: false))
        let text = (1...730).map { "line \($0)\n" }.joined()
        client.buildLog = ["b1": chunk("b1", text, next: text.utf8.count, ended: true)]
        client.baseBuilds = [build("b1", .succeeded)]
        let model = makeModel(FakeSupervisor(), client)
        await model.start()
        await model.buildBase()
        #expect(model.buildLog.count == 500)
        #expect(model.buildLog.first == "line 231")
        #expect(model.buildLog.last == "line 730")
        await model.shutdown()
    }

    @Test func noBaseStateStartsNothing() async {
        let client = FakeClient()
        client.images = [
            ImageSummary(kind: .base, agentId: "claude-code", version: 0, status: .missing)
        ]
        let model = makeModel(FakeSupervisor(), client)
        await model.start()
        await model.waitForBaseBuild()
        #expect(client.baseBuildCalls.isEmpty)
        #expect(model.baseState == nil)
        await model.shutdown()
    }

    @Test func theWords() {
        #expect(BaseBuildText.words(.missing) == "Not built")
        #expect(BaseBuildText.words(.current) == "Up to date")
        #expect(BaseBuildText.words(.outOfDate) == "Out of date")
        #expect(BaseBuildText.words(.building) == "Building")
        #expect(BaseBuildText.ended(build("b", .cancelled)) == "The last build was cancelled.")
        #expect(BaseBuildText.ended(build("b", .failed)) == "The last build failed.")
    }

    @Test func logLinesJoinPiecesAndDropControlCharacters() {
        var lines = BuildLogLines()
        #expect(lines.add(Data("a\r".utf8)) == ["a"])
        #expect(lines.add(Data("\nb\u{07}\tc".utf8)).isEmpty)
        #expect(lines.add(Data("\u{1B}]x\n".utf8)) == ["b\tcx"])
        #expect(lines.finish() == nil)
        #expect(lines.add(Data("tail".utf8)).isEmpty)
        #expect(lines.finish() == "tail")
    }
}
