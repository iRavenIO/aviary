import Foundation

/// One finding about a configuration file, in the form of spec 13.7: the file, line, column,
/// key path, the problem and a fix.
///
/// `render()` gives the text shown by `aviary config validate`, the shim and the app. The first
/// line is `<file>:<line>:<column>: <severity>: <key path>: <problem>`, the second the hint:
///
///     ~/.aviary/config.yaml:31:13: error: run.network.mode: "deny" is not one of allowlist, open
///       hint: deny-by-default is "allowlist"
public struct Diagnostic: Codable, Sendable, Equatable, Hashable {
    public enum Severity: String, Codable, Sendable, CaseIterable, Hashable {
        case error
        case warning
    }

    /// How the key path joins the problem text in the first line.
    public enum KeyPathRole: String, Codable, Sendable, CaseIterable, Hashable {
        /// `run.network.mode: "deny" is not one of allowlist, open`
        case label
        /// `run.changes.apply has no effect with run.filesystem.mode: direct`: the key path
        /// is the subject of the sentence, so no colon follows it.
        case subject
    }

    /// Absolute path of the file, or a path already starting with `~`.
    public var filePath: String
    /// 1-based line of the value the finding is about.
    public var line: Int
    /// 1-based column of the value the finding is about.
    public var column: Int
    /// Dotted key path, such as `run.network.mode`. Empty when the finding has no key (a YAML
    /// syntax error, for example).
    public var keyPath: String
    /// The problem, without a final full stop.
    public var problem: String
    /// The fix, shown on the second line. `nil` when there is none to offer.
    public var hint: String?
    /// The other line of a finding that involves two lines of the same file ("both lines" of
    /// spec 13.7), rendered as `(line N)` after the problem.
    public var relatedLine: Int?
    public var severity: Severity
    public var keyPathRole: KeyPathRole

    public init(
        filePath: String,
        line: Int,
        column: Int,
        keyPath: String,
        problem: String,
        hint: String? = nil,
        relatedLine: Int? = nil,
        severity: Severity = .error,
        keyPathRole: KeyPathRole = .label
    ) {
        self.filePath = filePath
        self.line = line
        self.column = column
        self.keyPath = keyPath
        self.problem = problem
        self.hint = hint
        self.relatedLine = relatedLine
        self.severity = severity
        self.keyPathRole = keyPathRole
    }

    /// The indentation of the hint line.
    public static let hintIndent = "  "

    /// The two-line form of spec 13.7 (one line when there is no hint). A path inside
    /// `homeDirectory` is shown with `~` in place of the home folder.
    public func render(homeDirectory: String = NSHomeDirectory()) -> String {
        var first =
            "\(Self.displayPath(filePath, homeDirectory: homeDirectory)):\(line):\(column): "
            + "\(severity.rawValue): "
        if keyPath.isEmpty {
            first += problem
        } else {
            switch keyPathRole {
            case .label: first += "\(keyPath): \(problem)"
            case .subject: first += "\(keyPath) \(problem)"
            }
        }
        if let relatedLine {
            first += " (line \(relatedLine))"
        }
        guard let hint else { return first }
        return first + "\n" + Self.hintIndent + "hint: " + hint
    }

    /// `path` with the home folder replaced by `~`. Paths outside the home folder, and paths
    /// that merely share its prefix (`/Users/ann2` for home `/Users/ann`), are left as they are.
    public static func displayPath(_ path: String, homeDirectory: String) -> String {
        var home = homeDirectory
        while home.count > 1 && home.hasSuffix("/") {
            home.removeLast()
        }
        guard !home.isEmpty, home != "/" else { return path }
        if path == home {
            return "~"
        }
        if path.hasPrefix(home + "/") {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }
}
