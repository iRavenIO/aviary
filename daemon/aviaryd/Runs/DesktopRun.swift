import AviaryKit
import Darwin
import Foundation

/// Where the Desktop run finds the person's folders (desktop SSH plan, section 9.1, task D3c).
public struct DesktopRunSetup: Sendable, Equatable {
    /// The person's home folder, whose visible top-level folders are the default roots.
    public var home: String
    /// `<dataRoot>/desktop.json`: `{"roots": [absolute paths]}`. It replaces the default list
    /// when present. Aviary never creates it.
    public var settingsFile: String

    public init(home: String, settingsFile: String) {
        self.home = home
        self.settingsFile = settingsFile
    }
}

/// The per-user Desktop run, which Claude Desktop reaches through `aviary ssh-proxy desktop`.
/// Pure parts: the folder choice and the run's start request. The coordinator holds the run.
enum DesktopRun {
    /// The agent of the start request. It picks the image and the settings, as for any run; the
    /// coordinator then replaces its launch (`launch(from:)`), so no agent of Aviary runs.
    static let agentId = "claude-code"
    /// The name the run list shows.
    static let label = "Claude Desktop"
    /// The most folders the Desktop run shares (the limit of `DirectRoots`).
    static let maxRoots = 32
    /// Home folders never shared: `ShareRoot` refuses `~/Library` and `~/bin` too; they are
    /// left out here so that no refusal line is written for them.
    static let excludedNames: Set<String> = ["Library", "bin"]
    /// The hosts Claude Desktop's remote side needs. Any other host raises the access request
    /// panel, as in any run.
    static let allowedHosts = ["api.anthropic.com", "*.anthropic.com", "claude.ai", "*.claude.ai"]
    /// The run's main program: it does nothing; the SSH sessions are the work.
    static let argv = ["/bin/sleep", "infinity"]

    /// The launch of the Desktop run: a program that waits, no credential, no saved state, no
    /// task text. Desktop holds its own Claude sign-in; Aviary adds none.
    static func launch(from base: RunAgentLaunch) -> RunAgentLaunch {
        RunAgentLaunch(displayName: label, argv: argv, sessionLayout: base.sessionLayout)
    }

    /// The start request of the Desktop run for the roots `roots` (not empty). The project is
    /// the first root: a Direct mount run of several folders mounts its first root as the
    /// project (`ConfigureRun` checks `mountPath` against the first of `directRoots`).
    static func request(roots: [String]) -> StartRunRequest {
        var request = StartRunRequest(
            agentId: agentId, projectRoot: roots[0], workingFolder: roots[0],
            environment: ["TERM": "xterm-256color"], arguments: [])
        request.ssh = true
        request.directRoots = roots
        request.detached = true
        request.allow = allowedHosts
        // The run keeps nothing between runs.
        request.noSavedState = true
        return request
    }

    // MARK: The folders

    /// The roots the Desktop run shares: the settings file's list when it exists, else every
    /// visible real top-level folder of the home folder, alphabetical. Each root must pass
    /// `accept` (the share rules); one that fails is skipped with one `log` line. At most
    /// `maxRoots`. Throws when the settings file is there and unreadable (fail closed: a
    /// person who narrowed the list never gets the wide one) and when no root is left.
    static func roots(
        setup: DesktopRunSetup, accept: (String) throws(AviaryError) -> Void,
        log: (String) -> Void
    ) throws(AviaryError) -> [String] {
        let listed = try settingsRoots(file: setup.settingsFile)
        let candidates = listed ?? homeFolders(setup.home)
        var chosen: [String] = []
        for path in candidates {
            if chosen.count == maxRoots {
                log("Desktop run: more than \(maxRoots) folders; the rest are left out.")
                break
            }
            if chosen.contains(path) { continue }
            do {
                try accept(path)
                chosen.append(path)
            } catch {
                log("Desktop run: \(path) is not shared: \(error.message)")
            }
        }
        guard !chosen.isEmpty else {
            throw AviaryError(
                .shareRefused,
                message: "The Desktop run has no folder to share. Make a folder in your home "
                    + "folder, or list folders in \(setup.settingsFile).")
        }
        return chosen
    }

    /// Writes the person's list as `settingsFile` (desktop SSH plan, D8). Every path must be
    /// absolute and pass `accept` (the share rules); at most `maxRoots`; no repeats. The first
    /// fault refuses the whole list and writes nothing. An empty list removes the file, so the
    /// default applies again.
    static func save(
        roots: [String], setup: DesktopRunSetup, accept: (String) throws(AviaryError) -> Void
    ) throws(AviaryError) {
        if roots.isEmpty {
            do {
                if FileManager.default.fileExists(atPath: setup.settingsFile) {
                    try FileManager.default.removeItem(atPath: setup.settingsFile)
                }
            } catch {
                throw AviaryError(
                    .internal, message: "Could not remove \(setup.settingsFile): \(error)")
            }
            return
        }
        guard roots.count <= maxRoots else {
            throw AviaryError(
                .shareRefused,
                message: "At most \(maxRoots) folders can be shared; you listed "
                    + "\(roots.count).")
        }
        var seen = Set<String>()
        for path in roots {
            guard path.hasPrefix("/") else {
                throw AviaryError(
                    .shareRefused, message: "\(path) is not an absolute folder path.")
            }
            guard seen.insert(path).inserted else {
                throw AviaryError(.shareRefused, message: "\(path) is listed twice.")
            }
            try accept(path)
        }
        do {
            let data = try JSONSerialization.data(
                withJSONObject: ["roots": roots], options: [.prettyPrinted, .sortedKeys])
            try data.write(to: URL(fileURLWithPath: setup.settingsFile), options: .atomic)
        } catch {
            throw AviaryError(.internal, message: "Could not write \(setup.settingsFile): \(error)")
        }
    }

    /// The visible top-level real folders of `home`, by name, with the full path.
    static func homeFolders(_ home: String) -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: home)) ?? []
        var out: [String] = []
        for name in names.sorted() {
            guard !name.hasPrefix("."), !excludedNames.contains(name) else { continue }
            let path = (home as NSString).appendingPathComponent(name)
            // lstat: a link, even one to a folder, is not a real folder.
            var info = stat()
            guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else { continue }
            out.append(path)
        }
        return out
    }

    /// The `roots` of the settings file, or nil when there is no file.
    static func settingsRoots(file: String) throws(AviaryError) -> [String]? {
        guard FileManager.default.fileExists(atPath: file) else { return nil }
        func bad(_ why: String) -> AviaryError {
            AviaryError(.configInvalid, message: "\(file) \(why). The Desktop run did not start.")
        }
        guard let data = FileManager.default.contents(atPath: file),
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let roots = object["roots"] as? [String]
        else { throw bad("is not a JSON object with a \"roots\" list of paths") }
        return roots
    }
}
