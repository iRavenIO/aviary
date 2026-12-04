import AviaryImages
import AviaryKit
import AviaryStorage
import Foundation
import GRDB
import Synchronization
import Testing

@testable import aviaryd

/// Ruling K2 of the M5 wave 11 plan: base builds in the daemon beside active runs, one at a
/// time, over the fake engine of `LiveImageServicesTests`. No VM, no real build.
@Suite struct LiveBaseBuildTests {
    typealias Setup = LiveImageServicesTests.Setup
    static let agent = LiveImageServicesTests.agent
    static let definition = EffectiveImage.linuxBase

    /// The progress lines a run start saw.
    final class Lines: Sendable { let value = Mutex<[String]>([]) }

    private func runBase(
        _ images: LiveImageBuilds, lines: Lines? = nil, trigger: BuildTrigger = .guestUpdate
    ) -> Task<AviaryError?, Never> {
        Task { () async -> AviaryError? in
            do throws(AviaryError) {
                try await images.buildBaseForRun(
                    agentId: Self.agent, baseDefinition: Self.definition, trigger: trigger,
                    progress: { line in lines?.value.withLock { $0.append(line) } })
                return nil
            } catch {
                return error
            }
        }
    }

    @Test func twoBaseRequestsAtOnceShareOneBuild() async throws {
        let setup = try Setup()
        async let first = setup.images.buildBase(BuildBaseRequest(agentId: Self.agent))
        async let second = setup.images.buildBase(BuildBaseRequest(agentId: Self.agent))
        let (a, b) = try await (first, second)
        let launches = setup.engine.launches.withLock { $0 }
        setup.engine.release(BuildID(rawValue: a.build!.id)!)
        let ended = try await setup.until(a.build!.id, is: .succeeded)
        await setup.remove()
        #expect(a.build!.id == b.build!.id)
        #expect([a.joined, b.joined].sorted { !$0 && $1 } == [false, true])
        #expect(launches == 1)
        #expect(ended)
    }

    @Test func aRunStartJoinsTheBaseBuildAClientAskedFor() async throws {
        let setup = try Setup()
        let started = try await setup.images.buildBase(BuildBaseRequest(agentId: Self.agent))
        let lines = Lines()
        let run = runBase(setup.images, lines: lines)
        try await Task.sleep(for: .milliseconds(30))
        setup.engine.release(BuildID(rawValue: started.build!.id)!)
        let failure = await run.value
        let launches = setup.engine.launches.withLock { $0 }
        await setup.remove()
        #expect(failure == nil)
        #expect(launches == 1)
        #expect(lines.value.withLock { $0 }.contains { $0.contains("base image") })
    }

    @Test func aClientJoinsTheBaseBuildARunStarted() async throws {
        let setup = try Setup()
        let run = runBase(setup.images)
        try await Task.sleep(for: .milliseconds(30))
        let joined = try await setup.images.buildBase(BuildBaseRequest(agentId: Self.agent))
        setup.engine.release(BuildID(rawValue: joined.build!.id)!)
        let failure = await run.value
        let launches = setup.engine.launches.withLock { $0 }
        await setup.remove()
        #expect(joined.joined)
        #expect(failure == nil)
        #expect(launches == 1)
    }

    /// A base build is accepted while a run's project build is active; it waits for the one
    /// build slot and then runs.
    @Test func aBaseBuildStartsBesideAnActiveRun() async throws {
        let setup = try Setup()
        let images = setup.images
        let project = Task { () async -> AviaryError? in
            do throws(AviaryError) {
                try await images.buildForRun(
                    projectId: LiveImageServicesTests.projectId, agentId: Self.agent,
                    progress: { _ in })
                return nil
            } catch {
                return error
            }
        }
        try await Task.sleep(for: .milliseconds(30))
        let base = try await setup.images.buildBase(BuildBaseRequest(agentId: Self.agent))
        let baseId = base.build!.id
        #expect(try await setup.state(baseId) == .queued, "one build at a time")
        let rows = try await setup.database.read { db in try ImageBuild.fetchAll(db) }
        let projectRow = try #require(rows.first { $0.kind == .project })
        setup.engine.release(BuildID(rawValue: projectRow.id)!)
        #expect(await project.value == nil)
        #expect(try await setup.until(baseId, is: .running))
        setup.engine.release(BuildID(rawValue: baseId)!)
        #expect(try await setup.until(baseId, is: .succeeded))
        await setup.remove()
        #expect(!base.joined)
    }

    /// A refusal of the engine (memory budget, free disk) reaches the run as its sentence.
    @Test func aRefusalReachesTheRunAsItsSentence() async throws {
        let setup = try Setup()
        let refusal = RefusingEngine(inner: setup.engine)
        let images = LiveImageBuilds(
            engine: refusal, database: setup.database, folder: setup.folder)
        let failure = await runBase(images).value
        await images.close()
        await setup.remove()
        #expect(failure?.message == RefusingEngine.sentence)
    }

    /// An engine whose base launch is refused, as the driver refuses on low free disk.
    final class RefusingEngine: ServeImageEngine {
        static let sentence =
            "Not enough free disk space to build an image: 13 GB must stay free, 2 GB is."
        let inner: LiveImageServicesTests.FakeEngine
        init(inner: LiveImageServicesTests.FakeEngine) { self.inner = inner }

        func projectId(root: String) throws(AviaryError) -> String {
            try inner.projectId(root: root)
        }

        func launchProject(projectId: String, agentId: String) async throws(AviaryError)
            -> BuildLaunch
        {
            try await inner.launchProject(projectId: projectId, agentId: agentId)
        }

        func launchBase(agentId: String, baseDefinition: String, trigger: BuildTrigger)
            async throws(AviaryError) -> BuildLaunch
        {
            throw AviaryError(.capacity, message: Self.sentence)
        }

        func statusInputs(root: String, agentId: String) async throws(AviaryError)
            -> (currentKey: String?, maxAgeDays: Int)
        {
            (nil, 14)
        }
    }
}
