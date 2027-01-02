import AviaryImages
import AviaryKit
import AviaryStorage
import AviaryTestSupport
import Foundation
import GRDB
import Synchronization
import Testing

@testable import aviaryd

/// The image builds of `serve` over a fake engine: a real database and data folder
/// in a temporary folder, and fake builds that share one `BuildQueue`. No VM, no real build.
@Suite struct LiveImageServicesTests {
    static let root = "/Users/someone/project"
    static let projectId = "proj_demo"
    static let agent = "claude-code"

    /// Builds that take a slot of one shared queue, as the driver's do, and run until the test
    /// lets them end or their task is cancelled.
    final class FakeEngine: ServeImageEngine {
        let database: AviaryDatabase
        let queue = BuildQueue()
        let launches = Mutex(0)
        let released = Mutex<Set<String>>([])
        let nothing = Mutex<String?>(nil)
        /// While true, the project's image cannot be resolved: its base is missing.
        let baseIsMissing = Mutex(false)
        let ids = ULIDGenerator()
        /// While true, a launch waits before it makes its row: the build is still starting.
        let held = Mutex(false)
        /// While true, a build ignores a cancel and runs until it is released. It then ends
        /// as cancelled if its task was cancelled, as a real build does.
        let stubborn = Mutex(false)

        init(database: AviaryDatabase) { self.database = database }

        func projectId(root: String) throws(AviaryError) -> String {
            guard root == LiveImageServicesTests.root else {
                throw AviaryError(.notFound, message: "No project is recorded for this folder.")
            }
            return LiveImageServicesTests.projectId
        }

        func launchProject(projectId: String, agentId: String) async throws(AviaryError)
            -> BuildLaunch
        {
            if baseIsMissing.withLock({ $0 }) {
                throw AviaryError(.imageMissing, message: "The base image is missing.")
            }
            if let message = nothing.withLock({ $0 }) { return .nothingToBuild(message) }
            return try await launch(
                .project(projectId: projectId, agentId: agentId, guest: .linux))
        }

        func launchBase(agentId: String, baseDefinition: String, trigger: BuildTrigger)
            async throws(AviaryError) -> BuildLaunch
        {
            try await launch(
                .base(baseDefinition: baseDefinition, agentId: agentId, guest: .linux),
                trigger: trigger)
        }

        func statusInputs(root: String, agentId: String) async throws(AviaryError)
            -> (currentKey: String?, maxAgeDays: Int)
        {
            (nil, 14)
        }

        func release(_ id: BuildID) { released.withLock { _ = $0.insert(id.rawValue) } }

        private func launch(_ line: ImageLine, trigger: BuildTrigger = .manual)
            async throws(AviaryError) -> BuildLaunch
        {
            launches.withLock { $0 += 1 }
            while held.withLock({ $0 }) { await steadyPause(.milliseconds(5)) }
            let id = BuildID(generator: ids)
            let row = ImageBuild(
                id: id.rawValue, kind: line.kind, projectId: line.projectId,
                agentId: line.agentId, baseDefinition: line.baseDefinition, trigger: trigger,
                state: .queued)
            try await write { try row.insert($0) }
            let task = Task { () -> Result<BuildReport, AviaryError> in
                .success(await self.run(id))
            }
            return .started(LaunchedBuild(id: id, task: task))
        }

        private func run(_ id: BuildID) async -> BuildReport {
            if stubborn.withLock({ $0 }) {
                // A detached task does not see the cancel.
                await Task.detached {
                    while !self.released.withLock({ $0.contains(id.rawValue) }) {
                        await steadyPause(.milliseconds(5))
                    }
                }.value
                return await end(id, Task.isCancelled ? .cancelled : .succeeded)
            }
            guard await queue.acquire() else { return await end(id, .cancelled) }
            defer { Task { await self.queue.release() } }
            try? await setState(id, .running)
            while !released.withLock({ $0.contains(id.rawValue) }) {
                do {
                    try await Task.sleep(for: .milliseconds(5))
                } catch {
                    return await end(id, .cancelled)
                }
            }
            return await end(id, .succeeded)
        }

        private func end(_ id: BuildID, _ state: BuildState) async -> BuildReport {
            // A cancelled task cannot write, as in the driver: the end is written apart.
            await Task.detached { try? await self.setState(id, state) }.value
            return BuildReport(
                buildId: id, outcome: state == .succeeded ? .built : .cancelled,
                message: state == .succeeded ? nil : "The build was cancelled.")
        }

        func setState(_ id: BuildID, _ state: BuildState) async throws(AviaryError) {
            try await write { db in
                guard var row = try db.imageBuild(id: id.rawValue) else { return }
                row.state = state
                try row.update(db)
            }
        }

