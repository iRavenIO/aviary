import AviaryKit
import AviaryStorage
import Foundation

/// The `projects` table behind `ProjectRecords`.
public struct StoredProjectRecords: ProjectRecords {
    private let database: AviaryDatabase
    private let now: @Sendable () -> EpochMicroseconds

    public init(database: AviaryDatabase, now: @escaping @Sendable () -> EpochMicroseconds) {
        self.database = database
        self.now = now
    }

    public func find(path: String) async throws(AviaryError) -> ProjectRecord? {
        try await run { database in
            try await database.read { try $0.project(path: path) }.map(Self.record)
        }
    }

    public func find(id: String) async throws(AviaryError) -> ProjectRecord? {
        try await run { database in
            try await database.read { try $0.project(id: id) }.map(Self.record)
        }
    }

    public func insert(_ record: ProjectRecord) async throws(AviaryError) {
        let row = Project(
            id: record.id, path: record.path, name: record.name,
            volumeId: String(record.volumeID), fileId: String(record.fileID),
            configValid: true, createdAt: now())
        try await run { database in
            try await database.write { try $0.insertProject(row) }
        }
    }

    public func setIdentity(id: String, volumeID: UInt64, fileID: UInt64) async throws(AviaryError)
    {
        try await run { database in
            try await database.write {
                try $0.setProjectIdentity(
                    id: id, volumeId: String(volumeID), fileId: String(fileID))
            }
        }
    }

    // A row written before M2 has no volume or file id; it reads as 0, which matches no folder.
    private static func record(_ row: Project) -> ProjectRecord {
        ProjectRecord(
            id: row.id, path: row.path, name: row.name,
            volumeID: row.volumeId.flatMap(UInt64.init) ?? 0,
            fileID: row.fileId.flatMap(UInt64.init) ?? 0)
    }

    private func run<T: Sendable>(
        _ body: (AviaryDatabase) async throws -> T
    ) async throws(AviaryError) -> T {
        do {
            return try await body(database)
        } catch let error as AviaryError {
            throw error
        } catch {
            throw AviaryError(.internal, message: "The project records could not be used: \(error)")
        }
    }
}
