import AviaryKit
import AviaryStorage
import Foundation
import Testing

@testable import AviaryWorkspace

@Suite struct StoredProjectRecordsTests {
    private func records() throws -> (StoredProjectRecords, URL) {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("aviary-records-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let database = try AviaryDatabase(folder: try DataFolder.open(home: home))
        return (StoredProjectRecords(database: database, now: { 1_700_000_000_000_000 }), home)
    }

    @Test func anInsertedProjectIsFoundByPathAndById() async throws {
        let (records, home) = try records()
        defer { try? FileManager.default.removeItem(at: home) }
        let record = ProjectRecord(
            id: "app-0a1b2c", path: "/tmp/somewhere/app", name: "app",
            volumeID: UInt64.max, fileID: 42)
        try await records.insert(record)
        #expect(try await records.find(path: "/tmp/somewhere/app") == record)
        #expect(try await records.find(id: "app-0a1b2c") == record)
        #expect(try await records.find(path: "/tmp/somewhere/other") == nil)
        #expect(try await records.find(id: "app-ffffff") == nil)
    }

    @Test func setIdentityChangesOnlyTheIdentityAndRefusesAnUnknownId() async throws {
        let (records, home) = try records()
        defer { try? FileManager.default.removeItem(at: home) }
        try await records.insert(
            ProjectRecord(
                id: "app-0a1b2c", path: "/tmp/somewhere/app", name: "app", volumeID: 7,
                fileID: 42))
        try await records.setIdentity(id: "app-0a1b2c", volumeID: 8, fileID: UInt64.max)
        #expect(
            try await records.find(id: "app-0a1b2c")
                == ProjectRecord(
                    id: "app-0a1b2c", path: "/tmp/somewhere/app", name: "app", volumeID: 8,
                    fileID: UInt64.max))
        await #expect(throws: AviaryError.self) {
            try await records.setIdentity(id: "app-ffffff", volumeID: 1, fileID: 1)
        }
    }

    @Test func aSecondProjectOnOnePathIsRefused() async throws {
        let (records, home) = try records()
        defer { try? FileManager.default.removeItem(at: home) }
        try await records.insert(
            ProjectRecord(id: "app-0a1b2c", path: "/tmp/p", name: "app", volumeID: 1, fileID: 2))
        await #expect(throws: AviaryError.self) {
            try await records.insert(
                ProjectRecord(
                    id: "app-111111", path: "/tmp/p", name: "app", volumeID: 1, fileID: 2))
        }
    }
}
