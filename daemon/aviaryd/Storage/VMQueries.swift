import AviaryKit
import Foundation
import GRDB

// What M1 asks of the `vms` table (spec 13.10). Every function runs in the caller's
// transaction.

extension GRDB.Database {
    public func vm(id: VMID) throws -> VM? {
        try VM.fetchOne(self, key: id.rawValue)
    }

    /// VMs in one state, oldest first.
    public func vms(in state: VMState) throws -> [VM] {
        try VM.fetchAll(
            self, sql: "SELECT * FROM vms WHERE state = ? ORDER BY createdAt, id",
            arguments: [state.rawValue])
    }

    /// The VMs a dead daemon left behind: every VM not marked `stopped`. The VM manager marks
    /// them stopped and deletes their folders at start-up (spec 6.4).
    public func vmsLeftRunning() throws -> [VM] {
        try VM.fetchAll(
            self, sql: "SELECT * FROM vms WHERE state <> 'stopped' ORDER BY createdAt, id")
    }

    /// Stopped VMs whose `deleteAfter` is at or before `time` (the VMs `advanced.keepVM` keeps
    /// for 24 hours, spec 13.12).
    public func vmsDue(forDeletionAt time: EpochMicroseconds) throws -> [VM] {
        try VM.fetchAll(
            self,
            sql: """
                SELECT * FROM vms
                WHERE state = 'stopped' AND deleteAfter IS NOT NULL AND deleteAfter <= ?
                ORDER BY deleteAfter, id
                """,
            arguments: [time])
    }

    /// Changes the state of a VM and the times that go with it. A nil time leaves the stored
    /// one as it is. Throws `.notFound` when the VM has no row.
    public func updateVM(
        id: VMID, state: VMState, startedAt: EpochMicroseconds? = nil,
        stoppedAt: EpochMicroseconds? = nil, deleteAfter: EpochMicroseconds? = nil
    ) throws {
        try execute(
            sql: """
                UPDATE vms SET state = ?,
                    startedAt = COALESCE(?, startedAt),
                    stoppedAt = COALESCE(?, stoppedAt),
                    deleteAfter = COALESCE(?, deleteAfter)
                WHERE id = ?
                """,
            arguments: [state.rawValue, startedAt, stoppedAt, deleteAfter, id.rawValue])
        if changesCount == 0 {
            throw AviaryError(.notFound, message: "The VM \(id.rawValue) does not exist.")
        }
    }

    /// Deletes the row of a VM. The id is not given out again: the counter only goes up.
    public func deleteVM(id: VMID) throws {
        try execute(sql: "DELETE FROM vms WHERE id = ?", arguments: [id.rawValue])
    }
}
