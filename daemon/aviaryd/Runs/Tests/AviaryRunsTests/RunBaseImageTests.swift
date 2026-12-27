import AviaryImages
import AviaryKit
import AviaryStorage
import AviaryVM
import Foundation
import Synchronization
import Testing

@testable import AviaryRuns

/// A run start builds a missing or out of date base in the
/// daemon and waits; `images.autoRebuild` off uses an out of date base as it is; a failed build
/// leaves the old base usable. A real database and data folder, fake builds, no VM.
@Suite struct RunBaseImageTests {
    static let agent = "claude-code"
    static let definition = EffectiveImage.linuxBase
    static let currentKey = String(repeating: "b", count: 64)

    final class World: Sendable {
        let home: URL
        let folder: DataFolder
        let database: AviaryDatabase
        let guest: GuestBinary
        /// What the fake base build does: install a base with this key, or fail.
        let buildResult = Mutex<String?>(RunBaseImageTests.currentKey)
        let baseBuilds = Mutex(0)
        /// The trigger of each base build the run start asked for.
        let triggers = Mutex<[BuildTrigger]>([])
        let projectBuilds = Mutex(0)
        let lines = Mutex<[String]>([])

        init() throws {
            home = FileManager.default.temporaryDirectory.appendingPathComponent(
                "aviary-run-base-" + UUID().uuidString.lowercased(), isDirectory: true)
            folder = try DataFolder.open(home: home, storageRoot: home.path + "/data")
            database = try AviaryDatabase(folder: folder)
            guest = try GuestBinary(appVersion: "0.1.0", sha256: String(repeating: "a", count: 64))
        }

        func remove() async {
            try? await database.close()
            try? FileManager.default.removeItem(at: home)
        }

        /// Installs a Ready, current base version with `key`, its disk in place.
        @discardableResult
        func installBase(key: String) async throws -> Image {
            let id = BaseImageID(generator: ULIDGenerator())
            let version = folder.baseImageFolder(id)
            try FileManager.default.createDirectory(at: version, withIntermediateDirectories: true)
            try Data(repeating: 0x5A, count: 4096).write(
                to: version.appendingPathComponent(VMManager.diskFileName))
            let number =
                try await database.read { db in
                    try db.images(in: RunBaseImageTests.line).map(\.version).max() ?? 0
                } + 1
            let image = Image(
                id: id.rawValue, kind: .base, baseDefinition: RunBaseImageTests.definition,
                agentId: RunBaseImageTests.agent, guest: .linux, version: number,
                imageKey: key, digest: String(repeating: "e", count: 64), state: .ready,
                current: false, path: ImageStore.relativePath(of: AnyImageID.base(id)),
                builtAt: 1_700_000_000_000_000)
            try await database.write { db in
                try db.execute(
                    sql: "UPDATE images SET current = 0 WHERE kind = 'base'")
                var row = image
                row.current = true
                try row.insert(db)
            }
            return image
        }

        func images(failedBases: FailedBaseBuilds = FailedBaseBuilds()) -> LiveRunImages {
            let base = LiveRunImages.RunBaseImages(
                expectation: { agentId, definition in
                    BaseExpectation(
                        agentId: agentId, baseDefinition: definition,
                        key: RunBaseImageTests.currentKey, agentVersion: "2.1.0",
                        guestVersion: "0.1.0+aaaaaaaaaaaa")
                },
                build: { _, _, trigger, progress async throws(AviaryError) in
                    self.baseBuilds.withLock { $0 += 1 }
                    self.triggers.withLock { $0.append(trigger) }
                    progress("The base image build started.")
                    guard let key = self.buildResult.withLock({ $0 }) else {
                        throw AviaryError(
                            .imageBuildFailed, message: "The base image build failed.")
                    }
                    do {
                        try await self.installBase(key: key)
                    } catch {
                        throw AviaryError(.internal, message: "\(error)")
                    }
                })
            return LiveRunImages(
                store: ImageStore(folder: folder), database: database, guest: guest,
                build: { _, _, _, _ async throws(AviaryError) in
                    self.projectBuilds.withLock { $0 += 1 }
                },
                base: base, failedBases: failedBases, sleep: { _ in },
                pollInterval: .milliseconds(1))
        }

        func settings(autoRebuild: Bool) -> RunImageSettings {
            RunImageSettings(image: nil, maxAgeDays: 14, autoRebuild: autoRebuild)
        }

        var sink: @Sendable (String) -> Void {
            { line in self.lines.withLock { $0.append(line) } }
        }
    }

    static let line = ImageLine.base(baseDefinition: definition, agentId: agent, guest: .linux)

