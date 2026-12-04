import AviaryKit
import Foundation

/// The checks of `run.filesystem.volumes` (amendment C38) that the schema cannot express:
///
/// - at most `maxCount` entries;
/// - each entry at most `maxPathBytes` bytes of UTF-8;
/// - each entry listed once;
/// - no entry is another or lies under another, compared by path segments.
///
/// The schema pattern already refuses a path that is not absolute, `/` itself, an empty
/// segment, a `.` or `..` segment and a control character. The checks against the disk
/// (forbidden roots, the project folder, existence) run at run start, not here.
enum VolumeChecks {
    /// The most further folders a run may have (ruling L5).
    static let maxCount = 8
    /// The longest path an entry may hold, in bytes of UTF-8.
    static let maxPathBytes = 1024

    /// The path of the key inside a `run` block.
    static let relative = KeyPath(keys: "filesystem", "volumes")

    static func check(_ file: MeaningFile) -> [Diagnostic] {
        var out: [Diagnostic] = []
        for block in file.runBlocks {
            guard let node = block.node.node(at: relative) else { continue }
            out += checkList(KeyPath(block.path.components + relative.components), node)
        }
        return out
    }

    /// Every finding for the list `node` at `listPath`. A value of the wrong shape is skipped:
    /// the schema pass reports it.
    static func checkList(_ listPath: KeyPath, _ node: ConfigNode) -> [Diagnostic] {
        guard let items = node.sequence else { return [] }
        var out: [Diagnostic] = []
        if items.count > maxCount {
            out.append(
                MeaningDiagnostic.make(
                    at: node.mark, path: listPath,
                    problem: "\(items.count) further folders are listed; at most \(maxCount) are "
                        + "allowed",
                    hint: "remove folders until \(maxCount) or fewer are left"))
        }
        // The entries that passed the per-entry checks, with their segments, in list order.
        var seen: [(index: Int, text: String, segments: [Substring], mark: SourceMark)] = []
        for (index, item) in items.enumerated() {
            guard let text = item.string else { continue }
            let path = listPath.appending(index: index)
            if text.utf8.count > maxPathBytes {
                out.append(
                    MeaningDiagnostic.make(
                        at: item.mark, path: path,
                        problem: "the path is \(text.utf8.count) bytes long; at most "
                            + "\(maxPathBytes) are allowed",
                        hint: "pick a folder with a shorter path"))
                continue
            }
            let segments = text.split(separator: "/", omittingEmptySubsequences: true)
            if let earlier = seen.first(where: { $0.segments == segments }) {
                out.append(
                    MeaningDiagnostic.make(
                        at: item.mark, path: path,
                        problem: "\(text.debugDescription) is listed twice",
                        hint: "remove one of the two entries", related: earlier.mark))
                continue
            }
            if let earlier = seen.first(where: {
                isUnder(segments, $0.segments) || isUnder($0.segments, segments)
            }) {
                let inner = isUnder(segments, earlier.segments) ? text : earlier.text
                let outer = inner == text ? earlier.text : text
                out.append(
                    MeaningDiagnostic.make(
                        at: item.mark, path: path,
                        problem: "\(inner.debugDescription) lies inside \(outer.debugDescription), "
                            + "which is also listed",
                        hint: "list only the outer folder, or only folders that do not overlap",
                        related: earlier.mark))
                continue
            }
            seen.append((index, text, segments, item.mark))
        }
        return out
    }

    /// True when `path` lies strictly below `folder`, segment by segment, so `/a/bc` is not
    /// below `/a/b`.
    static func isUnder(_ path: [Substring], _ folder: [Substring]) -> Bool {
        path.count > folder.count && Array(path.prefix(folder.count)) == folder
    }
}
