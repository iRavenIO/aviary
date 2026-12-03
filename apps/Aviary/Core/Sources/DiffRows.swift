import AviaryKit
import Foundation

/// One line of a diff with the numbers a reader expects (ruling E66). A removed line has an old
/// number only, an added line a new number only, a context line both.
public struct DiffRow: Sendable, Equatable {
    public let op: DiffLineOp
    public let text: String
    public let oldNumber: Int?
    public let newNumber: Int?
}

public enum DiffRows {
    /// The rows of a hunk. The numbers start at the hunk's `baseStart` and `headStart`; a start of
    /// 0 (an empty side) counts from 1.
    public static func rows(for hunk: DiffHunk) -> [DiffRow] {
        var old = max(hunk.baseStart, 1)
        var new = max(hunk.headStart, 1)
        return hunk.lines.map { line in
            switch line.op {
            case .context:
                defer {
                    old += 1
                    new += 1
                }
                return DiffRow(op: .context, text: text(line.text), oldNumber: old, newNumber: new)
            case .removed:
                defer { old += 1 }
                return DiffRow(op: .removed, text: text(line.text), oldNumber: old, newNumber: nil)
            case .added:
                defer { new += 1 }
                return DiffRow(op: .added, text: text(line.text), oldNumber: nil, newNumber: new)
            }
        }
    }

    /// A diff line as shown: without its line ending (finding F7). The diff helper keeps the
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
