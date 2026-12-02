import AviaryKit
import Foundation
import GRDB

// What M2 asks of the `projects` table (spec 13.10). Every function runs in the caller's
// transaction.

extension GRDB.Database {
    public func insertProject(_ project: Project) throws {
        try project.insert(self)
    }

    public func project(id: String) throws -> Project? {
        try Project.fetchOne(self, key: id)
    }

    public func project(path: String) throws -> Project? {
        try Project.fetchOne(self, sql: "SELECT * FROM projects WHERE path = ?", arguments: [path])
    }

    /// Sets `lastRunAt`. Throws `.notFound` when the project has no row.
    public func touchProject(id: String, lastRunAt: EpochMicroseconds) throws {
        try execute(
            sql: "UPDATE projects SET lastRunAt = ? WHERE id = ?", arguments: [lastRunAt, id])
        if changesCount == 0 {
            throw AviaryError(.notFound, message: "The project \(id) does not exist.")
        }
    }

    /// Sets the folder identity of a project. Throws `.notFound` when the project has no row.
    public func setProjectIdentity(id: String, volumeId: String, fileId: String) throws {
        try execute(
            sql: "UPDATE projects SET volumeId = ?, fileId = ? WHERE id = ?",
            arguments: [volumeId, fileId, id])
        if changesCount == 0 {
            throw AviaryError(.notFound, message: "The project \(id) does not exist.")
        }
    }
}
