import AviaryKit
import Foundation

/// The keys of revision 1 of the specification (spec 13.6, 19.3, test CF-9).
///
/// Revision 1 was never released, but its key names are recognised and refused with the key
/// that replaced each one, so an old note or snippet cannot silently do nothing. The
/// replacements are those of ruling Q7.
///
/// Run it before the schema pass, which would report these keys as unknown without naming the
/// replacement. The keys are looked for at their revision-1 place only (from the root of the
/// file), in a file of any kind.
public enum LegacyKeys {
    /// One revision-1 key and the key that replaced it.
    public struct Key: Sendable {
        /// The revision-1 key path; `<id>` stands for any project id.
        public let path: String
        /// The key that replaced it.
        public let replacement: String
        /// Where the replacement is written, when not in the same file.
        public let place: Place

        let pattern: GateKeyPattern
    }

    /// Where a replacement key is written.
    public enum Place: Sendable, Hashable {
        /// In the same file.
        case sameFile
        /// In the Project file of the project named by the `<id>` step.
        case projectFile
    }

    // swift-format-ignore
    /// The table, in the order of spec 13.6.
    public static let keys: [Key] = [
        key("changes.autoApprove", "run.changes.apply"),
        key("changes.autoApplyTiming", "run.changes.apply"),
        key("changes.reviewTiming", "run.changes.review"),
        key("projects.<id>.autoApprove", "run.changes.apply", place: .projectFile),
        key("vm.defaultGuest", "image.os"),
    ]

    private static func key(_ path: String, _ replacement: String, place: Place = .sameFile)
        -> Key
    {
        Key(path: path, replacement: replacement, place: place, pattern: GateKeyPattern(path))
    }

    /// The diagnostics of `root`, the root node of one file, in file order: one per
    /// revision-1 key found, placed at the key.
    public static func check(_ root: ConfigNode) -> [Diagnostic] {
        var found: [Diagnostic] = []
        root.walk { path, located in
            guard let key = keys.first(where: { $0.pattern.matches(path) }) else { return }
            let mark = located.keyMark ?? located.valueMark
            found.append(
                Diagnostic(
                    filePath: mark.file, line: mark.line, column: mark.column,
                    keyPath: path.description,
                    problem: "a revision-1 key, replaced by \(key.replacement)",
                    hint: hint(for: key, path: path)))
        }
        return found
    }

    private static func hint(for key: Key, path: KeyPath) -> String {
        switch key.place {
        case .sameFile:
            return "use \(key.replacement)"
        case .projectFile:
            // Spec is silent on how a revision-1 project id maps to a project folder; read as
            // the same id, so the hint names ~/.aviary/projects/<id>/config.yaml (spec 13.1).
            guard path.components.count > 1, case .key(let id) = path.components[1] else {
                return "use \(key.replacement) in the project's own file"
            }
            return "use \(key.replacement) in ~/.aviary/projects/\(id)/config.yaml"
        }
    }
}