        func write(_ body: @escaping @Sendable (GRDB.Database) throws -> Void)
            async throws(AviaryError)
        {
            do {
                try await database.write(body)
            } catch {
                throw AviaryError(.internal, message: "\(error)")
            }
        }
    }

    struct Setup {
        let home: URL
        let folder: DataFolder
        let database: AviaryDatabase
        let engine: FakeEngine
        let images: LiveImageBuilds

        init(closeLimit: Duration = LiveImageBuilds.closeWait) throws {
            home = FileManager.default.temporaryDirectory.appendingPathComponent(
                "aviary-image-builds-" + UUID().uuidString.lowercased(), isDirectory: true)
            folder = try DataFolder.open(home: home, storageRoot: home.path + "/data")
            database = try AviaryDatabase(folder: folder)
            engine = FakeEngine(database: database)
            images = LiveImageBuilds(
                engine: engine, database: database, folder: folder, closeLimit: closeLimit)
        }

        func remove() async {
            await images.close()
            try? await database.close()
            try? FileManager.default.removeItem(at: home)
        }

        var request: ImageRequest {
            ImageRequest(
                projectRoot: LiveImageServicesTests.root, agentId: LiveImageServicesTests.agent)
        }

        func state(_ id: String) async throws -> BuildState? {
            try await database.read { try $0.imageBuild(id: id)?.state }
        }

        /// Waits until build `id` is in `state`, at most 5 seconds.
        func until(_ id: String, is state: BuildState) async throws -> Bool {
            for _ in 0..<1000 {
                if try await self.state(id) == state { return true }
                try await Task.sleep(for: .milliseconds(5))
            }
            return false
        }

        /// Writes `text` as the live log of build `id`.
        func writeLive(_ id: String, _ text: String) throws {
            let build = folder.buildFolder(BuildID(rawValue: id)!)
            try FileManager.default.createDirectory(at: build, withIntermediateDirectories: true)
            try Data(text.utf8).write(to: build.appendingPathComponent(BuildLog.fileName))
        }

        /// Ends build `id` as the driver does: the live folder goes, the log is stored.
        func endWithStoredLog(_ id: String, _ text: String) async throws {
            let hash = try BlobStore(folder: folder).put(Data(text.utf8))
            try? FileManager.default.removeItem(at: folder.buildFolder(BuildID(rawValue: id)!))
            try await database.write { db in
                var row = try db.imageBuild(id: id)!
                row.state = .succeeded
                row.logBlob = hash
                try row.update(db)
            }
        }

        /// A build row of the project's line, without a task: one this test drives by hand.
        func insertRow(_ state: BuildState) async throws -> BuildID {
            let id = BuildID(generator: ULIDGenerator())
            let row = ImageBuild(
                id: id.rawValue, kind: .project, projectId: LiveImageServicesTests.projectId,
                agentId: LiveImageServicesTests.agent, trigger: .manual, state: state)
            try await database.write { try row.insert($0) }
            return id
        }
    }

    // MARK: Join

    @Test func aSecondRequestJoinsTheFirst() async throws {
        let setup = try Setup()
        async let first = setup.images.buildImage(setup.request)
        async let second = setup.images.buildImage(setup.request)
        let (a, b) = try await (first, second)
        let third = try await setup.images.buildImage(setup.request)
        let launches = setup.engine.launches.withLock { $0 }
        await setup.remove()
        #expect(a.build!.id == b.build!.id)
        #expect(a.build!.id == third.build!.id)
        #expect([a.joined, b.joined].sorted { !$0 && $1 } == [false, true])
        #expect(third.joined)
        #expect(launches == 1)
    }

    @Test func aRunJoinsTheBuildAClientAskedFor() async throws {
        let setup = try Setup()
        let started = try await setup.images.buildImage(setup.request)
        let images = setup.images
        let run = Task { () async -> AviaryError? in
            do throws(AviaryError) {
                try await images.buildForRun(
                    projectId: Self.projectId, agentId: Self.agent, progress: { _ in })
                return nil
            } catch {
                return error
            }
        }
        #expect(await runsWait(images, started.build!.id))
        setup.engine.release(BuildID(rawValue: started.build!.id)!)
        let failure = await run.value
        let launches = setup.engine.launches.withLock { $0 }
        let state = try await setup.state(started.build!.id)
        await setup.remove()
        #expect(launches == 1)
        #expect(failure == nil)
        #expect(state == .succeeded)
    }

    @Test func aRunThatStopsLeavesABuildAClientAskedFor() async throws {
        let setup = try Setup()
        let started = try await setup.images.buildImage(setup.request)
        let images = setup.images
        let run = Task { () async -> AviaryError? in
            do throws(AviaryError) {
                try await images.buildForRun(
                    projectId: Self.projectId, agentId: Self.agent, progress: { _ in })
                return nil
            } catch {
                return error
            }
        }
        #expect(await runsWait(images, started.build!.id))
        run.cancel()
        let failure = await run.value
        try await Task.sleep(for: .milliseconds(30))
        let state = try await setup.state(started.build!.id)
        await setup.remove()
        #expect(failure != nil)
        #expect(state == .running)
    }

