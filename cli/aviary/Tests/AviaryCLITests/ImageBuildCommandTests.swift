import AviaryKit
import Foundation
import Synchronization
import Testing

@testable import aviary

/// `aviary image build` against the fake daemon.
@Suite(.serialized) struct ImageBuildCommandTests {
    private func start(
        _ world: RunWorld, state: BuildState = .running, joined: Bool = false,
        final: BuildState? = nil, failedStep: String? = nil, log: String = "", ended: Bool = true
    ) {
        let id = ImageFixtures.buildId
        world.daemon.state.withLock {
            $0.buildStart = BuildStartReply(
                build: ImageFixtures.build(id, state: state), joined: joined)
            $0.builds = [ImageFixtures.build(id, state: final ?? state, failedStep: failedStep)]
            $0.buildLogs[id] = Data(log.utf8)
            if ended { $0.endedBuilds = [id] }
        }
    }

    @Test func parsesTheAgentOption() throws {
        let command = try AviaryCommand.parseAsRoot(["image", "build", "--agent", "claude-code"])
        #expect((command as? ImageBuildCommand)?.agent == "claude-code")
    }

    @Test func aSuccessfulBuildPrintsItsLogAndExits0() async throws {
        let world = try RunWorld()
        start(world, final: .succeeded, log: "step 1\nstep 2\n")
        #expect(try await world.image(["build"]) == 0)
        #expect(world.stdout == "step 1\nstep 2\n")
        let asked = world.daemon.state.withLock { $0.imageRequests }
        #expect(asked == [ImageRequest(projectRoot: world.project, agentId: "claude-code")])
        #expect(world.daemon.state.withLock { $0.cancelled }.isEmpty)
    }

    /// Work plan T.9: the daemon builds a missing base first; the command follows it and then
    /// asks for the project's own image. A failed base build ends the command.
    @Test(arguments: [BuildState.succeeded, .failed])
    func aMissingBaseIsBuiltFirst(baseEnd: BuildState) async throws {
        let world = try RunWorld()
        let base = BuildSummary(
            id: ImageFixtures.buildId, kind: .base, agentId: "claude-code", trigger: .manual,
            state: baseEnd, failedStep: baseEnd == .failed ? "fetch" : nil)
        let project = ImageFixtures.build(ImageFixtures.newerId, state: .succeeded)
        world.daemon.state.withLock {
            $0.buildStart = BuildStartReply(build: base, joined: false)
            $0.laterBuildStarts = [BuildStartReply(build: project, joined: false)]
            $0.builds = [base, project]
            $0.buildLogs = [base.id: Data("base\n".utf8), project.id: Data("project\n".utf8)]
            $0.endedBuilds = [base.id, project.id]
        }
        let status = try await world.image(["build"])
        #expect(status == (baseEnd == .succeeded ? 0 : 69))
        #expect(world.stdout == (baseEnd == .succeeded ? "base\nproject\n" : "base\n"))
        #expect(world.stderr.contains("The base image of claude-code is missing"))
    }

    @Test func aFailedBuildExits69AndNamesTheStep() async throws {
        let world = try RunWorld()
        start(world, final: .failed, failedStep: "npm install", log: "boom\n")
        #expect(try await world.image(["build"]) == 69)
        #expect(world.stderr.contains("failed at step \"npm install\""))
    }

    @Test func aBuildThatCouldNotStartKeepsTheErrorStatus() async throws {
        let world = try RunWorld()
        world.daemon.state.withLock {
            $0.imageError = AviaryError(.configInvalid, message: "bad image.steps")
        }
        #expect(try await world.image(["build"]) == 78)
        #expect(world.stderr.contains("bad image.steps"))
    }

    @Test func aRequestForARunningBuildJoinsItAndSaysSo() async throws {
        let world = try RunWorld()
        start(world, joined: true, final: .succeeded, log: "x\n")
        #expect(try await world.image(["build"]) == 0)
        #expect(world.stderr.contains("already running"))
        #expect(world.stderr.contains(ImageFixtures.buildId))
    }

    @Test func aLogLineWithEscapeSequencesIsPrintedSafe() async throws {
        let world = try RunWorld()
        start(world, final: .succeeded, log: "ok\u{1B}[31m red\u{1B}[0m\n\u{1B}]0;x\u{07}end\n")
        #expect(try await world.image(["build"]) == 0)
        #expect(world.stdout == "ok red\nend\n")
    }

    @Test func aRefusedAgentIsAUsageErrorBeforeTheDaemon() async throws {
        let world = try RunWorld()
        #expect(try await world.image(["build", "--agent", "other"]) == 64)
        #expect(world.daemon.state.withLock { $0.imageRequests }.isEmpty)
    }

