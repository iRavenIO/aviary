import AviaryImages
import AviaryKit
import AviaryStorage
import AviaryVM
import Foundation
import Testing

@testable import AviaryRuns

/// Premium plan, phase E, 1.13: a run start picks a golden image (a custom image in code) by
/// the run's tag, then the pin, then the stored choice, then the project image or the base. A
/// real database and data folder, no VM.
@Suite struct RunCustomImageTests {
    static let agent = RunBaseImageTests.agent
    static let projectA = "p-abc123"
    static let projectB = "p-other1"

    final class Place: Sendable {
        let world: RunBaseImageTests.World
        let rootA: URL
        let rootB: URL
        let store: CustomImageStore

        init() async throws {
            world = try RunBaseImageTests.World()
            rootA = world.home.appendingPathComponent("a", isDirectory: true)
            rootB = world.home.appendingPathComponent("b", isDirectory: true)
            for root in [rootA, rootB] {
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            }
            let pathA = try #require(CustomImageStore.canonicalPath(rootA.path))
            let pathB = try #require(CustomImageStore.canonicalPath(rootB.path))
            try await world.database.write { db in
                try db.insertProject(
                    Project(
                        id: RunCustomImageTests.projectA, path: pathA, name: "a",
                        configValid: true, createdAt: 5))
                try db.insertProject(
                    Project(
                        id: RunCustomImageTests.projectB, path: pathB, name: "b",
                        configValid: true, createdAt: 5))
            }
            store = CustomImageStore(
                folder: world.folder, database: world.database,
                findProject: { path in
                    path == pathA
                        ? RunCustomImageTests.projectA
                        : path == pathB ? RunCustomImageTests.projectB : nil
                })
            try await world.installBase(key: RunBaseImageTests.currentKey)
        }

        func remove() async {
            for child
                in (try? FileManager.default.contentsOfDirectory(
                    at: world.folder.customImages, includingPropertiesForKeys: nil)) ?? []
            {
                try? DiskOps.unseal(folder: child)
            }
            await world.remove()
        }

        /// Installs a golden image of `projectId` made at `root`.
        @discardableResult
        func golden(
            _ projectId: String = RunCustomImageTests.projectA, root: URL? = nil,
            tag: String? = nil
        ) async throws -> CustomImage {
            let build = world.folder.buildFolder(BuildID(generator: ULIDGenerator()))
            try FileManager.default.createDirectory(at: build, withIntermediateDirectories: true)
            try Data([1, 2]).write(to: build.appendingPathComponent(VMManager.diskFileName))
            let id = CustomImageID(generator: ULIDGenerator())
            let path = try #require(CustomImageStore.canonicalPath((root ?? rootA).path))
            return try await store.install(
                buildFolder: build,
                row: CustomImage(
                    id: id, projectId: projectId, projectPath: path,
                    agentId: RunCustomImageTests.agent, baseImageId: "base_x", tag: tag,
                    digest: String(repeating: "d", count: 64), sizeBytes: 2, path: "",
                    createdAt: 7, buildId: "build_x"),
                mode: .new)
        }

        func images() -> LiveRunImages {
            LiveRunImages(
                store: ImageStore(folder: world.folder), database: world.database,
                guest: world.guest, build: { _, _, _, _ async throws(AviaryError) in },
                customImages: store, sleep: { _ in }, pollInterval: .milliseconds(1))
        }

        func choose(
            _ projectId: String = RunCustomImageTests.projectA, tag: String? = nil,
            pin: Int? = nil
        ) async throws -> RunImageDecision {
            try await images().choose(
                projectId: projectId, agentId: RunCustomImageTests.agent,
                settings: RunImageSettings(
                    image: nil, maxAgeDays: 14, pinnedVersion: pin, imageTag: tag))
        }

        func setChoice(_ choice: CustomImageStoredChoice) async throws {
            try await world.database.write { db in
                try db.setCustomImageChoice(
                    choice, projectId: RunCustomImageTests.projectA,
                    agentId: RunCustomImageTests.agent)
            }
        }
    }

    private func booted(_ decision: RunImageDecision) -> AnyImageID? {
        if case .boot(let image, _) = decision { return image.id }
        return nil
    }

    private func isBase(_ decision: RunImageDecision) -> Bool {
        if case .base? = booted(decision) { return true }
        return false
    }

    @Test func noGoldenImageKeepsTheChain() async throws {
        let place = try await Place()
        let decision = try await place.choose()
        await place.remove()
        #expect(isBase(decision))
    }

    @Test func theNewestGoldenImageWinsOverTheChain() async throws {
        let place = try await Place()
        try await place.golden()
        let newest = try await place.golden()
        let decision = try await place.choose()
        let usable = try await place.images().isUsable(
            RunImage(
                id: .custom(newest.id), version: nil, digest: nil,
                disk: place.store.disk(of: newest)))
        await place.remove()
        #expect(booted(decision) == .custom(newest.id))
        #expect(usable)
    }

