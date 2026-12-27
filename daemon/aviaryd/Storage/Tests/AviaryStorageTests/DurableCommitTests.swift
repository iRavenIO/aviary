import AviaryKit
import Foundation
import GRDB
import Testing

@testable import AviaryStorage

@Suite struct DurableCommitTests {
    @Test func writerIsDurableAtOpen() async throws {
        let home = try makeTemporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let database = try AviaryDatabase(folder: try DataFolder.open(home: home))
        let values: [Int?] = try await database.write { db in
            [
                try Int.fetchOne(db, sql: "PRAGMA synchronous"),
                try Int.fetchOne(db, sql: "PRAGMA fullfsync"),
                try Int.fetchOne(db, sql: "PRAGMA checkpoint_fullfsync"),
            ]
        }
        #expect(values == [2, 1, 1])
        try await database.close()
    }

    @Test(arguments: [
        ["synchronous": "NORMAL"], ["fullfsync": "OFF"], ["checkpoint_fullfsync": "OFF"],
    ])
    func openFailsWhenASettingDiffers(override: [String: String]) throws {
        let home = try makeTemporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let folder = try DataFolder.open(home: home)
        #expect(throws: AviaryError.self) {
            _ = try AviaryDatabase(folder: folder, pragmaOverrides: override)
        }
    }
}
