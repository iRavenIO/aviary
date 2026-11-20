import AviaryKit
import AviaryStorage
import AviaryVM
import Foundation
import Testing

@testable import AviaryImages

@Suite(.timeLimit(.minutes(1))) struct ImageStoreTests {
    private static let base = ImageFixtures.base(1, current: true)

    private static func report(
        versions: [Image], builds: [ImageBuild] = [], key: Character = "a"
    ) -> ImageStatusReport {
        ImageStatusReport.evaluate(
            versions: versions, builds: builds, currentKey: ImageFixtures.key(key),
            maxAgeDays: 14, now: ImageFixtures.now, vms: [])
    }

    // MARK: The Runs column of spec 8.6

    @Test func noImageSectionBootsTheBase() {
        #expect(
            ImageStore.bootChoice(report: nil, hasImageSection: false, base: Self.base)
                == .boot(image: Self.base, warning: nil))
        #expect(
            ImageStore.bootChoice(report: nil, hasImageSection: false, base: nil)
                == .fail(message: ImageStore.noBaseMessage))
        #expect(
            ImageStore.bootChoice(report: nil, hasImageSection: true, base: nil)
                == .fail(message: ImageStore.noBaseMessage))
    }

    @Test func eachStatusGivesItsRun() {
        let current = ImageFixtures.version(1, current: true)
        let ready = Self.report(versions: [current])
        #expect(
            ImageStore.bootChoice(report: ready, hasImageSection: true, base: Self.base)
                == .boot(image: current, warning: nil))

        let outdated = Self.report(versions: [current], key: "z")
        #expect(
            ImageStore.bootChoice(report: outdated, hasImageSection: true, base: Self.base)
                == .boot(image: current, warning: .outdated))

        let running = ImageFixtures.build("2", state: .running)
        let building = Self.report(versions: [current], builds: [running])
        #expect(
            ImageStore.bootChoice(report: building, hasImageSection: true, base: Self.base)
                == .boot(image: current, warning: .building))
        let firstBuild = Self.report(versions: [], builds: [running])
        #expect(
            ImageStore.bootChoice(report: firstBuild, hasImageSection: true, base: Self.base)
                == .waitForBuild)

        let failedBuild = ImageFixtures.build(
            "3", state: .failed, endedAt: ImageFixtures.now, failedStep: "broken")
        let failed = Self.report(versions: [current], builds: [failedBuild])
        #expect(
            ImageStore.bootChoice(report: failed, hasImageSection: true, base: Self.base)
                == .boot(image: current, warning: .buildFailed))
        let failedNone = Self.report(versions: [], builds: [failedBuild])
        guard
            case .fail(let message) = ImageStore.bootChoice(
                report: failedNone, hasImageSection: true, base: Self.base)
        else {
            Issue.record("Build failed with no version fails the run")
            return
        }
        #expect(message.contains("broken"))

        #expect(
            ImageStore.bootChoice(
                report: Self.report(versions: []), hasImageSection: true, base: Self.base)
                == .startBuildAndWait)
    }

    // MARK: Folders

    @Test func aRowCanOnlyNameItsOwnFolder() throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("aviary-store-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let store = ImageStore(folder: try DataFolder.open(home: home))
        var image = ImageFixtures.version(1)
        let id = try #require(ImageID(rawValue: image.id))
        #expect(try store.versionFolder(of: image) == store.folder.projectImageFolder(id))
        #expect(
            try store.disk(of: image)
                == store.folder.projectImageFolder(id).appendingPathComponent("disk.raw"))
        image.path = "images/project/../../../etc"
        #expect(throws: AviaryError.self) { try store.versionFolder(of: image) }
        image.path = "/tmp/elsewhere"
        #expect(throws: AviaryError.self) { try store.versionFolder(of: image) }
        image.path = ImageStore.relativePath(of: id)
        image.id = "not-an-id"
        #expect(throws: AviaryError.self) { try store.versionFolder(of: image) }
        let baseID = try #require(BaseImageID(rawValue: ImageFixtures.baseID(1)))
        #expect(ImageStore.relativePath(of: AnyImageID.base(baseID)) == "images/base/\(baseID)")
    }

    @Test func installMovesTheBuildFolderAndSealsIt() async throws {
        let h = try await BuildHarness()
        let build = h.folder.buildFolder(BuildID(generator: ULIDGenerator()))
        try FileManager.default.createDirectory(at: build, withIntermediateDirectories: true)
        try Data([1, 2, 3]).write(to: build.appendingPathComponent("disk.raw"))
        let id = AnyImageID.golden(ImageID(generator: ULIDGenerator()))
        let store = ImageStore(folder: h.folder)
        let target = try store.install(buildFolder: build, as: id)
        #expect(target == store.versionFolder(id))
        #expect(!exists(build))
        #expect(isImmutable(target))
        #expect(isImmutable(target.appendingPathComponent("disk.raw")))
        #expect(throws: AviaryError.self, "a version folder is never replaced") {
            try FileManager.default.createDirectory(at: build, withIntermediateDirectories: true)
            _ = try store.install(buildFolder: build, as: id)
        }
        await h.remove()
    }

    @Test func plainDigestAcceptsThePrefix() {
        let hex = String(repeating: "a", count: 64)
        #expect(ImageStore.plainDigest(hex) == hex)
        #expect(ImageStore.plainDigest("sha256:" + hex) == hex)
        #expect(ImageStore.plainDigest("sha256:abc") == nil)
        #expect(ImageStore.plainDigest(nil) == nil)
    }
}
