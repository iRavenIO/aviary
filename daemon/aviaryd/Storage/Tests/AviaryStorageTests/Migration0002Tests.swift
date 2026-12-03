import AviaryKit
import Foundation
import GRDB
import Testing

@testable import AviaryStorage

/// Migration 2 on a database that Migration 1 made, with rows in `credentials`.
@Suite struct Migration0002Tests {
    @Test func existingRowsGetTheirKindAndTheDefaultPrefix() async throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("aviary-m2-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let folder = try DataFolder.open(home: home)

        let first = try AviaryDatabase(
            folder: folder,
            migrations: [Migration(version: Migration0001.version, sql: Migration0001.sql)])
        try await first.write { db in
            try db.execute(
                sql: """
                    INSERT INTO credentials (id, label, header, format, hosts, createdAt)
                    VALUES ('api', 'API', 'x-api-key', '{secret}', '["api.example.com"]', 1),
                        ('git', 'Git', 'authorization', 'Basic {secret}', '["github.com"]', 2),
                        ('near', 'Near', 'authorization', 'Bearer {secret}', '["a.example"]', 3)
                    """)
        }
        try await first.close()

        let second = try AviaryDatabase(
            folder: folder,
            migrations: [
                Migration(version: Migration0001.version, sql: Migration0001.sql),
                Migration(version: Migration0002.version, sql: Migration0002.sql),
            ])
        #expect(second.migration.fromVersion == 1)
        #expect(second.migration.toVersion == 2)
        let rows = try await second.read { db in
            try Row.fetchAll(
                db, sql: "SELECT id, kind, placeholderPrefix, label FROM credentials ORDER BY id"
            ).map { row -> [String] in
                [row["id"], row["kind"], row["placeholderPrefix"], row["label"]]
            }
        }
        #expect(rows.map { $0[0] } == ["api", "git", "near"])
        #expect(rows.map { $0[1] } == ["header", "basic", "header"])
        #expect(rows.allSatisfy { $0[2] == "avx_ph_" })
        #expect(rows.map { $0[3] } == ["API", "Git", "Near"])

        // Security negative test: the column refuses a kind that is not header or basic.
        await #expect(throws: (any Error).self) {
            try await second.write { db in
                try db.execute(sql: "UPDATE credentials SET kind = 'other' WHERE id = 'api'")
            }
        }
        try await second.close()
    }
}
