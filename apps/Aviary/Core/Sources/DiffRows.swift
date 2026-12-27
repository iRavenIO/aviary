import AviaryKit
import Foundation

/// One line of a diff with the numbers a reader expects. A removed line has an old
/// number only, an added line a new number only, a context line both.
public struct DiffRow: Sendable, Equatable {
    public let op: DiffLineOp
    public let text: String
    public let oldNumber: Int?
    public let newNumber: Int?
    /// How the line ends, when the changed lines of its hunk do not all end alike: without it two
    /// lines that differ only there would look the same.
    public var ending: String?
}

public enum DiffRows {
    /// The rows of a hunk. The numbers start at the hunk's `baseStart` and `headStart`; a start of
    /// 0 (an empty side) counts from 1.
    public static func rows(for hunk: DiffHunk) -> [DiffRow] {
        var old = max(hunk.baseStart, 1)
        var new = max(hunk.headStart, 1)
        let changed = Set(hunk.lines.filter { $0.op != .context }.map { ending($0.text) })
        return hunk.lines.map { line in
            let shown = text(line.text)
            switch line.op {
            case .context:
                defer {
                    old += 1
                    new += 1
                }
                return DiffRow(op: .context, text: shown, oldNumber: old, newNumber: new)
            case .removed:
                defer { old += 1 }
                return DiffRow(
                    op: .removed, text: shown, oldNumber: old, newNumber: nil,
                    ending: changed.count > 1 ? ending(line.text).words : nil)
            case .added:
                defer { new += 1 }
                return DiffRow(
                    op: .added, text: shown, oldNumber: nil, newNumber: new,
                    ending: changed.count > 1 ? ending(line.text).words : nil)
            }
        }
    }

    enum Ending: Hashable {
        case newline, windows, none

        /// Nil for the usual ending: the other one says what differs.
        var words: String? {
            switch self {
            case .newline: nil
            case .windows: "ends with a Windows line ending"
            case .none: "ends without a line ending"
            }
        }
    }

    static func ending(_ line: String) -> Ending {
        var scalars = Substring(line).unicodeScalars
        guard scalars.popLast() == "\n" else { return .none }
        return scalars.last == "\r" ? .windows : .newline
    }

    /// The first part of a very long line, and how many characters are left out. A line is counted
    /// in code points, so one letter with thousands of marks is cut too.
    public static func cut(_ text: String, limit: Int) -> (shown: String, left: Int) {
        // A code point has at most four bytes, so a short line needs no count.
        guard text.utf8.count > limit else { return (text, 0) }
        let scalars = text.unicodeScalars
        guard
            let end = scalars.index(
                scalars.startIndex, offsetBy: limit, limitedBy: scalars.endIndex),
            end < scalars.endIndex
        else { return (text, 0) }
        return (String(scalars[..<end]), scalars.distance(from: end, to: scalars.endIndex))
    }

    /// A diff line as shown: without its line ending. The diff helper keeps the
    /// "\n" of each line, and "\r\n" for a file with Windows line endings; a last line with no
    /// newline comes as it is. Any other hidden character stays for `ReviewText.safe` to show.
    public static func text(_ line: String) -> String {
        var scalars = Substring(line).unicodeScalars
        if scalars.last == "\n" { scalars.removeLast() }
        if scalars.last == "\r" { scalars.removeLast() }
        return String(scalars)
    }

    /// The number of added and removed lines over all hunks.
    public static func counts(_ hunks: [DiffHunk]) -> (added: Int, removed: Int) {
        var added = 0
        var removed = 0
        for line in hunks.flatMap(\.lines) {
            switch line.op {
            case .added: added += 1
            case .removed: removed += 1
            case .context: break
            }
        }
        return (added, removed)
    }
}

/// The badge in a diff's header.
public enum DiffBadge: String, Sendable {
    case added, changed, deleted, renamed

    public init(kind: ChangeKind) {
        switch kind {
        case .added: self = .added
        case .deleted: self = .deleted
        case .renamed: self = .renamed
        case .modified, .modeChanged, .typeChanged: self = .changed
        }
    }
}
