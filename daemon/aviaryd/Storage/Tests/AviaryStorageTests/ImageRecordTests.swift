import AviaryKit
import Foundation
import GRDB
import Testing

@testable import AviaryStorage

@Suite struct ImageRecordTests {
    private struct Fixture {
        let home: URL
        let folder: DataFolder
        let database: AviaryDatabase

        init() throws {
            home = try makeTemporaryHome()
            folder = try DataFolder.open(home: home)
            database = try AviaryDatabase(folder: folder)
        }

        func remove() async {
            try? await database.close()
            try? FileManager.default.removeItem(at: home)
        }
    }

    private struct Cut: Error {}

    private static let line = ImageLine.project(
        projectId: "p_abc123", agentId: "claude-code", guest: .linux)

    private func image(
        _ id: String, version: Int, key: String = "key", state: ImageState = .ready,
        current: Bool = false, line: ImageLine = ImageRecordTests.line
    ) -> Image {
        Image(
            id: id, kind: line.kind, baseDefinition: line.baseDefinition,
            projectId: line.projectId, agentId: line.agentId, guest: line.guest, version: version,
            imageKey: key, digest: "sha256:\(id)", baseImageId: "base_x", configSchema: 1,
            configHash: "h", state: state, current: current, path: "images/project/\(id)",
            sizeBytes: 1_000_000, builtAt: 1_731_580_000_000_000, buildId: "build_x",
            manifest: .object(["packages": .array([.string("git")])]))
    }

    private func build(
        _ id: String, state: BuildState, startedAt: Int64? = nil
    ) -> ImageBuild {
        ImageBuild(
            id: id, kind: .project, projectId: "p_abc123", agentId: "claude-code",
            trigger: .config, state: state, imageKey: "key", startedAt: startedAt)
    }

    @Test func imageRoundTripsEveryColumn() async throws {
        let fixture = try Fixture()
        let full = image("img_a", version: 1, current: true)
        try await fixture.database.write { db in try full.insert(db) }
        let read = try await fixture.database.read { db in try db.image(id: "img_a") }
        #expect(read == full)
        await fixture.remove()
    }

    @Test func imageBuildRoundTripsEveryColumn() async throws {
        let fixture = try Fixture()
        let full = ImageBuild(
            id: "build_a", kind: .base, projectId: nil, agentId: "claude-code",
            baseDefinition: "ubuntu-24.04", trigger: .guestUpdate, state: .failed,
            imageKey: "k", startedAt: 5, endedAt: 9, failedStep: "apt", logBlob: "ab12",
            imageId: "base_x")
        try await fixture.database.write { db in try full.insert(db) }
        let read = try await fixture.database.read { db in try db.imageBuild(id: "build_a") }
        #expect(read == full)
        await fixture.remove()
    }

    @Test func everyBuildStateAndTriggerIsStored() async throws {
        let fixture = try Fixture()
        try await fixture.database.write { db in
            for (index, state) in BuildState.allCases.enumerated() {
                try ImageBuild(
                    id: "b\(index)", kind: .project, trigger: BuildTrigger.allCases[index % 5],
                    state: state
                ).insert(db)
            }
        }
        let count = try await fixture.database.read { db in
            try ImageBuild.fetchAll(db).count
        }
        #expect(count == BuildState.allCases.count)
        await fixture.remove()
    }

    @Test func currentVersionIsPerLine() async throws {
        let fixture = try Fixture()
        let otherProject = ImageLine.project(
            projectId: "p_other", agentId: "claude-code", guest: .linux)
        let otherAgent = ImageLine.project(
            projectId: "p_abc123", agentId: "other-agent", guest: .linux)
        let otherGuest = ImageLine.project(
            projectId: "p_abc123", agentId: "claude-code", guest: .macos)
        let base = ImageLine.base(
            baseDefinition: "ubuntu-24.04", agentId: "claude-code", guest: .linux)
        try await fixture.database.write { db in
            try self.image("img_main", version: 1, current: true).insert(db)
            try self.image("img_p", version: 1, current: true, line: otherProject).insert(db)
            try self.image("img_a", version: 1, current: true, line: otherAgent).insert(db)
            try self.image("img_g", version: 1, current: true, line: otherGuest).insert(db)
            try self.image("base_b", version: 1, current: true, line: base).insert(db)
        }
        let found = try await fixture.database.read { db in
            (
                try db.currentImage(in: Self.line)?.id, try db.currentImage(in: otherProject)?.id,
                try db.currentImage(in: otherAgent)?.id, try db.currentImage(in: otherGuest)?.id,
                try db.currentImage(in: base)?.id,
                try db.currentImage(
                    in: .project(projectId: "none", agentId: "claude-code", guest: .linux))?.id
            )
        }
        #expect(found.0 == "img_main")
        #expect(found.1 == "img_p")
        #expect(found.2 == "img_a")
        #expect(found.3 == "img_g")
        #expect(found.4 == "base_b")
        #expect(found.5 == nil)
        await fixture.remove()
    }

