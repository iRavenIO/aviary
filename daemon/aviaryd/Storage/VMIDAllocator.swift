import AviaryKit
import Foundation
import GRDB

/// Gives out VM ids: `vm-` and a counter that only goes up (ruling Q13).
///
/// The counter lives in `app_state` under the key `vmCounter`, so deleting a VM row never frees
/// its number. The allocation runs in a write transaction, so two callers never get the same
/// id.
public struct VMIDAllocator: Sendable {
    public static let counterKey = "vmCounter"

    private let database: AviaryDatabase

    public init(database: AviaryDatabase) {
        self.database = database
    }

    /// The next id.
    public func next() async throws -> VMID {
        try await database.write { db in try db.allocateVMID() }
    }
}

extension GRDB.Database {
    /// Takes the next VM id in the caller's transaction. Use it to allocate the id and insert
    /// the VM row in one transaction.
    ///
    /// Spec is silent: if the stored counter is lower than the highest id in `vms` (a database
    /// edited by hand), the larger value wins, so an id of a live row is never given out.
    public func allocateVMID() throws -> VMID {
        let stored = try String.fetchOne(
            self, sql: "SELECT value FROM app_state WHERE key = ?",
            arguments: [VMIDAllocator.counterKey])
        var last = 0
        if let stored {
            guard let value = Int(stored), value >= 0 else {
                throw AviaryError(
                    .internal,
                    message:
                        "The VM counter in the database holds \"\(stored)\", which is not a number."
                )
            }
            last = value
        }
        for text in try String.fetchAll(self, sql: "SELECT id FROM vms") {
            if let number = VMID(rawValue: text).number { last = max(last, number) }
        }
        let next = last + 1
        try execute(
            sql: "INSERT OR REPLACE INTO app_state (key, value) VALUES (?, ?)",
            arguments: [VMIDAllocator.counterKey, String(next)])
        guard let id = VMID(number: next) else {
            throw AviaryError(.internal, message: "The VM counter overflowed.")
        }
        return id
    }
}
