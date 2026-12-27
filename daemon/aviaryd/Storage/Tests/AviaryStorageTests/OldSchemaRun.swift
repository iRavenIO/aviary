import AviaryKit
import GRDB

/// The columns of `runs` that migration 20 adds.
private let columnsSinceSchema20 = [
    "keepRunning", "restartRule", "restartCount", "restartWindowStart", "vmDiskKept",
]

extension Database {
    /// Inserts `run` into a database that may not be migrated to schema 20 yet: the columns
    /// added there are left to their defaults.
    func insertRunOfOldSchema(_ run: Run) throws {
        let values = try run.databaseDictionary.filter { !columnsSinceSchema20.contains($0.key) }
        let names = values.keys.sorted()
        let marks = names.map { _ in "?" }.joined(separator: ", ")
        try execute(
            sql: "INSERT INTO runs (\(names.joined(separator: ", "))) VALUES (\(marks))",
            arguments: StatementArguments(names.map { values[$0] ?? .null }))
    }
}