    @Test func versionsAreListedNewestFirstAndNumberedUp() async throws {
        let fixture = try Fixture()
        let first = try await fixture.database.read { try $0.nextImageVersion(in: Self.line) }
        #expect(first == 1)
        try await fixture.database.write { db in
            try self.image("img_1", version: 1).insert(db)
            try self.image("img_3", version: 3).insert(db)
            try self.image("img_2", version: 2).insert(db)
        }
        let (ids, next) = try await fixture.database.read { db in
            (try db.images(in: Self.line).map(\.id), try db.nextImageVersion(in: Self.line))
        }
        #expect(ids == ["img_3", "img_2", "img_1"])
        #expect(next == 4)
        await fixture.remove()
    }

    @Test func reusableVersionsAreReadyOrSupersededNeverDeleting() async throws {
        let fixture = try Fixture()
        try await fixture.database.write { db in
            try self.image("img_old", version: 1, key: "k1", state: .superseded).insert(db)
            try self.image("img_cur", version: 2, key: "k2", current: true).insert(db)
            try self.image("img_gone", version: 3, key: "k1", state: .deleting).insert(db)
            try self.image("img_mid", version: 4, key: "k1", state: .superseded).insert(db)
        }
        let (hit, superseded, miss) = try await fixture.database.read { db in
            (
                try db.reusableImages(withKey: "k2", in: Self.line).map(\.id),
                try db.reusableImages(withKey: "k1", in: Self.line).map(\.id),
                try db.reusableImages(withKey: "zz", in: Self.line).map(\.id)
            )
        }
        #expect(hit == ["img_cur"])
        #expect(superseded == ["img_mid", "img_old"], "newest first, the deleting one left out")
        #expect(miss.isEmpty)
        await fixture.remove()
    }

    @Test func aSupersededVersionCanBecomeCurrentAgain() async throws {
        let fixture = try Fixture()
        try await fixture.database.write { db in
            try self.image("img_1", version: 1, state: .superseded).insert(db)
            try self.image("img_2", version: 2, current: true).insert(db)
            try db.activateImage(id: "img_1")
        }
        let (one, two) = try await fixture.database.read { db in
            (try db.image(id: "img_1"), try db.image(id: "img_2"))
        }
        #expect(one?.current == true)
        #expect(one?.state == .ready)
        #expect(two?.current == false)
        #expect(two?.state == .superseded)
        await fixture.remove()
    }

    @Test func buildsAreFoundByState() async throws {
        let fixture = try Fixture()
        try await fixture.database.write { db in
            try self.build("b1", state: .running, startedAt: 20).insert(db)
            try self.build("b2", state: .running, startedAt: 10).insert(db)
            try self.build("b3", state: .queued).insert(db)
            try self.build("b4", state: .succeeded, startedAt: 5).insert(db)
        }
        let (running, queued, failed, all) = try await fixture.database.read { db in
            (
                try db.runningImageBuilds().map(\.id), try db.imageBuilds(in: .queued).map(\.id),
                try db.imageBuilds(in: .failed).map(\.id),
                try db.imageBuilds(in: Self.line).map(\.id)
            )
        }
        #expect(running == ["b2", "b1"], "the start-up query: oldest start first")
        #expect(queued == ["b3"])
        #expect(failed.isEmpty)
        #expect(all == ["b1", "b2", "b4", "b3"])
        await fixture.remove()
    }