    /// Chooses, and builds and waits when the choice says so, as the run coordinator does.
    static func start(_ world: World, autoRebuild: Bool = true) async throws(AviaryError)
        -> (decision: RunImageDecision, image: RunImage)
    {
        let images = world.images()
        let settings = world.settings(autoRebuild: autoRebuild)
        let decision = try await images.choose(
            projectId: "p-abc123", agentId: agent, settings: settings)
        switch decision {
        case .boot(let image, _):
            return (decision, image)
        case .wait(let startBuild, _):
            let image = try await images.buildAndWait(
                projectId: "p-abc123", agentId: agent, settings: settings,
                startBuild: startBuild, progress: world.sink)
            return (decision, image)
        case .fail(let message):
            throw AviaryError(.imageBuildFailed, message: message)
        }
    }

    @Test func aMissingBaseIsBuiltAndTheRunWaitsForIt() async throws {
        let world = try World()
        let (decision, image) = try await Self.start(world)
        let versions = try await world.database.read { try $0.images(in: Self.line) }
        await world.remove()
        #expect(decision == .wait(startBuild: true, reason: LiveRunImages.buildingMissingBase))
        #expect(world.baseBuilds.withLock { $0 } == 1)
        #expect(image.id.rawValue == versions.first?.id)
        #expect(world.lines.withLock { $0 }.contains("The base image build started."))
        #expect(world.triggers.withLock { $0 } == [.base], "a run's build is not manual")
    }

    @Test func aMissingBaseIsBuiltEvenWithAutoRebuildOff() async throws {
        let world = try World()
        let (decision, _) = try await Self.start(world, autoRebuild: false)
        await world.remove()
        #expect(decision == .wait(startBuild: true, reason: LiveRunImages.buildingMissingBase))
        #expect(world.baseBuilds.withLock { $0 } == 1)
    }

