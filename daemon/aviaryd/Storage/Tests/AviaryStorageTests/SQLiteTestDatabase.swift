import Foundation
import SQLite3

/// A small test-only wrapper over the system SQLite, used to check the DDL of migration 1.
/// Product code reaches the database through GRDB, never through this type.
final class SQLiteTestDatabase {
    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    private var handle: OpaquePointer?
    let url: URL

    /// Opens (and creates) a database file inside a fresh temporary folder.
    init() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("aviary-schema-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        url = folder.appendingPathComponent("test.sqlite")
        guard sqlite3_open(url.path, &handle) == SQLITE_OK else {
            throw Failure(description: "open failed")
        }
    }

    deinit {
        sqlite3_close(handle)
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    /// Runs one or more statements. Throws with SQLite's message on failure.
    func execute(_ sql: String) throws {
        var message: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(handle, sql, nil, nil, &message) == SQLITE_OK else {
            let text = message.map { String(cString: $0) } ?? "unknown error"
            sqlite3_free(message)
            throw Failure(description: text)
        }
    }

    /// Runs a query and returns every row as an array of text values ("" for NULL).
    func rows(_ sql: String) throws -> [[String]] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK else {
            throw Failure(description: String(cString: sqlite3_errmsg(handle)))
        }
        defer { sqlite3_finalize(statement) }
        var result: [[String]] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            var row: [String] = []
            for column in 0..<sqlite3_column_count(statement) {
                if let text = sqlite3_column_text(statement, column) {
                    row.append(String(cString: text))
                } else {
                    row.append("")
                }
            }
            result.append(row)
        }
        return result
    }

    /// Column names and declared types of a table, in order, as `name:TYPE`.
    func columns(of table: String) throws -> [String] {
        try rows("PRAGMA table_info(\(table))").map { "\($0[1]):\($0[2])" }
    }

    /// Primary key column names of a table, in key order.
    func primaryKey(of table: String) throws -> [String] {
        try rows("PRAGMA table_info(\(table))")
            .filter { $0[5] != "0" }
            .sorted { Int($0[5])! < Int($1[5])! }
            .map { $0[1] }
    }
}