    @Test func aRunThatStopsCancelsTheBuildOnlyItAskedFor() async throws {
        let setup = try Setup()
        let images = setup.images
        let run = Task { () async -> AviaryError? in
            do throws(AviaryError) {
                try await images.buildForRun(
                    projectId: Self.projectId, agentId: Self.agent, progress: { _ in })
                return nil
            } catch {
                return error
            }
        }
        _ = try await buildARunWaitsFor(images)
        let builds = try await setup.images.list(BuildListRequest())
        run.cancel()
        _ = await run.value
        let ended = try await setup.until(builds.first?.id ?? "", is: .cancelled)
        await setup.remove()
        #expect(builds.count == 1)
        #expect(ended)
    }

    /// Nothing to build is a reply with no build and the sentence.
    /// `aviary image build` with a missing base builds the base, as a run does.
    @Test func buildImageBuildsAMissingBase() async throws {
        let setup = try Setup()
        setup.engine.baseIsMissing.withLock { $0 = true }
        let reply = try await setup.images.buildImage(setup.request)
        let again = try await setup.images.buildBase(BuildBaseRequest(agentId: Self.agent))
        await setup.remove()
        #expect(reply.build?.kind == .base)
        #expect(reply.build?.agentId == Self.agent)
        #expect(reply.build?.baseDefinition == EffectiveImage.linuxBase)
        #expect(reply.build?.trigger == .manual)
        #expect(again.joined, "it is the one build of that base line")
        #expect(again.build?.id == reply.build?.id)
    }

    @Test func nothingToBuildIsAReplyThatSaysWhy() async throws {
        let setup = try Setup()
        setup.engine.nothing.withLock { $0 = "Version 3 is current. Nothing was built." }
        let reply = try await setup.images.buildImage(setup.request)
        // The line is free again: the next request is answered the same way.
        let again = try await setup.images.buildImage(setup.request)
        let rows = try await setup.images.list(BuildListRequest())
        await setup.remove()
        #expect(reply.build == nil)
        #expect(!reply.joined)
        #expect(reply.nothingBuilt == "Version 3 is current. Nothing was built.")
        #expect(again.nothingBuilt != nil && !again.joined)
        #expect(rows.isEmpty)
    }

    // MARK: Cancel and runs

    /// A run joins a build a client asked for. The client's cancel leaves it, says so, and
    /// the run gets its image.
    @Test func aClientCancelLeavesABuildARunWaitsFor() async throws {
        let setup = try Setup()
        let started = try await setup.images.buildImage(setup.request)
        let id = BuildID(rawValue: started.build!.id)!
        let run = runTask(setup.images)
        #expect(await runsWait(setup.images, id.rawValue))
        let reply = try await setup.images.cancel(id)
        try await Task.sleep(for: .milliseconds(30))
        let afterCancel = try await setup.state(id.rawValue)
        setup.engine.release(id)
        let failure = await run.value
        let final = try await setup.state(id.rawValue)
        await setup.remove()
        #expect(reply.keptForRun == true)
        #expect(!reply.hasEnded)
        #expect(afterCancel == .running)
        #expect(failure == nil)
        #expect(final == .succeeded)
    }

    /// A run started the build. A client's cancel leaves it; once the run stops, nobody
    /// waits and the build is cancelled.
    @Test func aClientCancelLeavesABuildARunStarted() async throws {
        let setup = try Setup()
        let run = runTask(setup.images)
        let id = try await buildARunWaitsFor(setup.images)
        let reply = try await setup.images.cancel(id)
        let afterCancel = try await setup.state(id.rawValue)
        run.cancel()
        _ = await run.value
        let ended = try await setup.until(id.rawValue, is: .cancelled)
        await setup.remove()
        #expect(reply.keptForRun == true)
        #expect(afterCancel == .running)
        #expect(ended)
    }

    /// Negative: a cancel while only clients follow stops the build for all of them.
    @Test func aCancelWhileOnlyClientsFollowStopsTheBuild() async throws {
        let setup = try Setup()
        let first = try await setup.images.buildImage(setup.request)
        let second = try await setup.images.buildImage(setup.request)
        let id = BuildID(rawValue: first.build!.id)!
        #expect(try await setup.until(id.rawValue, is: .running))
        let reply = try await setup.images.cancel(id)
        await setup.remove()
        #expect(second.joined)
        #expect(reply.keptForRun == nil)
        #expect(reply.state == .cancelled)
    }

