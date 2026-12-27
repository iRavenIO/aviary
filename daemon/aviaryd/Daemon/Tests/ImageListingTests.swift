import AviaryImages
import AviaryKit
import AviaryStorage
import Foundation
import GRDB
import Testing

@testable import aviaryd

/// `listImages`: the rows the daemon builds from the images and builds it stores.
@Suite struct ImageListingTests {
    static let builtAt: EpochMicroseconds = 1_731_580_000_000_000
    static let now: EpochMicroseconds = builtAt + 1_000_000

    struct Store {
        let root: URL
        let database: AviaryDatabase

        init() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent(
                "aviary-listing-tests-" + UUID().uuidString.lowercased(), isDirectory: true)
            let folder = try DataFolder.open(home: root, storageRoot: root.path + "/data")
            database = try AviaryDatabase(folder: folder)
        }

        func remove() async {
            try? await database.close()
            try? FileManager.default.removeItem(at: root)
        }

        func list() async throws -> [ImageSummary] {
            try await ImageListing.read(database, maxAgeDays: 14, now: ImageListingTests.now)
        }
    }

    static func image(
        _ id: String, line: ImageLine, version: Int, size: Int64 = 1_000_000
    ) -> Image {
        Image(
            id: id, kind: line.kind, baseDefinition: line.baseDefinition,
            projectId: line.projectId, agentId: line.agentId, guest: line.guest, version: version,
            imageKey: "key", digest: "sha256:\(id)", state: .ready, current: true,
            path: "images/\(id)", sizeBytes: size, builtAt: builtAt)
    }

    @Test func anEmptyStoreGivesAnEmptyList() async throws {
        let store = try Store()
        let rows = try await store.list()
        await store.remove()
        #expect(rows.isEmpty)
    }

    @Test func aReadyBaseAndAProjectImageGiveTwoRows() async throws {
        let store = try Store()
        let base = ImageLine.base(baseDefinition: "base", agentId: "claude-code", guest: .linux)
        let project = ImageLine.project(
            projectId: "demo", agentId: "claude-code", guest: .linux)
        try await store.database.write { db in
            try Self.image("base_1", line: base, version: 3, size: 5_000).insert(db)
            try Self.image("img_1", line: project, version: 2, size: 7_000).insert(db)
        }
        let rows = try await store.list()
        await store.remove()
        #expect(
            rows == [
                ImageSummary(
                    kind: .base, agentId: "claude-code", version: 3, status: .ready,
                    digest: "sha256:base_1", sizeBytes: 5_000, builtAt: Self.builtAt),
                ImageSummary(
                    kind: .project, agentId: "claude-code", projectId: "demo", version: 2,
                    status: .ready, digest: "sha256:img_1", sizeBytes: 7_000,
                    builtAt: Self.builtAt),
            ])
    }

    @Test func aFailedBuildWithNoVersionGivesBuildFailed() async throws {
        let store = try Store()
        try await store.database.write { db in
            try ImageBuild(
                id: "build_1", kind: .project, projectId: "demo", agentId: "claude-code",
                trigger: .manual, state: .failed, startedAt: Self.builtAt,
                endedAt: Self.builtAt + 10, failedStep: "packages"
            ).insert(db)
        }
        let rows = try await store.list()
        await store.remove()
        #expect(rows.count == 1)
        #expect(rows.first?.status == .buildFailed)
        #expect(rows.first?.kind == .project)
        #expect(rows.first?.version == 0)
    }

    /// The list reads three values of each manifest; the rows are those of the whole manifest.
    @Test func theRowsAreThoseOfTheWholeManifest() async throws {
        let manifests = [
            nil, #"{}"#, #"[1]"#, #""text""#, #"{"recipeDigest":"new"}"#,
            #"{"recipeDigest":"old"}"#, #"{"recipeDigest":7,"agentVersion":"0.9"}"#,
            #"{"agentVersion":"1.0","guestVersion":"2+aaaaaaaaaaaa"}"#,
            #"{"agentVersion":{"a":1},"guestVersion":"2+bbbbbbbbbbbb","packages":[1,2]}"#,
            #"{"guestVersion":"none"}"#,
        ]
        for (index, text) in manifests.enumerated() {
            let store = try Store()
            var image = Self.image(
                "base_1",
                line: .base(baseDefinition: "base", agentId: "claude-code", guest: .linux),
                version: 1)
            image.manifest = try text.map {
                try JSONDecoder().decode(RecordJSON.self, from: Data($0.utf8))
            }
            let stored = image
            try await store.database.write { db in try stored.insert(db) }
            let bases = [
                BaseExpectation(
                    agentId: "claude-code", baseDefinition: "base", key: nil, agentVersion: "1.0",
                    guestVersion: "3+aaaaaaaaaaaa", recipeDigest: "new")
            ]
            let listed = try await ImageListing.read(
                store.database, maxAgeDays: 14, now: Self.now, bases: bases)
            let whole = try await store.database.read { db in try Image.fetchAll(db) }
            await store.remove()
            #expect(
                listed
                    == ImageListing.summaries(
                        images: whole, builds: [], vms: [], maxAgeDays: 14, now: Self.now,
                        bases: bases),
                "manifest \(index)")
        }
    }

    @Test func aVersionPastTheAgeLimitIsOutdated() {
        let base = ImageLine.base(baseDefinition: "base", agentId: "claude-code", guest: .linux)
        let rows = ImageListing.summaries(
            images: [Self.image("base_1", line: base, version: 1)], builds: [], vms: [],
            maxAgeDays: 14, now: Self.builtAt + 15 * 86_400 * 1_000_000)
        #expect(rows.map(\.status) == [.outdated])
    }

    // MARK: The base state

    static func expectation(key: String?) -> BaseExpectation {
        BaseExpectation(
            agentId: "claude-code", baseDefinition: "base", key: key, agentVersion: "1.0.0",
            guestVersion: "0.1.0+aaaaaaaaaaaa")
    }

    @Test func aBaseTheDaemonWouldBuildButHasNoVersionIsAMissingRow() {
        let rows = ImageListing.summaries(
            images: [], builds: [], vms: [], maxAgeDays: 14, now: Self.now,
            bases: [Self.expectation(key: "key")])
        #expect(rows.count == 1)
        #expect(rows.first?.kind == .base)
        #expect(rows.first?.status == .missing)
        #expect(rows.first?.baseState == .missing)
    }

    @Test func aBaseRowCarriesItsState() {
        let base = ImageLine.base(baseDefinition: "base", agentId: "claude-code", guest: .linux)
        let project = ImageLine.project(projectId: "demo", agentId: "claude-code", guest: .linux)
        let images = [
            Self.image("base_1", line: base, version: 1),
            Self.image("img_1", line: project, version: 1),
        ]
        let current = ImageListing.summaries(
            images: images, builds: [], vms: [], maxAgeDays: 14, now: Self.now,
            bases: [Self.expectation(key: "key")])
        #expect(current.first { $0.kind == .base }?.baseState == .current)
        #expect(current.first { $0.kind == .project }?.baseState == nil)

        let outOfDate = ImageListing.summaries(
            images: images, builds: [], vms: [], maxAgeDays: 14, now: Self.now,
            bases: [Self.expectation(key: "another key")])
        #expect(outOfDate.first { $0.kind == .base }?.baseState == .outOfDate)

        let noDisk = ImageListing.summaries(
            images: images, builds: [], vms: [], maxAgeDays: 14, now: Self.now,
            bases: [Self.expectation(key: "key")], hasDisk: { _ in false })
        #expect(noDisk.first { $0.kind == .base }?.baseState == .missing)
        // An image whose files are gone is Missing in every row, not Ready.
        #expect(noDisk.map(\.status) == [.missing, .missing])

        let build = ImageBuild(
            id: "build_1", kind: .base, agentId: "claude-code", baseDefinition: "base",
            trigger: .manual, state: .running)
        let building = ImageListing.summaries(
            images: images, builds: [build], vms: [], maxAgeDays: 14, now: Self.now,
            bases: [Self.expectation(key: "key")])
        #expect(building.first { $0.kind == .base }?.baseState == .building)
        #expect(building.filter { $0.kind == .base }.count == 1)
    }
}
