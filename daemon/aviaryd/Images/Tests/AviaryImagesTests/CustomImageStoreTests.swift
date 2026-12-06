import AviaryKit
import AviaryStorage
import AviaryVM
import Darwin
import Foundation
import Testing

@testable import AviaryImages

/// The custom image store (premium plan, phase E, 1.3 and 1.6 to 1.8): the rows of section 2
/// marked E3a.
@Suite struct CustomImageStoreTests {
    private static let generator = ULIDGenerator()
    private static let agent = "claude-code"

    /// A temporary data folder, a database with one registered project, and the store.
    final class Harness: @unchecked Sendable {
        let home: URL
        let folder: DataFolder
        let database: AviaryDatabase
        let projectRoot: URL
        let project: CustomImageProject
        let store: CustomImageStore
        let lookups = Counter()
        let sourceHeld = Flag()

        init() async throws {
            home = FileManager.default.temporaryDirectory
                .appendingPathComponent("aviary-cimg-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            folder = try DataFolder.open(home: home.appendingPathComponent("data"))
            database = try AviaryDatabase(folder: folder)
            projectRoot = home.appendingPathComponent("project", isDirectory: true)
            try FileManager.default.createDirectory(
                at: projectRoot.appendingPathComponent("sub"), withIntermediateDirectories: true)
            let canonical = try #require(CustomImageStore.canonicalPath(projectRoot.path))
            project = CustomImageProject(id: "p-abc123", path: canonical)
            try await database.write { [project] db in
                try db.insertProject(
                    Project(
                        id: project.id, path: project.path, name: "p", configValid: true,
                        createdAt: 5))
                try db.insertProject(
                    Project(
                        id: "p-other1", path: "/work/other", name: "q", configValid: true,
                        createdAt: 5))
            }
            let lookups = lookups
            let sourceHeld = sourceHeld
            store = CustomImageStore(
                folder: folder, database: database,
                findProject: { [project] path in
                    lookups.add()
                    // As ProjectLookup: the nearest recorded ancestor.
                    if path == project.path || path.hasPrefix(project.path + "/") {
                        return project.id
                    }
                    return nil
                },
                sourceInUse: { _ in sourceHeld.value })
        }

        func remove() async {
            for parent in [folder.customImages, folder.projectImages] {
                for child
                    in (try? FileManager.default.contentsOfDirectory(
                        at: parent, includingPropertiesForKeys: nil)) ?? []
                {
                    try? DiskOps.unseal(folder: child)
                }
            }
            try? await database.close()
            try? FileManager.default.removeItem(at: home)
        }

        /// A finished session folder in `images/.building/` with a disk and a manifest.
        func buildFolder() throws -> URL {
            let build = folder.buildFolder(BuildID(generator: CustomImageStoreTests.generator))
            try FileManager.default.createDirectory(at: build, withIntermediateDirectories: true)
            try Data([1, 2, 3, 4]).write(
                to: build.appendingPathComponent(VMManager.diskFileName))
            try Data("{}".utf8).write(to: build.appendingPathComponent("manifest.json"))
            return build
        }

        func row(
            project: String = "p-abc123", tag: String? = nil, path: String? = nil
        ) -> CustomImage {
            let id = CustomImageID(generator: CustomImageStoreTests.generator)
            return CustomImage(
                id: id, projectId: project, projectPath: self.project.path,
                agentId: CustomImageStoreTests.agent, baseImageId: "base_x", tag: tag,
                digest: String(repeating: "a", count: 64), sizeBytes: 4,
                path: path ?? "images/custom/\(id.rawValue)", createdAt: 7, buildId: "build_x")
        }

        func install(tag: String? = nil, mode: CustomImageVersionMode = .new, minor: Int? = nil)
            async throws -> CustomImage
        {
            try await store.install(
                buildFolder: try buildFolder(), row: row(tag: tag), mode: mode, sourceMinor: minor)
        }

        func rows() async throws -> [CustomImage] {
            try await database.read { db in
                try CustomImage.fetchAll(db, sql: "SELECT * FROM custom_images")
            }
        }

        func customFolders() -> [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: folder.customImages.path))
                ?? []).sorted()
        }
    }

    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func add() { lock.withLock { count += 1 } }
        var value: Int { lock.withLock { count } }
    }

    final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var held = false
        func set(_ value: Bool) { lock.withLock { held = value } }
        var value: Bool { lock.withLock { held } }
    }

    private func exists(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0
    }

    private func code(_ body: () async throws -> Void) async -> AviaryError.Code? {
        do {
            try await body()
            return nil
        } catch let error as AviaryError {
            return error.code
        } catch {
            return .internal
        }
    }

    // MARK: Tags (section 2, row 1)

    static let badTags = [
        "../x", "/", "a/b", "..", "a..b", "a\u{0}b", "Upper", String(repeating: "a", count: 33),
        "caf\u{E9}", "", " a", ".a", "-a",
    ]

    @Test(arguments: badTags) func aBadTagLeavesNoRowAndNoFolder(tag: String) async throws {
        let h = try await Harness()
        let build = try h.buildFolder()
        let refused = await code {
            try await h.store.install(buildFolder: build, row: h.row(tag: tag), mode: .new)
        }
        #expect(refused == .configInvalid)
        #expect(try await h.rows().isEmpty, "no row")
        #expect(h.customFolders().isEmpty, "no folder")
        #expect(exists(build), "the session folder stays where it was")
        await h.remove()
    }

    @Test(arguments: badTags.filter { !$0.isEmpty })
    func aBadTagIsRefusedByRenameAndChoose(tag: String) async throws {
        let h = try await Harness()
        let image = try await h.install(tag: "good")
        #expect(
            await code { try await h.store.renameTag(id: image.id, newTag: tag) } == .configInvalid)
        #expect(try await h.rows().map(\.tag) == ["good"])
        #expect(
            await code {
                _ = try await h.store.choose(project: h.project, agentId: Self.agent, tag: tag)
            } == .configInvalid)
        await h.remove()
    }

    @Test func aGoodTagInstallsASealedVersion() async throws {
        let h = try await Harness()
        let first = try await h.install(tag: "front.end-1_x")
        #expect(first.versionText == "v0.0.1")
        #expect(first.path == "images/custom/\(first.id.rawValue)")
        let folder = h.folder.customImageFolder(first.id)
        #expect(h.store.hasDisk(first))
        var info = stat()
        #expect(lstat(folder.path, &info) == 0 && (info.st_flags & UInt32(UF_IMMUTABLE)) != 0)
        let edit = try await h.install(mode: .edit, minor: 0)
        #expect(edit.versionText == "v0.0.2")
        #expect(edit.tag == "front.end-1_x", "an edit keeps the tag of its series")
        try await h.store.renameTag(id: edit.id, newTag: "")
        #expect(try await h.rows().allSatisfy { $0.tag == nil })
        await h.remove()
    }

    // MARK: Project root (section 2, row 2)

    @Test func badProjectRootsAreRefusedBeforeAnyFileWork() async throws {
        let h = try await Harness()
        for root in [
            "relative/path", "", String(repeating: "/a", count: 513), h.project.path + "\u{0}x",
        ] {
            #expect(
                await code { _ = try await h.store.resolveProject(root: root) } == .invalidState)
        }
        #expect(h.lookups.value == 0, "text checks come before the lookup")

        let link = h.home.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: h.projectRoot)
        #expect(
            await code { _ = try await h.store.resolveProject(root: link.path) } == .invalidState)
        #expect(h.lookups.value == 0, "a symlinked root is refused before the lookup")

        let unregistered = h.home.appendingPathComponent("elsewhere")
        try FileManager.default.createDirectory(at: unregistered, withIntermediateDirectories: true)
        #expect(
            await code { _ = try await h.store.resolveProject(root: unregistered.path) }
                == .notFound)
        #expect(
            await code {
                _ = try await h.store.resolveProject(
                    root: h.projectRoot.appendingPathComponent("sub").path)
            } == .invalidState, "a folder inside the project is not its root")
        #expect(
            await code { _ = try await h.store.resolveProject(root: h.home.path + "/missing") }
                == .notFound)

        let found = try await h.store.resolveProject(root: h.projectRoot.path)
        #expect(found == h.project)
        await h.remove()
    }

    // MARK: Forged rows and links (section 2, rows 3 and 4)

    @Test func aRowWithAForgedPathIsNeitherDeletedNorBooted() async throws {
        let h = try await Harness()
        let victim = h.folder.projectImageFolder(ImageID(generator: Self.generator))
        try FileManager.default.createDirectory(at: victim, withIntermediateDirectories: true)
        try Data([9]).write(to: victim.appendingPathComponent(VMManager.diskFileName))
        for forged in [
            "images/project/\(victim.lastPathComponent)", "../../outside",
            "images/custom/../project",
        ] {
            let row = h.row(path: forged)
            try await h.database.write { db in try db.insertCustomImage(row, mode: .new) }
            #expect(await code { try await h.store.delete(id: row.id) } == .invalidState)
            #expect(
                try await h.database.read { db in try db.customImage(id: row.id) }?.state == .ready)
            #expect(!h.store.hasDisk(row))
            try await h.database.write { db in
                try db.execute(
                    sql: "DELETE FROM custom_images WHERE id = ?", arguments: [row.id.rawValue])
            }
        }
        #expect(
            exists(victim.appendingPathComponent(VMManager.diskFileName)),
            "nothing outside was touched")

        let row = h.row(path: "images/project/\(victim.lastPathComponent)")
        try await h.database.write { db in try db.insertCustomImage(row, mode: .new) }
        let pick = try await h.store.choose(project: h.project, agentId: Self.agent, tag: nil)
        guard case .skipped = pick else {
            Issue.record("a forged row must not boot: \(pick)")
            await h.remove()
            return
        }
        await h.remove()
    }

    @Test func aSymlinkedDiskIsRefusedAtBootAndAtDelete() async throws {
        let h = try await Harness()
        let image = try await h.install()
        let folder = h.folder.customImageFolder(image.id)
        let outside = h.home.appendingPathComponent("secret.raw")
        try Data([7, 7]).write(to: outside)
        try DiskOps.unseal(folder: folder)
        let disk = folder.appendingPathComponent(VMManager.diskFileName)
        try FileManager.default.removeItem(at: disk)
        try FileManager.default.createSymbolicLink(at: disk, withDestinationURL: outside)

        #expect(!h.store.hasDisk(image))
        let pick = try await h.store.choose(project: h.project, agentId: Self.agent, tag: nil)
        if case .skipped = pick {} else { Issue.record("a linked disk must not boot: \(pick)") }
        #expect(await code { try await h.store.delete(id: image.id) } == .invalidState)
        #expect(try Data(contentsOf: outside) == Data([7, 7]))
        #expect(try await h.rows().first?.state == .ready, "nothing was marked")
        await h.remove()
    }

    @Test func aSymlinkedFolderIsRefusedAtBootAndAtDelete() async throws {
        let h = try await Harness()
        let image = try await h.install()
        let folder = h.folder.customImageFolder(image.id)
        try DiskOps.deleteFolder(at: folder)
        let outside = h.home.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data([5]).write(to: outside.appendingPathComponent(VMManager.diskFileName))
        try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: outside)

        #expect(!h.store.hasDisk(image))
        let pick = try await h.store.choose(project: h.project, agentId: Self.agent, tag: nil)
        if case .skipped = pick {} else { Issue.record("a linked folder must not boot: \(pick)") }
        #expect(await code { try await h.store.delete(id: image.id) } == .invalidState)
        #expect(exists(outside.appendingPathComponent(VMManager.diskFileName)))
        await h.remove()
    }

    // MARK: Delete while in use (section 2, row "Delete of an image in use")

    private func run(_ state: RunState, project: String, image: CustomImageID?) -> Run {
        var run = Run(
            id: RunID(generator: Self.generator), projectId: project, agentId: Self.agent,
            state: state, cwd: "/work/p", profile: "default", filesystemMode: .isolated,
            guestUser: .agent, networkMode: .allowlist, changeApply: .manual)
        run.imageId = image.map { AnyImageID.custom($0) }
        return run
    }

    @Test func deleteIsRefusedWhileARunHoldsTheImage() async throws {
        let h = try await Harness()
        let image = try await h.install()
        let folder = h.folder.customImageFolder(image.id)
        let active = run(.running, project: h.project.id, image: image.id)
        try await h.database.write { db in try db.insertRun(active) }
        #expect(await code { try await h.store.delete(id: image.id) } == .conflict)
        #expect(exists(folder.appendingPathComponent(VMManager.diskFileName)))
        #expect(try await h.rows().first?.state == .ready)
        #expect(try await h.store.list().first?.inUse == true)
        try await h.database.write { db in
            try db.execute(
                sql: "UPDATE runs SET state = 'completed' WHERE id = ?",
                arguments: [active.id.rawValue])
        }

        let choosing = run(.starting, project: h.project.id, image: nil)
        try await h.database.write { db in try db.insertRun(choosing) }
        #expect(
            await code { try await h.store.delete(id: image.id) } == .conflict,
            "a run of the project that has not chosen yet holds the image")
        try await h.database.write { db in
            try db.execute(
                sql: "UPDATE runs SET state = 'completed' WHERE id = ?",
                arguments: [choosing.id.rawValue])
        }

        h.sourceHeld.set(true)
        #expect(await code { try await h.store.delete(id: image.id) } == .conflict)
        h.sourceHeld.set(false)

        let elsewhere = run(.queued, project: "p-other1", image: nil)
        try await h.database.write { db in try db.insertRun(elsewhere) }
        try await h.store.delete(id: image.id)
        #expect(!exists(folder))
        #expect(try await h.rows().isEmpty)
        #expect(await code { try await h.store.delete(id: image.id) } == .notFound)
        await h.remove()
    }

    // MARK: Versions and limits

    @Test func twoCreatesRacingGetTwoVersions() async throws {
        let h = try await Harness()
        async let first = h.install()
        async let second = h.install()
        let versions = try await [first, second].map(\.versionText).sorted()
        #expect(versions == ["v0.0.1", "v0.1.0"])
        #expect(h.customFolders().count == 2)
        await h.remove()
    }

    @Test func theTwentyFirstVersionIsRefusedBeforeAnyFileWork() async throws {
        let h = try await Harness()
        for _ in 0..<CustomImage.maxVersionsPerAgent {
            let row = h.row()
            try await h.database.write { db in try db.insertCustomImage(row, mode: .new) }
        }
        let build = try h.buildFolder()
        let refused = await code {
            try await h.store.install(buildFolder: build, row: h.row(), mode: .new)
        }
        #expect(refused == .capacity)
        #expect(exists(build))
        #expect(h.customFolders().isEmpty)
        await h.remove()
    }

    // MARK: Choose

    @Test func chooseFollowsTagChoiceAndPath() async throws {
        let h = try await Harness()
        #expect(
            try await h.store.choose(project: h.project, agentId: Self.agent, tag: nil) == .none)
        let tagged = try await h.install(tag: "front")
        let newest = try await h.install()
        let disk = try h.store.disk(of: newest)
        #expect(
            try await h.store.choose(project: h.project, agentId: Self.agent, tag: nil)
                == .use(try #require(try await h.rows().first { $0.id == newest.id }), disk: disk))
        let byTag = try await h.store.choose(project: h.project, agentId: Self.agent, tag: "front")
        if case .use(let image, _) = byTag {
            #expect(image.id == tagged.id)
        } else {
            Issue.record("the tag must pick its series: \(byTag)")
        }
        #expect(
            try await h.store.choose(project: h.project, agentId: Self.agent, tag: "nope")
                == .fail("No golden image has the tag nope for this project and agent."))
        #expect(
            try await h.store.choose(
                project: h.project, agentId: Self.agent, tag: nil,
                choice: CustomImageStoredChoice.none)
                == .none)
        #expect(
            try await h.store.choose(
                project: CustomImageProject(id: "p-other1", path: "/work/other"),
                agentId: Self.agent, tag: "front")
                == .fail("No golden image has the tag front for this project and agent."),
            "another project's tag is not found")
        let moved = CustomImageProject(id: h.project.id, path: "/somewhere/else")
        let pick = try await h.store.choose(project: moved, agentId: Self.agent, tag: nil)
        if case .skipped = pick {} else { Issue.record("a moved project must skip: \(pick)") }
        await h.remove()
    }

    // MARK: Other image paths never reach images/custom/

    @Test func anImageRowWithACustomIdIsRefused() throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("aviary-cimg-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let store = ImageStore(folder: try DataFolder.open(home: home))
        let id = CustomImageID(generator: Self.generator)
        var image = ImageFixtures.version(1, current: false)
        image.id = id.rawValue
        image.path = "images/custom/\(id.rawValue)"
        #expect(throws: AviaryError.self) { try store.versionFolder(of: image) }
        #expect(throws: AviaryError.self) { try store.deleteVersionFolder(of: image) }
    }

    @Test func theRestartSweepNeverRemovesACustomImageFolder() async throws {
        let h = try await BuildHarness()
        let id = CustomImageID(generator: Self.generator)
        let custom = h.folder.customImageFolder(id)
        try FileManager.default.createDirectory(at: custom, withIntermediateDirectories: true)
        try Data([1]).write(to: custom.appendingPathComponent(VMManager.diskFileName))
        try DiskOps.seal(folder: custom)
        // The same name planted where the sweep looks: it must not lead it to images/custom/.
        let planted = h.folder.projectImages.appendingPathComponent(id.rawValue, isDirectory: true)
        try FileManager.default.createDirectory(at: planted, withIntermediateDirectories: true)

        _ = try await h.driver.recoverAfterRestart()
        #expect(exists(custom.appendingPathComponent(VMManager.diskFileName)))
        try DiskOps.unseal(folder: custom)
        await h.remove()
    }
}
