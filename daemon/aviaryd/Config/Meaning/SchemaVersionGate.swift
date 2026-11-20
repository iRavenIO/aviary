import AviaryKit
import Foundation

/// The schema number check of spec 13.6, as the first version reads it.
///
/// A file whose `schema` is newer than this version knows is refused with the message of 13.6.
/// The specification migrates an older file in memory; the first version has no migrations
/// (ADR 0006, ruling Q2), so an older file is refused too.
///
/// Run it before the schema pass: the schema number chooses the schema file, so a file with
/// another number cannot be checked against this version's schemas. A missing `schema`, one of
/// the wrong type or a negative one is left to the schema pass, which reports it.
public enum SchemaVersionGate {
    /// The only schema number this version reads.
    public static let current = 1

    /// The message of spec 13.6 for a newer file, without the full stop a diagnostic leaves out.
    public static let newerProblem = "This file was written by a newer Aviary"

    /// The words that refuse an older file (ruling Q2).
    public static let olderProblem = "migrations are not available in this version"

    /// The diagnostic for `root`, the root node of one file, or `nil` when its schema number is
    /// the current one or is not an integer of 0 or more. A number whose fraction is zero
    /// (`2.0`) is an integer here, as in the schema pass.
    public static func check(_ root: ConfigNode) -> Diagnostic? {
        guard let entry = root.entry("schema"), let number = entry.value.wholeNumber, number >= 0,
            number != current
        else { return nil }
        let mark = entry.value.mark
        let problem: String
        let hint: String
        if number > current {
            problem = "\(newerProblem) (schema \(number); this version reads schema \(current))"
            hint = "update Aviary, or use a file written for schema \(current)"
        } else {
            problem = "schema \(number) is older than \(current), and \(olderProblem)"
            hint = "rewrite the file for schema \(current)"
        }
        return Diagnostic(
            filePath: mark.file, line: mark.line, column: mark.column, keyPath: "schema",
            problem: problem, hint: hint)
    }
}