    /// The database lists the base, but its files are gone. The run treats it as
    /// missing: it names the image and the command, builds it again by itself and boots it.
    @Test(arguments: [true, false])
    func aBaseWhoseFilesAreGoneIsBuiltAgain(autoRebuild: Bool) async throws {
        let world = try World()
        let gone = try await world.installBase(key: Self.currentKey)
        try FileManager.default.removeItem(
            at: world.folder.baseImageFolder(try #require(BaseImageID(rawValue: gone.id))))
        let (decision, image) = try await Self.start(world, autoRebuild: autoRebuild)
        await world.remove()
        guard case .wait(startBuild: true, let reason) = decision else {
            Issue.record("expected a build, got \(decision)")
            return
        }
        #expect(reason.contains(gone.id))
        #expect(reason.contains("aviary image build --agent \(Self.agent)"))
        #expect(world.baseBuilds.withLock { $0 } == 1)
        #expect(image.id.rawValue != gone.id)
    }

    /// The build of the lost base fails too: the run ends with the image's id and the command.
    @Test func aFailedBuildOfALostBaseNamesTheImageAndTheCommand() async throws {
        let world = try World()
        let gone = try await world.installBase(key: Self.currentKey)
        try FileManager.default.removeItem(
            at: world.folder.baseImageFolder(try #require(BaseImageID(rawValue: gone.id))))
        world.buildResult.withLock { $0 = nil }
        let error = await #expect(throws: AviaryError.self) { try await Self.start(world) }
        await world.remove()
        let message = error?.message ?? ""
        #expect(message.contains(gone.id))
        #expect(message.contains("aviary image build --agent \(Self.agent)"))
        #expect(message.contains("The base image build failed."), "the cause is still there")
    }

    @Test func aCurrentBaseBootsWithoutABuild() async throws {
        let world = try World()
        let old = try await world.installBase(key: Self.currentKey)
        let (decision, image) = try await Self.start(world)
        await world.remove()
        guard case .boot = decision else {
            Issue.record("expected a boot, got \(decision)")
            return
        }
        #expect(image.id.rawValue == old.id)
        #expect(world.baseBuilds.withLock { $0 } == 0)
    }

    @Test func anOutOfDateBaseIsRebuiltWithAutoRebuildOn() async throws {
        let world = try World()
        let old = try await world.installBase(key: String(repeating: "c", count: 64))
        let (decision, image) = try await Self.start(world)
        await world.remove()
        #expect(decision == .wait(startBuild: true, reason: LiveRunImages.buildingOutOfDateBase))
        #expect(world.baseBuilds.withLock { $0 } == 1)
        #expect(world.triggers.withLock { $0 } == [.guestUpdate], "a run's build is not manual")
        #expect(image.id.rawValue != old.id, "the run boots the new base")
    }

    @Test func autoRebuildOffBootsAnOutOfDateBaseAsItIs() async throws {
        let world = try World()
        let old = try await world.installBase(key: String(repeating: "c", count: 64))
        let (decision, image) = try await Self.start(world, autoRebuild: false)
        await world.remove()
        guard case .boot = decision else {
            Issue.record("expected a boot, got \(decision)")
            return
        }
        #expect(image.id.rawValue == old.id)
        #expect(world.baseBuilds.withLock { $0 } == 0)
    }

    @Test func aFailedRebuildLeavesTheOldBaseUsable() async throws {
        let world = try World()
        world.buildResult.withLock { $0 = nil }
        let old = try await world.installBase(key: String(repeating: "c", count: 64))
        let (_, image) = try await Self.start(world)
        await world.remove()
        #expect(image.id.rawValue == old.id)
        #expect(world.baseBuilds.withLock { $0 } == 1)
        #expect(
            world.lines.withLock { $0 }.contains {
                $0.hasPrefix("The base image build did not finish, so the run uses")
            })
    }

    @Test func aFailedBuildOfAMissingBaseFailsTheRun() async throws {
        let world = try World()
        world.buildResult.withLock { $0 = nil }
        var failure: AviaryError?
        do {
            _ = try await Self.start(world)
        } catch {
            failure = error
        }
        await world.remove()
        #expect(failure?.message == "The base image build failed.")
        #expect(world.baseBuilds.withLock { $0 } == 1)
    }

    /// A failed rebuild of an out of date base is not repeated at the next run
    /// start; a person's request forgets the failure.
    @Test func aFailedRebuildIsNotRepeatedUntilAPersonAsks() async throws {
        let world = try World()
        world.buildResult.withLock { $0 = nil }
        let old = try await world.installBase(key: String(repeating: "c", count: 64))
        let failed = FailedBaseBuilds()
        let images = world.images(failedBases: failed)
        let settings = world.settings(autoRebuild: true)
        let first = try await images.choose(
            projectId: "p-abc123", agentId: Self.agent, settings: settings)
        guard case .wait(let start, _) = first else {
            Issue.record("expected a wait, got \(first)")
            await world.remove()
            return
        }
        _ = try await images.buildAndWait(
            projectId: "p-abc123", agentId: Self.agent, settings: settings, startBuild: start,
            progress: world.sink)
        let second = try await images.choose(
            projectId: "p-abc123", agentId: Self.agent, settings: settings)
        failed.forget(agentId: Self.agent, baseDefinition: Self.definition)
        let third = try await images.choose(
            projectId: "p-abc123", agentId: Self.agent, settings: settings)
        await world.remove()
        guard case .boot(let image, _) = second else {
            Issue.record("expected a boot, got \(second)")
            return
        }
        #expect(image.id.rawValue == old.id)
        #expect(world.baseBuilds.withLock { $0 } == 1)
        #expect(third == .wait(startBuild: true, reason: LiveRunImages.buildingOutOfDateBase))
    }

    /// A failed build of a missing base is tried again at the next run start.
    @Test func aMissingBaseIsTriedAgainAfterAFailure() async throws {
        let world = try World()
        world.buildResult.withLock { $0 = nil }
        let failed = FailedBaseBuilds()
        let images = world.images(failedBases: failed)
        let settings = world.settings(autoRebuild: true)
        for _ in 0..<2 {
            await #expect(throws: AviaryError.self) {
                _ = try await images.buildAndWait(
                    projectId: "p-abc123", agentId: Self.agent, settings: settings,
                    startBuild: true, progress: world.sink)
            }
        }
        await world.remove()
        #expect(world.baseBuilds.withLock { $0 } == 2)
    }

    /// A kept disk goes on with the image it was made from, also when a newer one replaced it
    /// One that is being deleted, or is gone, is not used.
    @Test func aSupersededVersionStillBootsAKeptDisk() async throws {
        let world = try World()
        let base = try await world.installBase(key: Self.currentKey)
        let images = world.images()
        let id = try #require(AnyImageID(rawValue: base.id))
        var found: [String: RunImage?] = [:]
        for state in ["ready", "superseded", "deleting"] {
            try await world.database.write { db in
                try db.execute(
                    sql: "UPDATE images SET state = ?, current = 0 WHERE id = ?",
                    arguments: [state, base.id])
            }
            found[state] = await images.stored(id)
        }
        await world.remove()
        #expect(found["ready"]??.id == id && found["superseded"]??.id == id)
        #expect(found["superseded"]??.version == base.version)
        #expect(found["deleting"]! == nil)
    }

    /// A version that is being deleted, or whose row is gone, is not usable; a
    /// Ready version with its disk is.
    @Test func aVersionBeingDeletedOrGoneIsNotUsable() async throws {
        let world = try World()
        let base = try await world.installBase(key: Self.currentKey)
        let images = world.images()
        let store = ImageStore(folder: world.folder)
        let run = RunImage(
            id: try #require(AnyImageID(rawValue: base.id)), version: base.version,
            digest: base.digest, disk: try store.disk(of: base))
        let ready = await images.isUsable(run)
        try await world.database.write { db in
            try db.execute(
                sql: "UPDATE images SET state = 'deleting', current = 0 WHERE id = ?",
                arguments: [base.id])
        }
        let deleting = await images.isUsable(run)
        try await world.database.write { db in
            try db.execute(sql: "DELETE FROM images WHERE id = ?", arguments: [base.id])
        }
        let gone = await images.isUsable(run)
        await world.remove()
        #expect(ready)
        #expect(!deleting)
        #expect(!gone)
    }
}
