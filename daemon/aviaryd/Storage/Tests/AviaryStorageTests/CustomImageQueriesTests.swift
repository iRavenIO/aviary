import AviaryKit
import Foundation
import GRDB
import Testing

@testable import AviaryStorage

/// Migration 8 and the custom image queries (premium plan, phase E, 1.4 to 1.6 and 1.8).
@Suite struct CustomImageQueriesTests {
    private static let generator = ULIDGenerator()

    private func project(_ id: String = "p-abc123", path: String = "/work/p") -> Project {
        Project(id: id, path: path, name: "p", configValid: true, createdAt: 5)
    }

    private func image(
        project: String = "p-abc123", agent: String = "claude-code", tag: String? = nil
    ) -> CustomImage {
        let id = CustomImageID(generator: Self.generator)
        return CustomImage(
            id: id, projectId: project, projectPath: "/work/p", agentId: agent,
            baseImageId: "base_x", tag: tag, digest: String(repeating: "a", count: 64),
            sizeBytes: 10, path: "images/custom/\(id.rawValue)", createdAt: 7,
            buildId: "build_x")
    }

    /// A database at the newest schema with two projects, in a temporary home.
    private func withDatabase(_ body: (AviaryDatabase) async throws -> Void) async throws {
        let home = try makeTemporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let database = try AviaryDatabase(folder: try DataFolder.open(home: home))
        try await database.write { db in
            try db.insertProject(project())
            try db.insertProject(project("p-other1", path: "/work/q"))
        }
        try await body(database)
        try await database.close()
    }

    private func code(of error: any Error) -> AviaryError.Code? {
        (error as? AviaryError)?.code
    }