    @Test func activationSwapsCurrentAndSupersedesTheOldVersion() async throws {
        let fixture = try Fixture()
        try await fixture.database.write { db in
            try self.image("img_1", version: 1, current: true).insert(db)
            try self.image("img_2", version: 2).insert(db)
            try db.activateImage(id: "img_2")
        }
        let (one, two, current) = try await fixture.database.read { db in
            (
                try db.image(id: "img_1"), try db.image(id: "img_2"),
                try db.currentImage(in: Self.line)?.id
            )
        }
        #expect(one?.current == false)
        #expect(one?.state == .superseded)
        #expect(two?.current == true)
        #expect(two?.state == .ready)
        #expect(current == "img_2")
        await fixture.remove()
    }

    @Test func activationCutInTheMiddleLeavesTheOldVersionCurrent() async throws {
        let fixture = try Fixture()
        try await fixture.database.write { db in
            try self.image("img_1", version: 1, current: true).insert(db)
            try self.image("img_2", version: 2).insert(db)
        }
        do {
            try await fixture.database.write { db in
                try db.activateImage(id: "img_2", betweenSteps: { throw Cut() })
            }
            Issue.record("the cut was swallowed")
        } catch is Cut {}
        let (one, two) = try await fixture.database.read { db in
            (try db.image(id: "img_1"), try db.image(id: "img_2"))
        }
        #expect(one?.current == true)
        #expect(one?.state == .ready, "the old version was not demoted")
        #expect(two?.current == false)
        await fixture.remove()
    }

    @Test func activationDoesNotTouchOtherLines() async throws {
        let fixture = try Fixture()
        let other = ImageLine.project(projectId: "p_other", agentId: "claude-code", guest: .linux)
        try await fixture.database.write { db in
            try self.image("img_1", version: 1, current: true).insert(db)
            try self.image("img_2", version: 2).insert(db)
            try self.image("img_o", version: 1, current: true, line: other).insert(db)
            try db.activateImage(id: "img_2")
        }
        let otherCurrent = try await fixture.database.read { try $0.currentImage(in: other)?.id }
        #expect(otherCurrent == "img_o")
        await fixture.remove()
    }

    @Test func activationRefusesAnUnknownOrDeletingImage() async throws {
        let fixture = try Fixture()
        try await fixture.database.write { db in
            try self.image("img_1", version: 1, current: true).insert(db)
            try self.image("img_d", version: 2, state: .deleting).insert(db)
        }
        for id in ["img_missing", "img_d"] {
            do {
                try await fixture.database.write { db in try db.activateImage(id: id) }
                Issue.record("\(id) was activated")
            } catch let error as AviaryError {
                #expect(error.code == (id == "img_d" ? .invalidState : .notFound))
            }
        }
        let current = try await fixture.database.read { try $0.currentImage(in: Self.line)?.id }
        #expect(current == "img_1")
        await fixture.remove()
    }

    @Test func aDatabaseOfTheFirstVersionOpensUnchanged() async throws {
        let home = try makeTemporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let folder = try DataFolder.open(home: home)
        let first = try AviaryDatabase(folder: folder)
        try await first.write { db in
            try self.image("img_1", version: 1, current: true).insert(db)
            try self.build("b1", state: .succeeded, startedAt: 1).insert(db)
        }
        let schemaBefore = try await first.read { db in
            try String?.fetchAll(db, sql: "SELECT sql FROM sqlite_master ORDER BY name")
        }
        try await first.close()
        // The image folders may be missing from an older database; opening again adds
        // them and changes nothing in the file.
        let again = try DataFolder.open(home: home)
        let second = try AviaryDatabase(folder: again)
        #expect(
            second.migration
                == .init(
                    fromVersion: SchemaVersion.current, toVersion: SchemaVersion.current,
                    backup: nil))
        let (schemaAfter, kept) = try await second.read { db in
            (
                try String?.fetchAll(db, sql: "SELECT sql FROM sqlite_master ORDER BY name"),
                try db.image(id: "img_1")
            )
        }
        #expect(schemaAfter == schemaBefore)
        #expect(kept == image("img_1", version: 1, current: true))
        try await second.close()
    }
}
