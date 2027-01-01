import Foundation

/// Whether a project's Git remotes are reached over SSH. Reads the configuration file only and
/// runs no Git.
public enum GitRemotes {
    static let maximumBytes = 1 << 20

    public static func useSSH(project: String) -> Bool {
        guard let config = configFile(project: project), let text = read(config) else {
            return false
        }
        var inRemote = false
        for line in text.split(whereSeparator: \.isNewline) {
            let line = line.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") {
                inRemote = line.lowercased().hasPrefix("[remote ")
                continue
            }
            guard inRemote, let equals = line.firstIndex(of: "=") else { continue }
            let key = line[..<equals].trimmingCharacters(in: .whitespaces).lowercased()
            guard key == "url" || key == "pushurl" else { continue }
            let value = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            if isSSH(value) { return true }
        }
        return false
    }

    static func isSSH(_ url: String) -> Bool {
        if url.hasPrefix("ssh://") || url.hasPrefix("git+ssh://") { return true }
        guard !url.contains("://"), let colon = url.firstIndex(of: ":") else { return false }
        // `host:path`; a slash before the colon makes it a path on this Mac.
        return !url[..<colon].contains("/") && colon != url.startIndex
    }

    /// `.git/config`, or that of the main checkout when `.git` is the file of a worktree.
    private static func configFile(project: String) -> String? {
        let git = project + "/.git"
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: git, isDirectory: &isFolder) else {
            return nil
        }
        if isFolder.boolValue { return git + "/config" }
        guard let text = read(git), text.hasPrefix("gitdir:") else { return nil }
        let folder = resolve(
            text.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespacesAndNewlines),
            in: project)
        guard let common = read(folder + "/commondir") else { return folder + "/config" }
        return resolve(common.trimmingCharacters(in: .whitespacesAndNewlines), in: folder)
            + "/config"
    }

    private static func resolve(_ path: String, in folder: String) -> String {
        path.hasPrefix("/") ? path : folder + "/" + path
    }

    private static func read(_ path: String) -> String? {
        var info = stat()
        guard stat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
            info.st_size <= maximumBytes, let data = FileManager.default.contents(atPath: path)
        else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
}