    @Test(arguments: [SessionSignal.interrupt, .terminate, .hangUp])
    func aSignalSendsOneCancelAndExits130(signal: SessionSignal) async throws {
        let world = try RunWorld()
        // The build never ends by itself.
        start(world, log: "working\n", ended: false)
        let source = FakeSignalSource()
        let task = Task { try await world.image(["build"], signals: source) }
        // Wait until the log has been read once, so the command is following.
        let end = Date(timeIntervalSinceNow: 10)
        while world.daemon.state.withLock({ $0.logReads }).isEmpty && Date() < end {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        source.send(signal)
        #expect(try await task.value == 130)
        #expect(world.daemon.state.withLock { $0.cancelled } == [ImageFixtures.buildId])
    }

    /// A run waits for the build, so the cancel leaves it running and the command says so.
    @Test func aCancelOfABuildARunWaitsForSaysItGoesOn() async throws {
        let world = try RunWorld()
        start(world, log: "working\n", ended: false)
        world.daemon.state.withLock { $0.cancelKeptForRun = true }
        let source = FakeSignalSource()
        let task = Task { try await world.image(["build"], signals: source) }
        let end = Date(timeIntervalSinceNow: 10)
        while world.daemon.state.withLock({ $0.logReads }).isEmpty && Date() < end {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        source.send(.interrupt)
        #expect(try await task.value == 130)
        #expect(world.stderr.contains("the build goes on for a run"))
    }

    /// C-1, negative: a cancel that stopped the build does not claim it goes on.
    @Test func aCancelThatStopsTheBuildDoesNotSayItGoesOn() async throws {
        let world = try RunWorld()
        start(world, log: "working\n", ended: false)
        let source = FakeSignalSource()
        let task = Task { try await world.image(["build"], signals: source) }
        let end = Date(timeIntervalSinceNow: 10)
        while world.daemon.state.withLock({ $0.logReads }).isEmpty && Date() < end {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        source.send(.interrupt)
        #expect(try await task.value == 130)
        #expect(!world.stderr.contains("goes on"))
    }

    /// Nothing to build is a reply, printed clean, and exits 0.
    @Test func nothingToBuildPrintsWhyAndExits0() async throws {
        let world = try RunWorld()
        world.daemon.state.withLock {
            $0.buildStart = BuildStartReply(
                nothingBuilt: "Version 3 is current.\u{1B}]0;title\u{07} Nothing was built.")
        }
        #expect(try await world.image(["build"]) == 0)
        #expect(world.stdout == "Version 3 is current. Nothing was built.\n")
        #expect(world.daemon.state.withLock { $0.logReads }.isEmpty)
        #expect(world.daemon.state.withLock { $0.cancelled }.isEmpty)
    }

    /// Pieces larger than half the limit are read at once, with no pause between them.
    @Test func aLongLogIsReadWithoutAPauseBetweenLargePieces() async throws {
        let world = try RunWorld()
        start(world, final: .succeeded, log: ImageFixtures.longLog)
        world.daemon.state.withLock { $0.logChunkBytes = ImageFixtures.cutPiece }
        let start = Date()
        #expect(try await world.image(["build"], pollInterval: 120) == 0)
        #expect(Date().timeIntervalSince(start) < 100)
        #expect(world.stdout == ImageFixtures.longLog)
    }

    /// C-9, negative: a small piece of a build still running is followed by a pause.
    @Test func aSmallPieceIsFollowedByAPause() async throws {
        let world = try RunWorld()
        start(world, final: .succeeded, log: "one\n", ended: false)
        let id = ImageFixtures.buildId
        let task = Task { try await world.image(["build"], pollInterval: 0.3) }
        let end = Date(timeIntervalSinceNow: 10)
        while world.daemon.state.withLock({ $0.logReads }).isEmpty && Date() < end {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        try await Task.sleep(nanoseconds: 100_000_000)
        let reads = world.daemon.state.withLock { $0.logReads.count }
        world.daemon.state.withLock { $0.endedBuilds = [id] }
        #expect(try await task.value == 0)
        #expect(reads == 1)
    }

    @Test func aWindowChangeDoesNotStopTheBuild() async throws {
        let world = try RunWorld()
        start(world, log: "working\n", ended: false)
        let source = FakeSignalSource()
        let task = Task { try await world.image(["build"], signals: source) }
        let end = Date(timeIntervalSinceNow: 10)
        while world.daemon.state.withLock({ $0.logReads }).isEmpty && Date() < end {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        source.send(.windowChange)
        try await Task.sleep(nanoseconds: 100_000_000)
        #expect(world.daemon.state.withLock { $0.cancelled }.isEmpty)
        let id = ImageFixtures.buildId
        world.daemon.state.withLock {
            $0.builds = [ImageFixtures.build(id, state: .succeeded)]
            $0.endedBuilds = [id]
        }
        #expect(try await task.value == 0)
    }

    @Test func aDaemonThatCannotStartGives75() async throws {
        let world = try RunWorld()
        #expect(try await world.image(["build"], reachable: false) == 75)
        #expect(world.daemon.state.withLock { $0.imageRequests }.isEmpty)
    }
}