    /// Negative: a run that stopped waiting no longer keeps the build from a client's cancel.
    @Test func aRunThatLeftNoLongerKeepsTheBuild() async throws {
        let setup = try Setup()
        let started = try await setup.images.buildImage(setup.request)
        let id = BuildID(rawValue: started.build!.id)!
        let run = runTask(setup.images)
        #expect(await runsWait(setup.images, id.rawValue))
        run.cancel()
        _ = await run.value
        // The run leaves the build in a task of its own; the cancel must come after that.
        #expect(await runsWait(setup.images, id.rawValue, count: 0))
        let reply = try await setup.images.cancel(id)
        await setup.remove()
        #expect(reply.keptForRun == nil)
        #expect(reply.state == .cancelled)
    }

    // MARK: Who still waits

    /// A client's cancel was refused because a run waits. That client has left, so when
    /// the run stops, nobody waits and the build is cancelled.
    @Test func aRefusedClientNoLongerWaitsOnceTheRunStops() async throws {
        let setup = try Setup()
        let started = try await setup.images.buildImage(setup.request)
        let id = BuildID(rawValue: started.build!.id)!
        let run = runTask(setup.images)
        #expect(await runsWait(setup.images, id.rawValue))
        let reply = try await setup.images.cancel(id)
        run.cancel()
        _ = await run.value
        let ended = try await setup.until(id.rawValue, is: .cancelled)
        await setup.remove()
        #expect(reply.keptForRun == true)
        #expect(ended)
    }

    /// Negative: two clients asked and one cancel was refused. The other client still waits,
    /// so the build goes on after the run stops.
    @Test func aSecondClientThatStillWaitsKeepsTheBuild() async throws {
        let setup = try Setup()
        let started = try await setup.images.buildImage(setup.request)
        _ = try await setup.images.buildImage(setup.request)
        let id = BuildID(rawValue: started.build!.id)!
        let run = runTask(setup.images)
        #expect(await runsWait(setup.images, id.rawValue))
        let reply = try await setup.images.cancel(id)
        run.cancel()
        _ = await run.value
        try await Task.sleep(for: .milliseconds(50))
        let state = try await setup.state(id.rawValue)
        await setup.remove()
        #expect(reply.keptForRun == true)
        #expect(state == .running)
    }

    /// Negative: a run started the build and a client that never asked cancels it. The refused
    /// cancel changes nothing: a client that asks after it still keeps the build when the run
    /// stops.
    @Test func aCancelByAClientThatNeverAskedChangesNothing() async throws {
        let setup = try Setup()
        let run = runTask(setup.images)
        let id = try await buildARunWaitsFor(setup.images)
        let reply = try await setup.images.cancel(id)
        let joined = try await setup.images.buildImage(setup.request)
        run.cancel()
        _ = await run.value
        try await Task.sleep(for: .milliseconds(50))
        let state = try await setup.state(id.rawValue)
        await setup.remove()
        #expect(reply.keptForRun == true)
        #expect(joined.joined)
        #expect(joined.build?.id == id.rawValue)
        #expect(state == .running)
    }

    /// A run that asks while the build is being cancelled does not join it. It waits for
    /// its end, starts a new build and gets its image.
    @Test func aRunDoesNotJoinABuildBeingCancelled() async throws {
        let setup = try Setup()
        setup.engine.stubborn.withLock { $0 = true }
        let images = setup.images
        let started = try await images.buildImage(setup.request)
        let first = BuildID(rawValue: started.build!.id)!
        let cancelling = Task { try await images.cancel(first) }
        // The run must ask after the cancel took hold; a fixed sleep did not promise that.
        #expect(await eventually { await images.registry.isCancelling(first) })
        let run = runTask(images)
        try await Task.sleep(for: .milliseconds(30))
        let launchesWhileCancelling = setup.engine.launches.withLock { $0 }
        setup.engine.stubborn.withLock { $0 = false }
        setup.engine.release(first)
        _ = try await cancelling.value
        var second: String?
        for _ in 0..<1000 where second == nil {
            second = try await images.list(BuildListRequest()).first { $0.id != first.rawValue }?.id
            if second == nil { try await Task.sleep(for: .milliseconds(5)) }
        }
        if let second { setup.engine.release(BuildID(rawValue: second)!) }
        let failure = await run.value
        let firstState = try await setup.state(first.rawValue)
        let secondState = try await setup.state(second ?? "")
        await setup.remove()
        #expect(launchesWhileCancelling == 1)
        #expect(second != nil)
        #expect(failure == nil)
        #expect(firstState == .cancelled)
        #expect(secondState == .succeeded)
    }

