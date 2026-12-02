import Darwin
import Foundation

/// One tracked file that matches an excluded pattern.
public struct TrackedExcludedFile: Sendable, Equatable {
    /// The path as the git index holds it, relative to the project root. This is untrusted
    /// text from the project: it may hold escape sequences, line breaks or direction overrides.
    /// Never print it; print `displayPath`.
    public let path: String
    /// `path` as it can be shown on a terminal: control and format characters are written as
    /// `\u{...}`, and a long path is cut at `TrackedExcluded.maxPrintedCharacters`.
    public let displayPath: String
    /// Why it matched, in words for the person using Aviary.
    public let reason: String

    public init(path: String, reason: String) {
        self.path = path
        self.displayPath = TrackedExcluded.printable(path)
        self.reason = reason
    }
}

/// The tracked files of a project that match an excluded pattern (amendment A5, plan ruling
/// T7). They are removed from the workspace's working tree, but their content stays readable
/// in git history, so the person is told before the run.
public struct TrackedExcludedResult: Sendable, Equatable {
    /// The tracked paths that match, sorted, each once, with the reason it matched. Each
    /// `path` is untrusted text; print `displayPath`.
    public let files: [TrackedExcludedFile]
    /// True when the index holds a submodule (a gitlink entry). The files a submodule tracks
    /// are in its own index, which is not read in v1 (plan ruling T10).
    public let hasSubmodules: Bool
    /// Why the paths were not listed, or nil when the index was read.
    public let notListedReason: String?
    /// The sentence shown before the run, or nil when there is nothing to say.
    public let warning: String?
}

/// Reads `.git/index` below a folder descriptor and lists the tracked excluded files.
///
/// The caller passes a descriptor of the baseline copy, never of the live project, so a swap
/// in the project cannot change what is read. Nothing is followed: `.git` and `index` are
/// opened with `O_NOFOLLOW`, and `index` must be a regular file.
public enum TrackedExcluded {
    /// The most paths the warning names (plan ruling T9: a starting value).
    public static let maxNamedPaths = 10
    /// The longest printed path, in Unicode scalars, before it is cut and ends in "..." (plan
    /// ruling T10).
    public static let maxPrintedCharacters = 200
    /// The most parts a tracked path may have. The walk enters folders up to
    /// `CloneWalk.maxDepth + 1` below the root, so a file there has this many parts; a deeper
    /// path cannot be in a workspace, and an index that holds one is not listed (plan ruling
    /// T10, review A finding 1.2).
    public static let maxPathParts = CloneWalk.maxDepth + 2
    /// The sentence added when the index holds a submodule (plan ruling T10).
    public static let submodulesSentence = "Submodules were not checked."

    public static func list(root: Int32, exclusions: Exclusions) -> TrackedExcludedResult {
        let bytes: [UInt8]
        switch readIndex(root: root) {
        case .quiet(let reason):
            return TrackedExcludedResult(
                files: [], hasSubmodules: false, notListedReason: reason, warning: nil)
        case .refused(let reason):
            return notListed(reason)
        case .bytes(let read):
            bytes = read
        }
        // Only the paths that match are kept, so memory follows the matches, not the index
        // (review A finding 1.3).
        var matched: [String: String] = [:]
        var hasSubmodules = false
        var tooDeep = false
        let reason = GitIndexReader.scanChecked(bytes) { entry in
            guard !tooDeep else { return }
            if entry.isGitlink { hasSubmodules = true }
            guard partCount(entry.path) <= maxPathParts else {
                tooDeep = true
                return
            }
            // A path in conflict appears once per stage; it is judged once.
            guard matched[entry.path] == nil else { return }
            if let why = exclusions.reason(forPath: entry.path, isFolder: entry.isGitlink) {
                matched[entry.path] = why
            }
        }
        if let reason { return notListed(reason) }
        if tooDeep {
            return notListed(
                "The git index has a path with more than \(maxPathParts) parts, deeper than a "
                    + "workspace can hold.")
        }
        let files = matched.map { TrackedExcludedFile(path: $0.key, reason: $0.value) }
            .sorted { $0.path < $1.path }
        return TrackedExcludedResult(
            files: files, hasSubmodules: hasSubmodules, notListedReason: nil,
            warning: warning(for: files, hasSubmodules: hasSubmodules))
    }

    /// The parts of a `/` separated path, counted as `split(separator:)` would, in one pass.
    static func partCount(_ path: String) -> Int {
        var parts = 0
        var inPart = false
        for byte in path.utf8 {
            if byte == UInt8(ascii: "/") {
                inPart = false
            } else if !inPart {
                inPart = true
                parts += 1
            }
        }
        return parts
    }

