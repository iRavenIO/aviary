import AviaryKit
import Foundation

/// A unified diff of a run's changed files that `git apply` takes, made
/// from the structured hunks of `fileDiff`.
///
/// The paths and the lines come from an untrusted run. A path that could leave the project,
/// reach `.git` or break a header is never written into a header, and no line can carry a second
/// one. What the patch cannot hold is one `# aviary:` comment line, which `git apply` skips.
enum PatchWriter {
    /// Whether the patch needs the file's hunks from the daemon.
    static func needsDiff(_ row: ChangeRow) -> Bool {
        guard isSafe(row.change.path), !row.change.flags.contains(.notAppliable) else {
            return false
        }
        switch row.change.kind {
        case .added, .modified, .deleted, .typeChanged: return true
        case .modeChanged, .renamed: return false
        }
    }

    /// The part of the patch for one row. `diff` is nil when `needsDiff` is false.
    static func part(_ row: ChangeRow, diff: FileDiffReply?) -> String {
        let change = row.change
        guard isSafe(change.path), change.oldPath.map(isSafe) ?? true else {
            return comment(change.path, "its name cannot stand in a patch, not in this patch")
        }
        // An excluded file, for example `.env` or a private key: its content stays in the run, as
        // in the review, which lists it by name and applies nothing.
        if change.flags.contains(.notAppliable) {
            return comment(change.path, "not appliable, not in this patch")
        }
        switch change.kind {
        case .modeChanged:
            guard let modes = modeLines(change) else {
                return comment(change.path, "only its permissions changed, not in this patch")
            }
            return header(change.path) + modes
        case .renamed:
            // The daemon calls a change a rename only when both sides hold the same bytes.
            guard let old = change.oldPath else {
                return comment(change.path, "renamed, not in this patch")
            }
            return header(old, change.path) + (modeLines(change) ?? "") + "similarity index 100%\n"
                + "rename from \(old)\nrename to \(change.path)\n"
        case .added, .modified, .deleted, .typeChanged: break
        }
        guard let diff else { return comment(change.path, "no diff, not in this patch") }
        if diff.binary { return comment(change.path, "binary, not in this patch") }
        if diff.truncated { return comment(change.path, "too large, not in this patch") }
        if let reason = diff.reason {
            return comment(
                change.path, "\(ChangePathDisplay.display(reason)), not in this patch")
        }
        if change.kind == .typeChanged {
            return comment(change.path, "its type changed, not in this patch")
        }
        guard let body = hunks(diff.hunks) else {
            return comment(change.path, "not plain UTF-8 text, not in this patch")
        }
        let old = change.kind == .added ? "/dev/null" : "a/" + change.path
        let new = change.kind == .deleted ? "/dev/null" : "b/" + change.path
        var text = header(change.path)
        switch change.kind {
        case .added: text += "new file mode \(mode(change))\n"
        case .deleted: text += "deleted file mode \(mode(change))\n"
        default: text += modeLines(change) ?? ""
        }
        if !body.isEmpty { text += "--- \(old)\n+++ \(new)\n" + body }
        return text
    }

    /// One comment line. The path is shown with a marker for each control character.
    static func comment(_ path: String, _ why: String) -> String {
        "# aviary: \(ChangePathDisplay.display(path)): \(why)\n"
    }

    /// A relative path with no part that is empty, `.`, `..` or `.git`, and with nothing that Git
    /// would write in quotes. Git's quoting is not copied here: a name with a quote, a backslash or
    /// a control character is not written at all. By scalars: Swift reads a quote and a combining
    /// mark after it as one character, which Git does not.
    static func isSafe(_ path: String) -> Bool {
        guard !path.isEmpty, !path.unicodeScalars.contains(where: { cannotStand($0) }) else {
            return false
        }
        return path.utf8.split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: false)
            .allSatisfy { part in
                let name = String(decoding: part, as: UTF8.self)
                return !["", ".", ".."].contains(name) && name.lowercased() != ".git"
            }
    }

    private static func cannotStand(_ scalar: Unicode.Scalar) -> Bool {
        // The two Unicode line separators would look like a new line of the patch.
        scalar == "\"" || scalar == "\\" || scalar.value < 0x20
            || (0x7F...0x9F).contains(scalar.value)
            || (0x2028...0x2029).contains(scalar.value)
    }

    private static func header(_ old: String, _ new: String? = nil) -> String {
        "diff --git a/\(old) b/\(new ?? old)\n"
    }

    private static func mode(_ change: Change) -> String {
        (change.mode ?? change.baseMode ?? 0) & 0o111 == 0 ? "100644" : "100755"
    }

    /// Git's two mode lines, or nil. Git knows only whether a file can be run, so another change of
    /// the permissions has none. `baseMode` is there only when the permissions changed.
    private static func modeLines(_ change: Change) -> String? {
        if change.flags.contains(.executableAdded) { return "old mode 100644\nnew mode 100755\n" }
        guard let old = change.baseMode, let new = change.mode,
            (old & 0o111 == 0) != (new & 0o111 == 0)
        else { return nil }
        return new & 0o111 == 0
            ? "old mode 100755\nnew mode 100644\n" : "old mode 100644\nnew mode 100755\n"
    }

    /// The hunks as text, or nil when a line cannot be written as the file has it. The counts are
    /// taken from the lines themselves. Hunks that follow each other without a gap are joined: the
    /// daemon splits a long one, and Git wants the context only at a hunk's ends.
    private static func hunks(_ hunks: [DiffHunk]) -> String? {
        struct Joined {
            var base: Int
            var head: Int
            var baseLines = 0
            var headLines = 0
            var lines = ""
        }
        var joined: [Joined] = []
        for hunk in hunks {
            // The start of an empty side is the line before the hunk.
            let base = hunk.baseLines == 0 ? hunk.baseStart + 1 : hunk.baseStart
            let head = hunk.headLines == 0 ? hunk.headStart + 1 : hunk.headStart
            var part = Joined(base: base, head: head)
            if let last = joined.last, last.base + last.baseLines == base,
                last.head + last.headLines == head
            {
                part = joined.removeLast()
            }
            for line in hunk.lines {
                let bytes = line.text.utf8
                let ended = bytes.last == 0x0A
                // Only the end of a line may be a line break: anything else could be read as a
                // header. U+FFFD stands for bytes that were not UTF-8.
                guard !bytes.dropLast(ended ? 1 : 0).contains(0x0A),
                    !line.text.unicodeScalars.contains("\u{FFFD}")
                else { return nil }
                switch line.op {
                case .context:
                    part.baseLines += 1
                    part.headLines += 1
                    part.lines += " "
                case .removed:
                    part.baseLines += 1
                    part.lines += "-"
                case .added:
                    part.headLines += 1
                    part.lines += "+"
                }
                part.lines += line.text
                if !ended { part.lines += "\n\\ No newline at end of file\n" }
            }
            joined.append(part)
        }
        return joined.map { part in
            let base = part.baseLines == 0 ? part.base - 1 : part.base
            let head = part.headLines == 0 ? part.head - 1 : part.head
            return "@@ -\(base),\(part.baseLines) +\(head),\(part.headLines) @@\n" + part.lines
        }.joined()
    }
}