    /// Negative: a run that waits for a build being cancelled gets no build once `serve`
    /// closes in that window. New builds are still refused after `close`.
    @Test func aRunWaitingForACancelledBuildIsRefusedAfterClose() async throws {
        let setup = try Setup(closeLimit: .milliseconds(100))
        setup.engine.stubborn.withLock { $0 = true }
        let images = setup.images
        let started = try await images.buildImage(setup.request)
        let first = BuildID(rawValue: started.build!.id)!
        let cancelling = Task { try await images.cancel(first) }
        // The run must ask after the cancel took hold; a fixed sleep did not promise that.
        #expect(await eventually { await images.registry.isCancelling(first) })
        let run = runTask(images)
        try await Task.sleep(for: .milliseconds(30))
        await images.close()
        setup.engine.release(first)
        _ = try await cancelling.value
        let failure = await run.value
        let launches = setup.engine.launches.withLock { $0 }
        await setup.remove()
        #expect(failure?.code == .invalidState)
        #expect(launches == 1)
    }

    /// A run that waits for a build being cancelled stops waiting when its task is
    /// cancelled, while that build still runs. Negative: a second run that is not cancelled
    /// keeps waiting and starts a new build once the cancelled one ended.
    @Test func aCancelledRunStopsWaitingForABuildBeingCancelled() async throws {
        let setup = try Setup()
        setup.engine.stubborn.withLock { $0 = true }
        let images = setup.images
        let started = try await images.buildImage(setup.request)
        let first = BuildID(rawValue: started.build!.id)!
        let cancelling = Task { try await images.cancel(first) }
        // The run must ask after the cancel took hold; a fixed sleep did not promise that.
        #expect(await eventually { await images.registry.isCancelling(first) })
        let stopped = runTask(images)
        let other = runTask(images)
        try await Task.sleep(for: .milliseconds(30))
        stopped.cancel()
        // The first build never ends until it is released, so the wait must end by itself.
        let ended = await LiveImageBuilds.wait(for: stopped, upTo: .seconds(2))
        let stoppedFailure = ended ? await stopped.value : nil
        let firstStateWhileStopped = try await setup.state(first.rawValue)
        let launchesWhileCancelling = setup.engine.launches.withLock { $0 }
        setup.engine.stubborn.withLock { $0 = false }
        setup.engine.release(first)
        _ = try await cancelling.value
        var second: String?
        for _ in 0..<1000 where second == nil {
            second = try await images.list(BuildListRequest()).first { $0.id != first.rawValue }?.id
            if second == nil { try await Task.sleep(for: .milliseconds(5)) }
        }
        if let second { setup.engine.release(BuildID(rawValue: second)!) }
        let otherFailure = await other.value
        let secondState = try await setup.state(second ?? "")
        let launches = setup.engine.launches.withLock { $0 }
        await setup.remove()
        #expect(ended)
        #expect(stoppedFailure?.code == .invalidState)
        #expect(stoppedFailure?.message == ServeBuildRegistry.waitEnded.message)
        #expect(firstStateWhileStopped != .cancelled)
        #expect(launchesWhileCancelling == 1)
        #expect(otherFailure == nil)
        #expect(second != nil)
        #expect(secondState == .succeeded)
        #expect(launches == 2)
    }

    // MARK: Starting builds and the end of serve

    /// A client that joined a starting build gets an id that `cancel` finds at once.
    @Test func aJoinerOfAStartingBuildGetsAnIdCancelFinds() async throws {
        let setup = try Setup()
        setup.engine.held.withLock { $0 = true }
        let images = setup.images
        let request = setup.request
        let first = Task { try await images.buildImage(request) }
        #expect(await eventually { setup.engine.launches.withLock { $0 } == 1 })
        let joiner = Task { try await images.buildImage(request) }
        try await Task.sleep(for: .milliseconds(30))
        setup.engine.held.withLock { $0 = false }
        let joined = try await joiner.value
        let reply = try await images.cancel(BuildID(rawValue: joined.build!.id)!)
        let started = try await first.value
        await setup.remove()
        #expect(joined.joined)
        #expect(!started.joined)
        #expect(started.build!.id == joined.build!.id)
        #expect(reply.state == .cancelled)
    }

    /// `close` while a build is still starting: the build is cancelled once it launches,
    /// `close` waits for it, and no build starts after `close`.
    @Test func closeCancelsABuildThatIsStillStarting() async throws {
        let setup = try Setup()
        setup.engine.held.withLock { $0 = true }
        let images = setup.images
        let request = setup.request
        let starting = Task { try await images.buildImage(request) }
        // `close` must come while the launch is held; a fixed sleep did not promise that.
        #expect(await eventually { setup.engine.launches.withLock { $0 } == 1 })
        let closing = Task { await images.close() }
        try await Task.sleep(for: .milliseconds(30))
        setup.engine.held.withLock { $0 = false }
        await closing.value
        let started = try await starting.value
        let state = try await setup.state(started.build!.id)
        let after = await capture { () async throws(AviaryError) in
            try await images.buildImage(request)
        }
        let forRun = await capture { () async throws(AviaryError) in
            try await images.buildForRun(
                projectId: Self.projectId, agentId: Self.agent, progress: { _ in })
        }
        let launches = setup.engine.launches.withLock { $0 }
        await setup.remove()
        #expect(state == .cancelled)
        #expect(outcomeCode(after) == .invalidState)
        #expect(outcomeCode(forRun) == .invalidState)
        #expect(launches == 1)
    }