    @Test func theChoiceNoneFallsThrough() async throws {
        let place = try await Place()
        try await place.golden()
        try await place.setChoice(.none)
        let decision = try await place.choose()
        await place.remove()
        #expect(isBase(decision))
    }

    @Test func theStoredTagChoicePicksItsSeries() async throws {
        let place = try await Place()
        let tagged = try await place.golden(tag: "front")
        try await place.golden()
        try await place.setChoice(.tag("front"))
        let picked = try await place.choose()
        try await place.setChoice(.tag("gone"))
        let missing = try await place.choose()
        await place.remove()
        #expect(booted(picked) == .custom(tagged.id))
        #expect(missing == .fail("No golden image has the tag gone for this project and agent."))
    }

    /// E4e: the banner of a run on a golden image names its version and tag, not "base image".
    @Test func theBannerNamesTheGoldenVersionAndTag() async throws {
        let place = try await Place()
        let tagged = try await place.golden(tag: "front")
        let decision = try await place.choose(tag: "front")
        await place.remove()
        guard case .boot(let image, _) = decision else {
            Issue.record("expected a boot, got \(decision)")
            return
        }
        #expect(image.label == "golden image \(tagged.versionText) (front)")
        let first = RunBanner.lines(
            agent: "Claude Code", project: "p", imageVersion: image.version,
            config: FrozenRunConfig(), workspace: .init(), network: .policy,
            imageLabel: image.label)[0]
        #expect(first.contains("p golden image \(tagged.versionText) (front)"))
        #expect(!first.contains("base image"))
        let base = RunBanner.lines(
            agent: "Claude Code", project: "p", imageVersion: nil, config: FrozenRunConfig(),
            workspace: .init(), network: .policy)[0]
        #expect(base.contains("p base image"))
    }

    @Test func thePinWinsOverTheChoiceAndTheTagWinsOverThePin() async throws {
        let place = try await Place()
        let tagged = try await place.golden(tag: "front")
        let pinned = try await place.choose(pin: 3)
        let both = try await place.choose(tag: "front", pin: 3)
        await place.remove()
        #expect(pinned == .fail("Image version 3 of this project is not ready."))
        #expect(booted(both) == .custom(tagged.id))
    }

    @Test func anUnknownTagFailsTheRun() async throws {
        let place = try await Place()
        try await place.golden(tag: "front")
        let decision = try await place.choose(tag: "back")
        await place.remove()
        #expect(decision == .fail("No golden image has the tag back for this project and agent."))
    }

    @Test func aBadTagIsRefusedBeforeAnyLookup() async throws {
        let place = try await Place()
        var refused: AviaryError.Code?
        do {
            _ = try await place.choose(tag: "../x")
        } catch let error as AviaryError {
            refused = error.code
        }
        await place.remove()
        #expect(refused == .configInvalid)
    }

    @Test func aMovedProjectSkipsTheGoldenImageAndSaysSo() async throws {
        let place = try await Place()
        try await place.golden(tag: "front")
        let moved = place.world.home.appendingPathComponent("moved", isDirectory: true)
        try FileManager.default.createDirectory(at: moved, withIntermediateDirectories: true)
        let movedPath = try #require(CustomImageStore.canonicalPath(moved.path))
        try await place.world.database.write { db in
            try db.execute(
                sql: "UPDATE projects SET path = ? WHERE id = ?",
                arguments: [movedPath, RunCustomImageTests.projectA])
        }
        let newest = try await place.choose()
        let byTag = try await place.choose(tag: "front")
        await place.remove()
        for decision in [newest, byTag] {
            #expect(isBase(decision), "the run uses the chain, not the golden image")
            if case .boot(_, let warning) = decision {
                #expect(warning?.contains("made for another folder") == true)
            }
        }
    }

    @Test func aGoldenImageOfAnotherProjectIsNotFound() async throws {
        let place = try await Place()
        try await place.golden(RunCustomImageTests.projectB, root: place.rootB, tag: "shared")
        let byTag = try await place.choose(tag: "shared")
        let newest = try await place.choose()
        await place.remove()
        #expect(byTag == .fail("No golden image has the tag shared for this project and agent."))
        #expect(isBase(newest), "project B's image is never project A's newest")
    }

    @Test func aGoldenImageBeingDeletedIsNotUsable() async throws {
        let place = try await Place()
        let image = try await place.golden()
        try await place.world.database.write { db in try db.markCustomImageDeleting(id: image.id) }
        let usable = try await place.images().isUsable(
            RunImage(
                id: .custom(image.id), version: nil, digest: nil,
                disk: place.store.disk(of: image)))
        let decision = try await place.choose()
        await place.remove()
        #expect(!usable)
        #expect(isBase(decision))
    }
}
