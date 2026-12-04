import AviaryKit
import AviaryStorage
import Foundation
import Testing

@testable import AviaryImages

/// Ruling K2 of the M5 wave 11 plan: the base state and what a run start must do about it.
@Suite struct BaseImageCheckTests {
    typealias F = ImageFixtures

    static let guestNow = "0.1.0+aaaaaaaaaaaa"

    static func expected(key: String? = F.key("b"), agent: String = "1.0.0") -> BaseExpectation {
        BaseExpectation(
            agentId: "claude-code", baseDefinition: "ubuntu-24.04", key: key,
            agentVersion: agent, guestVersion: guestNow)
    }

    static func base(manifest: [String: String]? = nil, key: Character = "b") -> Image {
        var image = F.base(1, current: true)
        image.imageKey = F.key(key)
        image.manifest = manifest.map { .object($0.mapValues { .string($0) }) }
        return image
    }

    static func always(_: Image) -> Bool { true }

    @Test func noVersionIsMissing() {
        let state = BaseImageCheck.state(
            versions: [], builds: [], expected: Self.expected(), hasDisk: Self.always)
        #expect(state == .missing)
        #expect(
            BaseImageCheck.need(
                versions: [], expected: Self.expected(), autoRebuild: false,
                hasDisk: Self.always) == .missing,
            "a missing base is built even with autoRebuild off")
    }

    @Test func aVersionWithoutItsDiskOrNotReadyIsMissing() {
        let base = Self.base()
        #expect(
            BaseImageCheck.state(
                versions: [base], builds: [], expected: Self.expected(), hasDisk: { _ in false })
                == .missing)
        var failed = base
        failed.state = .deleting
        #expect(
            BaseImageCheck.need(
                versions: [failed], expected: Self.expected(), autoRebuild: true,
                hasDisk: Self.always) == .missing)
    }

    @Test func theSameKeyIsCurrent() {
        let state = BaseImageCheck.state(
            versions: [Self.base()], builds: [], expected: Self.expected(), hasDisk: Self.always)
        #expect(state == .current)
        #expect(
            BaseImageCheck.need(
                versions: [Self.base()], expected: Self.expected(), autoRebuild: true,
                hasDisk: Self.always) == .none)
    }

    @Test func anotherKeyIsOutOfDate() {
        let old = Self.base(key: "c")
        #expect(
            BaseImageCheck.state(
                versions: [old], builds: [], expected: Self.expected(), hasDisk: Self.always)
                == .outOfDate)
        #expect(
            BaseImageCheck.need(
                versions: [old], expected: Self.expected(), autoRebuild: true,
                hasDisk: Self.always) == .outOfDate)
    }

    @Test func autoRebuildOffUsesAnOutOfDateBaseAsItIs() {
        let old = Self.base(key: "c")
        #expect(
            BaseImageCheck.need(
                versions: [old], expected: Self.expected(), autoRebuild: false,
                hasDisk: Self.always) == .none)
    }

    @Test func withoutAKeyAnotherGuestHashIsOutOfDate() {
        let old = Self.base(manifest: [
            "agentVersion": "1.0.0", "guestVersion": "0.1.0+bbbbbbbbbbbb",
        ])
        #expect(BaseImageCheck.isOutOfDate(old, expected: Self.expected(key: nil)))
        // Only the hash counts: another app version with the same binary is current.
        let same = Self.base(manifest: [
            "agentVersion": "1.0.0", "guestVersion": "0.2.0+aaaaaaaaaaaa",
        ])
        #expect(!BaseImageCheck.isOutOfDate(same, expected: Self.expected(key: nil)))
    }

    @Test func withoutAKeyAnotherAgentVersionIsOutOfDate() {
        let old = Self.base(manifest: ["agentVersion": "0.9.0", "guestVersion": Self.guestNow])
        #expect(BaseImageCheck.isOutOfDate(old, expected: Self.expected(key: nil)))
        #expect(
            !BaseImageCheck.isOutOfDate(Self.base(), expected: Self.expected(key: nil)),
            "a version with no manifest cannot be judged and counts as current")
    }

    @Test(arguments: [BuildState.queued, .running])
    func anActiveBuildIsBuilding(state: BuildState) {
        let build = F.build("1", state: state)
        #expect(
            BaseImageCheck.state(
                versions: [Self.base()], builds: [build], expected: Self.expected(),
                hasDisk: Self.always) == .building)
        let ended = F.build("2", state: .failed, endedAt: F.now)
        #expect(
            BaseImageCheck.state(
                versions: [], builds: [ended], expected: Self.expected(), hasDisk: Self.always)
                == .missing)
    }

    /// The key from the verified OS image on disk is the key a base build records.
    @Test func theExpectationKeyIsTheBuildKey() async throws {
        let h = try await BaseHarness()
        #expect(
            h.builder.expectation(agent: BaseHarness.agent, baseDefinition: "ubuntu-24.04").key
                == nil,
            "no verified OS image on disk: no key, nothing downloaded")
        let download = OSImageDownload(
            release: "20261101", image: "noble.img",
            imagePath: h.builder.downloadFolder.appendingPathComponent("noble.img").path,
            sha256: F.key("f"), bytes: 10, cached: true)
        try FileManager.default.createDirectory(
            at: h.builder.downloadFolder, withIntermediateDirectories: true)
        let marker = """
            {"release":"20261101","image":"noble.img","imagePath":"\(download.imagePath)",\
            "sha256":"\(download.sha256)","bytes":10,"cached":true}
            """
        try Data(marker.utf8).write(
            to: h.builder.downloadFolder.appendingPathComponent(BaseImageBuilder.verifiedMarkerName)
        )
        let expectation = h.builder.expectation(
            agent: BaseHarness.agent, baseDefinition: "ubuntu-24.04")
        let request = BaseBuildRequest(agent: BaseHarness.agent, baseDefinition: "ubuntu-24.04")
        #expect(expectation.key == (try h.builder.baseImageKey(request, download: download)))
        #expect(expectation.guestVersion == h.guest.version)
        #expect(expectation.agentVersion == BaseHarness.agent.install.version)
        await h.remove()
    }

    /// A base build beside a run: retention keeps the base an active run chose but has not
    /// cloned yet, and a base while a run has not chosen its image yet.
    @Test func activeRunsHoldTheirBase() async throws {
        let h = try await BaseHarness()
        let id = F.baseID(1)
        func run(_ state: RunState, image: String?) -> Run {
            var run = Run(
                id: RunID(generator: ULIDGenerator()), projectId: "p-abc123",
                agentId: "claude-code", state: state, cwd: "/work/p", profile: "default",
                filesystemMode: .isolated, guestUser: .agent, networkMode: .allowlist,
                changeApply: .manual)
            run.imageId = image.flatMap { AnyImageID(rawValue: $0) }
            return run
        }
        func holds() async throws -> Bool {
            try await h.database.read { db in try BaseImageBuilder.activeRunsHold(db, id) }
        }
        #expect(try await holds() == false)
        let ended = run(.completed, image: id)
        try await h.database.write { db in try db.insertRun(ended) }
        #expect(try await holds() == false, "an ended run holds nothing")
        let other = run(.running, image: F.baseID(2))
        try await h.database.write { db in try db.insertRun(other) }
        #expect(try await holds() == false, "a run on another base does not hold this one")
        let starting = run(.starting, image: id)
        try await h.database.write { db in try db.insertRun(starting) }
        #expect(try await holds())
        await h.remove()

        let fresh = try await BaseHarness()
        let queued = run(.queued, image: nil)
        try await fresh.database.write { db in try db.insertRun(queued) }
        #expect(
            try await fresh.database.read { db in try BaseImageBuilder.activeRunsHold(db, id) },
            "a run that has not chosen its image yet holds every base")
        await fresh.remove()
    }

    /// Review 1, L3: a guest version in an older format, without `+`, is not judged.
    @Test func aGuestVersionWithoutItsHashIsNotJudged() {
        let old = Self.base(manifest: ["agentVersion": "1.0.0", "guestVersion": "0.1.0"])
        #expect(!BaseImageCheck.isOutOfDate(old, expected: Self.expected(key: nil)))
    }

    /// Review 1, H1: the run that waited for a base build holds the old version while it is
    /// queued; once it has ended, retention of every line removes the old version.
    @Test func theOldBaseGoesOnceTheRunThatHeldItEnded() async throws {
        let h = try await BaseHarness()
        let old = try await BuildHarness.installBase(in: h.folder, database: h.database)
        let new = try await BuildHarness.installBase(in: h.folder, database: h.database)
        let newID = new.id
        try await h.database.write { db in try db.activateImage(id: newID) }
        var run = Run(
            id: RunID(generator: ULIDGenerator()), projectId: "p-abc123", agentId: "claude-code",
            state: .queued, cwd: "/work/p", profile: "default", filesystemMode: .isolated,
            guestUser: .agent, networkMode: .allowlist, changeApply: .manual)
        let queued = run
        try await h.database.write { db in try db.insertRun(queued) }
        #expect(await h.builder.applyRetention(BaseHarness.line).isEmpty, "the queued run holds")
        #expect(await h.builder.applyRetentionToAllLines().isEmpty)

        run.state = .completed
        run.imageId = AnyImageID(rawValue: newID)
        let ended = run
        try await h.database.write { db in
            try db.execute(
                sql: "UPDATE runs SET state = 'completed', imageId = ? WHERE id = ?",
                arguments: [newID, ended.id.rawValue])
        }
        let deleted = await h.builder.applyRetentionToAllLines()
        let left = try await h.bases().map(\.id)
        await h.remove()
        #expect(deleted == [old.id])
        #expect(left == [newID])
    }
}