    /// A run's Stop ends its wait while the build still launches. The launch
    /// goes on in its own task; with nobody else waiting, the build it makes is cancelled.
    @Test func aStoppedRunStopsWaitingWhileTheBuildLaunches() async throws {
        let setup = try Setup()
        setup.engine.held.withLock { $0 = true }
        let images = setup.images
        let run = runTask(images)
        #expect(await eventually { setup.engine.launches.withLock { $0 } == 1 })
        run.cancel()
        let ended = await LiveImageBuilds.wait(for: run, upTo: .seconds(2))
        let failure = ended ? await run.value : nil
        setup.engine.held.withLock { $0 = false }
        var id: String?
        for _ in 0..<1000 where id == nil {
            id = try await images.list(BuildListRequest()).first?.id
            if id == nil { try await Task.sleep(for: .milliseconds(5)) }
        }
        let cancelled = try await setup.until(id ?? "", is: .cancelled)
        await setup.remove()
        #expect(ended, "the run did not wait for the launch")
        #expect(failure?.message == ServeBuildRegistry.waitEnded.message)
        #expect(cancelled, "nobody waits for the build any more")
    }

    /// Negative: a run that stops while a build a client asked for launches leaves that build
    /// running for the client.
    @Test func aStoppedRunLeavesALaunchingBuildAClientAskedFor() async throws {
        let setup = try Setup()
        setup.engine.held.withLock { $0 = true }
        let images = setup.images
        let request = setup.request
        let client = Task { try await images.buildImage(request) }
        #expect(await eventually { setup.engine.launches.withLock { $0 } == 1 })
        let run = runTask(images)
        try await Task.sleep(for: .milliseconds(30))
        run.cancel()
        let ended = await LiveImageBuilds.wait(for: run, upTo: .seconds(2))
        setup.engine.held.withLock { $0 = false }
        let started = try await client.value
        let id = try #require(started.build?.id)
        let running = try await setup.until(id, is: .running)
        setup.engine.release(BuildID(rawValue: id)!)
        let succeeded = try await setup.until(id, is: .succeeded)
        await setup.remove()
        #expect(ended)
        #expect(running)
        #expect(succeeded)
    }

    /// Two builds that do not stop on a cancel: `close` waits one deadline in all, not one
    /// for each.
    @Test func closeHasOneDeadlineInAll() async throws {
        let setup = try Setup(closeLimit: .seconds(4))
        setup.engine.stubborn.withLock { $0 = true }
        let project = try await setup.images.buildImage(setup.request)
        let base = try await setup.images.buildBase(BuildBaseRequest(agentId: Self.agent))
        let clock = ContinuousClock()
        let start = clock.now
        await setup.images.close()
        let took = clock.now - start
        setup.engine.release(BuildID(rawValue: project.build!.id)!)
        setup.engine.release(BuildID(rawValue: base.build!.id)!)
        await setup.remove()
        #expect(took >= .milliseconds(3500))
        #expect(took < .milliseconds(7500))
    }

    private func runTask(_ images: LiveImageBuilds) -> Task<AviaryError?, Never> {
        Task { () async -> AviaryError? in
            do throws(AviaryError) {
                try await images.buildForRun(
                    projectId: Self.projectId, agentId: Self.agent, progress: { _ in })
                return nil
            } catch {
                return error
            }
        }
    }

    // MARK: Cancel

    @Test func cancelOfAQueuedBuild() async throws {
        let setup = try Setup()
        let running = try await setup.images.buildImage(setup.request)
        #expect(try await setup.until(running.build!.id, is: .running))
        // The base build waits in the same queue behind the project build.
        let queued = try await setup.images.buildBase(BuildBaseRequest(agentId: Self.agent))
        try await Task.sleep(for: .milliseconds(20))
        let stillQueued = try await setup.state(queued.build!.id)
        let cancelled = try await setup.images.cancel(BuildID(rawValue: queued.build!.id)!)
        let other = try await setup.state(running.build!.id)
        await setup.remove()
        #expect(running.build!.id != queued.build!.id)
        #expect(stillQueued == .queued)
        #expect(cancelled.state == .cancelled)
        #expect(other == .running)
    }

