import Darwin
import Foundation

/// Finds the project root of a starting folder (spec 9.3 step 1).
///
/// The root is the nearest ancestor, the folder itself included, that holds an entry named
/// `.git` (a folder, or a file as in a worktree). When none does, the root is the starting
/// folder. The walk never reaches the home folder or goes above it. Git is never run.
public enum ProjectRoot {
    /// The project root for `startingFolder`, as a resolved absolute path.
    ///
    /// Spec is silent on a start that lies outside `homeFolder`, and on a `.git` in the home
    /// folder itself: the first has no walk (the start is the root), the second is not taken,
    /// because a home folder is never a project root.
    public static func find(startingFolder: String, homeFolder: String) -> String {
        let start = resolved(startingFolder)
        let home = resolved(homeFolder)
        guard start.hasPrefix(home + "/") else { return start }
        var current = start
        while current != home && current != "/" {
            if hasGitEntry(current) { return current }
            current = (current as NSString).deletingLastPathComponent
        }
        return start
    }

    /// The absolute path with links and `.`/`..` resolved; the input when it does not exist.
    static func resolved(_ path: String) -> String {
        guard let real = realpath(path, nil) else { return path }
        defer { free(real) }
        return String(cString: real)
    }

    private static func hasGitEntry(_ folder: String) -> Bool {
        var info = stat()
        return lstat(folder + "/.git", &info) == 0
    }
}