    private func count(_ database: AviaryDatabase) async throws -> Int {
        try await database.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM custom_images") ?? 0
        }
    }

    // MARK: Migration

    @Test func schemaIsEight() {
        #expect(Migration0008.version == 8)
        #expect(Migrations.all.last?.version == SchemaVersion.current)
    }

    /// The fix-up gives old base rows the agent and leaves every other row alone; run again it
    /// changes nothing.
    @Test func fixUpSetsTheAgentOnceAndIsANoOpAfter() async throws {
        let home = try makeTemporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let folder = try DataFolder.open(home: home)
        let first = try AviaryDatabase(folder: folder, migrations: Array(Migrations.all.prefix(7)))
        @Sendable func row(_ id: String, _ kind: ImageKind, agent: String?) -> Image {
            Image(
                id: id, kind: kind, baseDefinition: kind == .base ? "default" : nil,
                projectId: kind == .project ? "p-abc123" : nil, agentId: agent, guest: .linux,
                version: 1, imageKey: "k", state: .ready, current: true, path: "images/\(id)")
        }
        try await first.write { db in
            try row("base_old", .base, agent: nil).insert(db)
            try row("base_codex", .base, agent: "codex").insert(db)
            try row("img_none", .project, agent: nil).insert(db)
        }
        try await first.close()

        let second = try AviaryDatabase(folder: folder)
        #expect(second.migration.toVersion == SchemaVersion.current)
        let agents = try await second.read { db in
            try [String: String?](
                uniqueKeysWithValues: Row.fetchAll(db, sql: "SELECT id, agentId FROM images").map {
                    ($0["id"] as String, $0["agentId"] as String?)
                })
        }
        #expect(agents == ["base_old": "claude-code", "base_codex": "codex", "img_none": nil])
        let changed = try await second.write { db in
            try db.execute(
                sql:
                    "UPDATE images SET agentId = 'claude-code' WHERE kind = 'base' AND agentId IS NULL"
            )
            return db.changesCount
        }
        #expect(changed == 0)
        try await second.close()
    }

    // MARK: Version rule

    @Test func versionRuleForNewEditAndOldMinor() async throws {
        try await withDatabase { database in
            let versions = try await database.write { db in
                var out: [String] = []
                out.append(try db.insertCustomImage(image(), mode: .new).versionText)
                out.append(try db.insertCustomImage(image(tag: "beta"), mode: .new).versionText)
                out.append(
                    try db.insertCustomImage(image(), mode: .edit, sourceMinor: 0).versionText)
                out.append(
                    try db.insertCustomImage(image(), mode: .edit, sourceMinor: 1).versionText)
                out.append(
                    try db.insertCustomImage(image(), mode: .edit, sourceMinor: 0).versionText)
                out.append(try db.insertCustomImage(image(), mode: .new).versionText)
                return out
            }
            #expect(versions == ["v0.0.1", "v0.1.0", "v0.0.2", "v0.1.1", "v0.0.3", "v0.2.0"])
            try await database.read { db in
                let all = try db.customImages(projectId: "p-abc123", agentId: "claude-code")
                #expect(all.map(\.versionText).first == "v0.2.0")
                #expect(all.allSatisfy { $0.major == 0 })
                // An Edit keeps the series tag.
                #expect(all.filter { $0.minor == 1 }.map(\.tag) == ["beta", "beta"])
                let newest = try db.newestCustomImage(projectId: "p-abc123", agentId: "claude-code")
                #expect(newest?.versionText == "v0.2.0")
                let tagged = try db.newestCustomImage(
                    projectId: "p-abc123", agentId: "claude-code", tag: "beta")
                #expect(tagged?.versionText == "v0.1.1")
                // Another agent has no image yet.
                #expect(try db.newestCustomImage(projectId: "p-abc123", agentId: "codex") == nil)
            }
        }
    }

    @Test func firstImageOfAnotherAgentIsV001() async throws {
        try await withDatabase { database in
            let version = try await database.write { db in
                try db.insertCustomImage(image(), mode: .new)
                return try db.insertCustomImage(image(agent: "codex"), mode: .new).versionText
            }
            #expect(version == "v0.0.1")
        }
    }

    @Test func editOfAMissingSeriesIsRefused() async throws {
        try await withDatabase { database in
            await #expect {
                try await database.write { db in
                    try db.insertCustomImage(image(), mode: .edit, sourceMinor: 0)
                }
            } throws: { code(of: $0) == .notFound }
            await #expect {
                try await database.write { db in try db.insertCustomImage(image(), mode: .edit) }
            } throws: { code(of: $0) == .configInvalid }
            let stored = try await count(database)
            #expect(stored == 0)
        }
    }

    // MARK: Tags

    @Test func tagIsUniquePerProjectAndAgent() async throws {
        try await withDatabase { database in
            let second = try await database.write { db in
                try db.insertCustomImage(image(tag: "stable"), mode: .new)
                // Same tag for another agent and for another project is fine.
                try db.insertCustomImage(image(agent: "codex", tag: "stable"), mode: .new)
                try db.insertCustomImage(image(project: "p-other1", tag: "stable"), mode: .new)
                return try db.insertCustomImage(image(), mode: .new)
            }
            await #expect {
                try await database.write { db in
                    try db.insertCustomImage(image(tag: "stable"), mode: .new)
                }
            } throws: { code(of: $0) == .conflict }
            await #expect {
                try await database.write { db in
                    try db.renameCustomImageTag(id: second.id, newTag: "stable")
                }
            } throws: { code(of: $0) == .conflict }
            #expect(try await count(database) == 4)
        }
    }

    @Test func renameTagRenamesTheWholeSeriesAndEmptyRemovesIt() async throws {
        try await withDatabase { database in
            try await database.write { db in
                let first = try db.insertCustomImage(image(tag: "one"), mode: .new)
                try db.insertCustomImage(image(), mode: .edit, sourceMinor: 0)
                try db.insertCustomImage(image(), mode: .new)
                try db.renameCustomImageTag(id: first.id, newTag: "two")
                var tags = try db.customImages(projectId: "p-abc123", agentId: "claude-code")
                    .map(\.tag)
                #expect(tags == [nil, "two", "two"])
                try db.renameCustomImageTag(id: first.id, newTag: "")
                tags = try db.customImages(projectId: "p-abc123", agentId: "claude-code").map(\.tag)
                #expect(tags == [nil, nil, nil])
            }
        }
    }

    /// Security: a path-like, upper case, too long or non-ASCII tag is refused at every entry,
    /// and nothing is stored.
    @Test(arguments: [
        "../x", "a/b", "..", "a..b", "a\u{0}b", "Abc", "a b", ".a", "-a", "é",
        String(repeating: "a", count: 33),
    ])
    func badTagIsRefusedEverywhere(tag: String) async throws {
        #expect(!CustomImageTagRule.isValid(tag))
        try await withDatabase { database in
            let kept = try await database.write { db in
                try db.insertCustomImage(image(), mode: .new)
            }
            await #expect {
                try await database.write { db in
                    try db.insertCustomImage(image(tag: tag), mode: .new)
                }
            } throws: { code(of: $0) == .configInvalid }
            await #expect {
                try await database.write { db in
                    try db.renameCustomImageTag(id: kept.id, newTag: tag)
                }
            } throws: { code(of: $0) == .configInvalid }
            await #expect {
                try await database.read { db in
                    try db.newestCustomImage(
                        projectId: "p-abc123", agentId: "claude-code", tag: tag)
                }
            } throws: { code(of: $0) == .configInvalid }
            await #expect {
                try await database.write { db in
                    try db.setCustomImageChoice(
                        .tag(tag), projectId: "p-abc123", agentId: "claude-code")
                }
            } throws: { code(of: $0) == .configInvalid }
            let (rows, tagOfKept, choices) = try await database.read { db in
                (
                    try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM custom_images") ?? 0,
                    try db.customImage(id: kept.id)?.tag,
                    try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM custom_image_choices") ?? 0
                )
            }
            #expect(rows == 1 && tagOfKept == nil && choices == 0)
        }
    }

    @Test(arguments: ["a", "v1", "release-1.2_x", String(repeating: "z", count: 32)])
    func goodTagIsAccepted(tag: String) {
        #expect(CustomImageTagRule.isValid(tag))
    }

    // MARK: Limits and CHECKs

    @Test func twentyFirstVersionIsRefused() async throws {
        try await withDatabase { database in
            try await database.write { db in
                try db.insertCustomImage(image(), mode: .new)
                for _ in 1..<20 { try db.insertCustomImage(image(), mode: .edit, sourceMinor: 0) }
            }
            #expect(try await count(database) == 20)
            await #expect {
                try await database.write { db in try db.insertCustomImage(image(), mode: .new) }
            } throws: { error in
                code(of: error) == .capacity
                    && (error as? AviaryError)?.message.contains("Delete") == true
            }
            #expect(try await count(database) == 20)
            // Another agent of the same project is not held by that limit.
            _ = try await database.write { db in
                try db.insertCustomImage(image(agent: "codex"), mode: .new)
            }
        }
    }

    /// The store refuses rows that skip the queries: major other than 0, v0.0.0, a bad tag, an
    /// unknown project, a state outside the list.
    @Test(arguments: [
        "major = 1", "minor = 0, patch = 0", "tag = '../x'", "tag = 'A'", "projectId = 'p-none'",
        "state = 'superseded'", "guest = 'macos'",
    ])
    func storeChecksRefuseForgedRows(change: String) async throws {
        try await withDatabase { database in
            let stored = try await database.write { db in
                try db.insertCustomImage(image(), mode: .new)
            }
            await #expect(throws: (any Error).self) {
                try await database.write { db in
                    try db.execute(
                        sql: "UPDATE custom_images SET \(change) WHERE id = ?",
                        arguments: [stored.id.rawValue])
                }
            }
            let kept = try await database.read { db in try db.customImage(id: stored.id) }
            #expect(kept == stored)
        }
    }

    // MARK: Delete

    @Test func rowGoesOnlyAfterItIsMarkedDeleting() async throws {
        try await withDatabase { database in
            let stored = try await database.write { db in
                try db.insertCustomImage(image(), mode: .new)
            }
            await #expect {
                try await database.write { db in try db.deleteCustomImageRow(id: stored.id) }
            } throws: { code(of: $0) == .invalidState }
            try await database.write { db in
                try db.markCustomImageDeleting(id: stored.id)
                // A version being deleted is never the newest.
                #expect(
                    try db.newestCustomImage(projectId: "p-abc123", agentId: "claude-code") == nil)
                try db.deleteCustomImageRow(id: stored.id)
            }
            #expect(try await count(database) == 0)
            let unknown = CustomImageID(generator: Self.generator)
            await #expect {
                try await database.write { db in try db.markCustomImageDeleting(id: unknown) }
            } throws: { code(of: $0) == .notFound }
        }
    }

    // MARK: Choices

    @Test func choiceDefaultsToNewestAndRoundTrips() async throws {
        try await withDatabase { database in
            try await database.write { db in
                #expect(
                    try db.customImageChoice(projectId: "p-abc123", agentId: "claude-code")
                        == .newest)
                try db.setCustomImageChoice(
                    .tag("stable"), projectId: "p-abc123", agentId: "claude-code")
                #expect(
                    try db.customImageChoice(projectId: "p-abc123", agentId: "claude-code")
                        == .tag("stable"))
                try db.setCustomImageChoice(.none, projectId: "p-abc123", agentId: "claude-code")
                #expect(
                    try db.customImageChoice(projectId: "p-abc123", agentId: "claude-code") == .none
                )
                #expect(
                    try db.customImageChoice(projectId: "p-abc123", agentId: "codex") == .newest)
            }
            for forged in ["tag:", "latest", "TAG:x"] {
                await #expect(throws: (any Error).self) {
                    try await database.write { db in
                        try db.execute(
                            sql:
                                "INSERT INTO custom_image_choices (projectId, agentId, choice) VALUES ('p-abc123', 'codex', ?)",
                            arguments: [forged])
                    }
                }
            }
        }
    }

    @Test func storedChoiceParse() {
        #expect(CustomImageStoredChoice(rawValue: "newest") == .newest)
        #expect(CustomImageStoredChoice(rawValue: "none") == CustomImageStoredChoice.none)
        #expect(CustomImageStoredChoice(rawValue: "tag:v1") == .tag("v1"))
        #expect(CustomImageStoredChoice(rawValue: "tag:../x") == nil)
        #expect(CustomImageStoredChoice(rawValue: "tag:") == nil)
        #expect(CustomImageStoredChoice(rawValue: "Newest") == nil)
    }

    // MARK: Id

    @Test func customImageIdRoundTrip() throws {
        let id = CustomImageID(generator: Self.generator)
        #expect(id.rawValue.hasPrefix("cimg_"))
        #expect(CustomImageID(rawValue: id.rawValue) == id)
        let data = try JSONEncoder().encode(id)
        #expect(try JSONDecoder().decode(CustomImageID.self, from: data) == id)
        #expect(CustomImageID(rawValue: "img_" + id.ulid.string) == nil)
        #expect(CustomImageID(rawValue: "cimg_../x") == nil)
        #expect(ImageID(rawValue: id.rawValue) == nil)
        #expect(BaseImageID(rawValue: id.rawValue) == nil)
    }
}