    @Test func cancelOfARunningBuild() async throws {
        let setup = try Setup()
        let running = try await setup.images.buildImage(setup.request)
        #expect(try await setup.until(running.build!.id, is: .running))
        let cancelled = try await setup.images.cancel(BuildID(rawValue: running.build!.id)!)
        // Its line is free again: a new request starts a new build.
        let next = try await setup.images.buildImage(setup.request)
        await setup.remove()
        #expect(cancelled.state == .cancelled)
        #expect(cancelled.hasEnded)
        #expect(!next.joined)
        #expect(next.build!.id != running.build!.id)
    }

    /// A request right after a build's row says it ended does not join that build.
    @Test func aRequestRightAfterABuildEndedDoesNotJoinIt() async throws {
        let setup = try Setup()
        let first = try await setup.images.buildImage(setup.request)
        #expect(try await setup.until(first.build!.id, is: .running))
        setup.engine.release(BuildID(rawValue: first.build!.id)!)
        #expect(try await setup.until(first.build!.id, is: .succeeded))
        setup.engine.nothing.withLock { $0 = "Version 1 is current. Nothing was built." }
        let again = try await setup.images.buildImage(setup.request)
        await setup.remove()
        #expect(again.build == nil)
        #expect(!again.joined)
        #expect(again.nothingBuilt != nil)
    }

    @Test func cancelOfAnEndedBuildChangesNothing() async throws {
        let setup = try Setup()
        let id = try await setup.insertRow(.failed)
        let summary = try await setup.images.cancel(id)
        await setup.remove()
        #expect(summary.state == .failed)
    }

    @Test func cancelOfAnUnknownBuildIsNotFound() async throws {
        let setup = try Setup()
        let outcome = await capture { () async throws(AviaryError) in
            try await setup.images.cancel(BuildID(generator: ULIDGenerator()))
        }
        await setup.remove()
        #expect(outcomeCode(outcome) == .notFound)
    }

    // MARK: Log

    @Test func aLogReadPastTheEndOfALiveLog() async throws {
        let setup = try Setup()
        let id = try await setup.insertRow(.running)
        try setup.writeLive(id.rawValue, "one\n")
        let chunk = try await setup.images.readLog(id, offset: 100, maxBytes: 64 << 10)
        await setup.remove()
        #expect(chunk.bytes.isEmpty)
        #expect(chunk.nextOffset == 100)
        #expect(!chunk.ended)
    }

    @Test func aLogReadPastTheEndOfAStoredLog() async throws {
        let setup = try Setup()
        let id = try await setup.insertRow(.running)
        try await setup.endWithStoredLog(id.rawValue, "one\ntwo\n")
        let chunk = try await setup.images.readLog(id, offset: 1 << 20, maxBytes: 64 << 10)
        await setup.remove()
        #expect(chunk.bytes.isEmpty)
        #expect(chunk.nextOffset == 1 << 20)
        #expect(chunk.ended)
    }

    @Test func aBuildThatEndsWhileAClientReads() async throws {
        let setup = try Setup()
        let id = try await setup.insertRow(.running)
        // A queued build has no live log yet.
        let empty = try await setup.images.readLog(id, offset: 0, maxBytes: 64 << 10)
        try setup.writeLive(id.rawValue, "step 1\nstep 2 half")
        let first = try await setup.images.readLog(id, offset: 0, maxBytes: 64 << 10)
        // The build ends: the live file goes, and the stored log adds a note after it.
        try await setup.endWithStoredLog(id.rawValue, "step 1\nstep 2 half done\nnote: end\n")
        let second = try await setup.images.readLog(
            id, offset: first.nextOffset, maxBytes: 64 << 10)
        await setup.remove()
        #expect(empty.bytes.isEmpty && !empty.ended)
        // Only whole lines while the build runs.
        #expect(String(decoding: first.bytes, as: UTF8.self) == "step 1\n")
        #expect(!first.ended)
        #expect(String(decoding: second.bytes, as: UTF8.self) == "step 2 half done\nnote: end\n")
        #expect(second.ended)
    }

    @Test func aLongLogComesInPiecesOfAtMostTheLimit() async throws {
        let setup = try Setup()
        let id = try await setup.insertRow(.running)
        let line = String(repeating: "x", count: 99) + "\n"
        let text = String(repeating: line, count: 1000)
        try await setup.endWithStoredLog(id.rawValue, text)
        var offset = 0
        var read = Data()
        var pieces = 0
        var largest = 0
        while true {
            let chunk = try await setup.images.readLog(id, offset: offset, maxBytes: 64 << 10)
            largest = max(largest, chunk.bytes.count)
            read.append(chunk.bytes)
            offset = chunk.nextOffset
            pieces += 1
            if chunk.ended || pieces > 10 { break }
        }
        await setup.remove()
        #expect(largest <= 64 << 10)
        #expect(pieces == 2)
        #expect(read == Data(text.utf8))
    }