    /// The warning before the run for these files, or nil when there is nothing to say.
    /// Spec is silent: with no matching file but a submodule, the warning says that no file
    /// tracked now matches and that submodules were not checked.
    public static func warning(for files: [TrackedExcludedFile], hasSubmodules: Bool = false)
        -> String?
    {
        guard !files.isEmpty else {
            return hasSubmodules
                ? "No file tracked now matches an excluded pattern. \(submodulesSentence)" : nil
        }
        let count = files.count
        var text =
            count == 1
            ? "1 file tracked now matches an excluded pattern. It is removed from the workspace, "
                + "but its content stays readable in git history: "
            : "\(count) files tracked now match excluded patterns. They are removed from the "
                + "workspace, but their content stays readable in git history: "
        text += files.prefix(maxNamedPaths).map(\.displayPath).joined(separator: ", ")
        if count > maxNamedPaths { text += ", and \(count - maxNamedPaths) more" }
        text += "."
        if files.contains(where: { $0.reason == Exclusions.authFileByNameReason }) {
            text +=
                " Files named .npmrc, .pypirc or .yarnrc.yml are listed by name only; Aviary "
                + "did not check them for a token."
        }
        if hasSubmodules { text += " " + submodulesSentence }
        return text
    }

    // MARK: Reading

    enum Read: Equatable {
        /// No repository or no index: nothing to warn about.
        case quiet(String)
        /// An index that is not read, with the reason.
        case refused(String)
        case bytes([UInt8])
    }

    static func readIndex(root: Int32) -> Read {
        var st = stat()
        guard fstatat(root, ".git", &st, AT_SYMLINK_NOFOLLOW) == 0 else {
            return errno == ENOENT
                ? .quiet("The project is not a git repository.")
                : .refused("Aviary could not look at .git: \(String(cString: strerror(errno))).")
        }
        switch st.st_mode & S_IFMT {
        case S_IFDIR:
            break
        case S_IFREG:
            // A worktree or a submodule: the index is in another folder, outside the project.
            return .quiet(".git is a file that points to a repository elsewhere.")
        case S_IFLNK:
            return .refused(".git is a symbolic link, which Aviary does not follow.")
        default:
            return .refused(".git is not a folder.")
        }
        let git = DirOps.openFolder(root, ".git")
        guard git >= 0 else {
            return .refused("Aviary could not open .git: \(String(cString: strerror(errno))).")
        }
        defer { Darwin.close(git) }
        let fd = openat(git, "index", DirOps.readFlags)
        guard fd >= 0 else {
            switch errno {
            case ENOENT:
                return .quiet("The repository has no index.")
            case ELOOP:
                return .refused("The git index is a symbolic link, which Aviary does not follow.")
            default:
                return .refused(
                    "Aviary could not open the git index: \(String(cString: strerror(errno))).")
            }
        }
        defer { Darwin.close(fd) }
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG else {
            return .refused("The git index is not a regular file.")
        }
        let limit = GitIndexReader.maxIndexBytes
        let tooLarge = "The git index is larger than \(limit / 1024 / 1024) MiB."
        guard st.st_size <= off_t(limit) else { return .refused(tooLarge) }
        var data: [UInt8] = []
        data.reserveCapacity(Int(st.st_size))
        var buffer = [UInt8](repeating: 0, count: 1024 * 1024)
        while true {
            let count = read(fd, &buffer, buffer.count)
            if count < 0 {
                if errno == EINTR { continue }
                return .refused(
                    "Aviary could not read the git index: \(String(cString: strerror(errno))).")
            }
            if count == 0 { break }
            data.append(contentsOf: buffer[0..<count])
            // The file may grow after the size was checked.
            if data.count > limit { return .refused(tooLarge) }
        }
        return .bytes(data)
    }

    private static func notListed(_ reason: String) -> TrackedExcludedResult {
        TrackedExcludedResult(
            files: [], hasSubmodules: false, notListedReason: reason,
            warning:
                "Aviary did not list the tracked files that match excluded patterns. "
                + "Their content may stay readable in git history. " + reason)
    }

    /// A path as it can be shown on a terminal: control and format characters (an escape
    /// sequence, a line break, a direction override) are written as `\u{...}`. A result longer
    /// than `maxPrintedCharacters` Unicode scalars is cut, never inside an escape, and ends in
    /// "...". Spec is silent: the length is counted in Unicode scalars.
    static func printable(_ path: String) -> String {
        var out = ""
        var length = 0
        for scalar in path.unicodeScalars {
            let piece: String
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator:
                piece = "\\u{" + String(scalar.value, radix: 16) + "}"
            default:
                piece = String(scalar)
            }
            let size = piece.unicodeScalars.count
            guard length + size <= maxPrintedCharacters else { return out + "..." }
            out += piece
            length += size
        }
        return out
    }
}
