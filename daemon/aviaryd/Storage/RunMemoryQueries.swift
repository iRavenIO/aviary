import AviaryKit
import Foundation
import GRDB

extension GRDB.Database {
    /// Every run of a project and agent with its start, oldest first (a ULID sorts by time). The
    /// Memory tab names the run that saved a state by its place in this list.
    public func runStarts(projectId: String, agentId: String) throws
        -> [(id: RunID, startedAt: EpochMicroseconds?)]
    {
        try Row.fetchAll(
            self,
            sql: "SELECT id, startedAt FROM runs WHERE projectId = ? AND agentId = ? ORDER BY id",
            arguments: [projectId, agentId]
        ).compactMap { row in
            guard let id = RunID(rawValue: row["id"] as String) else { return nil }
            return (id, row["startedAt"] as EpochMicroseconds?)
        }
    }
}