    // MARK: Trust boundary

    /// A build id of the right form with no row is unknown, even when a file sits where its
    /// live log would be: the row decides, not the path.
    @Test func aBuildWithNoRowIsNotReadEvenWithAFileInPlace() async throws {
        let setup = try Setup()
        let id = BuildID(generator: ULIDGenerator())
        try setup.writeLive(id.rawValue, "planted\n")
        let outcome = await capture { () async throws(AviaryError) in
            try await setup.images.readLog(id, offset: 0, maxBytes: 64 << 10)
        }
        await setup.remove()
        #expect(outcomeCode(outcome) == .notFound)
    }

    /// A live log replaced by a link to another file is refused, and the other file's bytes
    /// never leave the daemon.
    @Test func aLiveLogThatIsALinkIsNotFollowed() async throws {
        let setup = try Setup()
        let id = try await setup.insertRow(.running)
        let secret = setup.home.appendingPathComponent("secret.txt")
        try Data("secret line\n".utf8).write(to: secret)
        let build = setup.folder.buildFolder(id)
        try FileManager.default.createDirectory(at: build, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: build.appendingPathComponent(BuildLog.fileName), withDestinationURL: secret)
        let outcome = await capture { () async throws(AviaryError) in
            try await setup.images.readLog(id, offset: 0, maxBytes: 64 << 10)
        }
        await setup.remove()
        switch outcome {
        case .success(let chunk):
            Issue.record("The link was followed: \(chunk.bytes.count) bytes came back.")
        case .failure(let error):
            #expect(!error.message.contains("secret"))
        }
    }

    /// A live log that is a folder, not a file, is refused.
    @Test func aLiveLogThatIsNotARegularFileIsRefused() async throws {
        let setup = try Setup()
        let id = try await setup.insertRow(.running)
        let log = setup.folder.buildFolder(id).appendingPathComponent(BuildLog.fileName)
        try FileManager.default.createDirectory(at: log, withIntermediateDirectories: true)
        let outcome = await capture { () async throws(AviaryError) in
            try await setup.images.readLog(id, offset: 0, maxBytes: 64 << 10)
        }
        await setup.remove()
        #expect(outcomeCode(outcome) == .internal)
    }

    // MARK: List and status

    @Test func listFiltersByProjectAndActiveBuilds() async throws {
        let setup = try Setup()
        let ended = try await setup.insertRow(.failed)
        let running = try await setup.images.buildImage(setup.request)
        let all = try await setup.images.list(BuildListRequest(projectRoot: Self.root))
        let active = try await setup.images.list(
            BuildListRequest(projectRoot: Self.root, activeOnly: true))
        let elsewhere = try await setup.images.list(BuildListRequest(projectRoot: "/elsewhere"))
        await setup.remove()
        #expect(Set(all.map(\.id)) == [ended.rawValue, running.build!.id])
        #expect(active.map(\.id) == [running.build!.id])
        #expect(elsewhere.isEmpty)
    }

    @Test func statusShowsTheBuildThatRuns() async throws {
        let setup = try Setup()
        let running = try await setup.images.buildImage(setup.request)
        let status = try await setup.images.status(setup.request)
        await setup.remove()
        #expect(status.projectId == Self.projectId)
        #expect(status.status == .building)
        #expect(status.activeBuild?.id == running.build!.id)
        #expect(status.runAction == "Wait for the build that is running.")
    }
}

private func outcomeCode<T>(_ outcome: Result<T, AviaryError>) -> AviaryError.Code? {
    if case .failure(let error) = outcome { return error.code }
    return nil
}

private func capture<T>(_ body: () async throws(AviaryError) -> T) async -> Result<T, AviaryError> {
    do {
        return .success(try await body())
    } catch {
        return .failure(error)
    }
}

/// Waits until `condition` holds, at most 5 seconds. True when it held.
private func eventually(_ condition: () async -> Bool) async -> Bool {
    for _ in 0..<1000 {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return false
}

/// Waits until `count` runs wait for build `id`, at most 5 seconds.
private func runsWait(_ images: LiveImageBuilds, _ id: String, count: Int = 1) async -> Bool {
    guard let build = BuildID(rawValue: id) else { return false }
    return await eventually { await images.registry.runsWaiting(build) == count }
}

/// The build a run started, once the run counts as waiting for it, at most 5 seconds.
private func buildARunWaitsFor(_ images: LiveImageBuilds) async throws -> BuildID {
    var found: BuildID?
    _ = await eventually {
        guard let row = try? await images.list(BuildListRequest()).first,
            let id = BuildID(rawValue: row.id), await images.registry.runsWaiting(id) == 1
        else { return false }
        found = id
        return true
    }
    return try #require(found)
}
