import AviaryKit
import Foundation

/// One line of the file tree of the Review window (premium plan C5): a folder or a file.
public struct ReviewTreeEntry: Equatable, Sendable, Identifiable {
    public enum Kind: Sendable, Equatable { case folder, file }

    public var kind: Kind
    /// The text shown: a folder name (folded folders joined by "/"), a file name, or the whole
    /// display path of a file kept at the top.
    public var name: String
    /// How many folders in the line sits.
    public var depth: Int
    /// For a file, the raw path of its row: the key for the model's calls. Nil for a folder.
    public var path: String?
    public var id: String
    /// For a folder, the raw paths of every file below it, at any depth. Empty for a file.
    public var below: [String]

    public init(
        kind: Kind, name: String, depth: Int, path: String?, id: String, below: [String] = []
    ) {
        self.kind = kind
        self.name = name
        self.depth = depth
        self.path = path
        self.id = id
        self.below = below
    }
}

/// Builds the file tree from the rows of a change set. The paths come from the guest: they are
/// text only. The builder never touches a file, and a path it cannot place safely in a folder
/// (empty, absolute, with `.` or `..` or an empty part, a control character, or very deep) stays
/// at the top as one line of its display path.
public enum ReviewFileTree {
    /// Paths deeper than this stay at the top, so the tree stays shallow.
    public static let maxDepth = 64

    public static func entries(_ rows: [ChangeRow]) -> [ReviewTreeEntry] {
        let root = Node()
        var loose: [ChangeRow] = []
        for row in rows {
            guard let parts = parts(of: row.change.path) else {
                loose.append(row)
                continue
            }
            var node = root
            for part in parts.dropLast() { node = node.folder(part) }
            node.files.append((parts[parts.count - 1], row))
        }
        var out: [ReviewTreeEntry] = []
        flatten(root, prefix: "", depth: 0, into: &out)
        for row in loose.sorted(by: { $0.change.path < $1.change.path }) {
            out.append(
                ReviewTreeEntry(
                    kind: .file, name: row.displayPath, depth: 0, path: row.change.path,
                    id: "f:" + row.change.path))
        }
        return out
    }

    /// The parts of a plain relative path, or nil for one that stays at the top.
    static func parts(of path: String) -> [String]? {
        guard !path.isEmpty, !path.hasPrefix("/") else { return nil }
        if path.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) {
            return nil
        }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count <= maxDepth,
            !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." })
        else { return nil }
        return parts.map(ChangePathDisplay.display)
    }

    private final class Node {
        var folders: [String: Node] = [:]
        var files: [(name: String, row: ChangeRow)] = []

        func folder(_ name: String) -> Node {
            if let found = folders[name] { return found }
            let made = Node()
            folders[name] = made
            return made
        }
    }

    /// Adds the lines of a folder's content and returns the raw paths of the files below it.
    @discardableResult
    private static func flatten(
        _ node: Node, prefix: String, depth: Int, into out: inout [ReviewTreeEntry]
    ) -> [String] {
        var paths: [String] = []
        for name in node.folders.keys.sorted() {
            var folder = node.folders[name]!
            var shown = name
            // A folder whose only content is one folder folds into one line.
            while folder.files.isEmpty, folder.folders.count == 1, let only = folder.folders.first {
                shown += "/" + only.key
                folder = only.value
            }
            let full = prefix + shown
            let index = out.count
            out.append(
                ReviewTreeEntry(
                    kind: .folder, name: shown, depth: depth, path: nil, id: "d:" + full))
            let inside = flatten(folder, prefix: full + "/", depth: depth + 1, into: &out)
            out[index].below = inside
            paths += inside
        }
        let files = node.files.sorted { a, b in
            a.name != b.name ? a.name < b.name : a.row.change.path < b.row.change.path
        }
        for file in files {
            out.append(
                ReviewTreeEntry(
                    kind: .file, name: file.name, depth: depth, path: file.row.change.path,
                    id: "f:" + file.row.change.path))
            paths.append(file.row.change.path)
        }
        return paths
    }
}

/// The state of a folder's tick box: none, some or all of the files below it are ticked.
public enum ReviewTickState: Sendable, Equatable { case off, mixed, on }
