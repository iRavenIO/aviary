import Foundation

/// The wrapper script the app writes so a terminal can run `aviary` against the preview's
/// daemon (plan M6 ruling S7). The app changes no shell file and no `PATH`.
public enum CommandWrapper {
    /// The script text: it sets `AVIARY_ROOT` and runs the bundled command.
    public static func script(root: URL, bundleContents: URL) -> String {
        let helper = bundleContents.appendingPathComponent("Helpers/aviary").path
        return "#!/bin/sh\nAVIARY_ROOT=\(quoted(root.path)) exec \(quoted(helper)) \"$@\"\n"
    }

    /// The wrapper's place: `<root>/bin/aviary`.
    public static func location(root: URL) -> URL {
        root.appendingPathComponent("bin/aviary", isDirectory: false)
    }

    /// Writes the wrapper with mode 0755 and returns its path.
    @discardableResult
    public static func write(root: URL, bundleContents: URL) throws -> URL {
        let fm = FileManager.default
        let file = location(root: root)
        try fm.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        try Data(script(root: root, bundleContents: bundleContents).utf8).write(
            to: file, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        return file
    }

    /// The command the Dashboard shows, with `~` for the home folder.
    public static func displayCommand(root: URL, home: URL) -> String {
        let path = location(root: root).path
        let homePath = home.path
        let shown =
            path.hasPrefix(homePath + "/") ? "~" + path.dropFirst(homePath.count) : path
        return shown + " run"
    }

    /// Single-quotes a path for `sh`; a quote inside becomes `'\''`.
    static func quoted(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
