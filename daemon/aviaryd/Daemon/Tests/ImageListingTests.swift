import AviaryImages
import AviaryKit
import AviaryStorage
import Foundation
import GRDB
import Testing

@testable import aviaryd

/// `listImages`: the rows the daemon builds from the images and builds it stores (S9, M6).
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

    @Test func aVersionPastTheAgeLimitIsOutdated() {
        let base = ImageLine.base(baseDefinition: "base", agentId: "claude-code", guest: .linux)
        let rows = ImageListing.summaries(
            images: [Self.image("base_1", line: base, version: 1)], builds: [], vms: [],
            maxAgeDays: 14, now: Self.builtAt + 15 * 86_400 * 1_000_000)
        #expect(rows.map(\.status) == [.outdated])
    }
}
