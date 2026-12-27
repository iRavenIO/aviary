import AviaryKit
import Darwin
import Foundation

/// Where the Desktop run finds the person's folders.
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

/// A root the Desktop run left out, and why. The person sees it in Settings.
public struct DesktopSkippedRoot: Sendable, Equatable {
    public var path: String
    public var reason: String

    public init(path: String, reason: String) {
        self.path = path
        self.reason = reason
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
    /// The most always-writable folders in the settings file, and per root in `configureRun`.
    static let maxWritable = 64
    /// Home folders never shared by default, compared with the case folded. `ShareRoot` refuses
    /// `~/Library` and `~/bin` too; they are left out here so that no refusal line is written
    /// for them. `Applications` and the toolchain folders hold programs that run with no
    /// command (a shell, a build or an app start picks them up), so a write from the VM would
    /// be code that runs on the Mac. A person can still list one in the settings file.
    static let excludedNames: Set<String> = [
        "library", "bin", "applications", "go", "perl5", "miniconda3", "anaconda3", "miniforge3",
        "mambaforge", "flutter", "homebrew", "opt",
    ]
    /// The hosts Claude Desktop's remote side needs. Any other host raises the access request
    /// panel, as in any run.
    static let allowedHosts = ["api.anthropic.com", "*.anthropic.com", "claude.ai", "*.claude.ai"]
    /// The run's main program: it does nothing; the SSH sessions are the work.
    static let argv = ["/bin/sleep", "infinity"]

    static let userConfigPath = ".claude.json"
    static let userGuidePath = ".claude/CLAUDE.md"
    /// The person's `~/.claude.json` can hold account data: owner only (the guest also keeps
    /// the stricter of this and the existing file's mode).
    static let userFileMode = "0600"

    /// The browser's MCP server at user scope, and the guide's lines on it. Desktop
    /// starts its own `claude` over SSH with its own flags; both files load whatever they are.
    static func browserFiles() -> [RunHomeFile] {
        // The guest merges both files into what is there; the block's marks tell it where.
        var files = [
            RunHomeFile(path: userConfigPath, mode: userFileMode, data: BrowserMcp.serverFile)
        ]
        // The guide's own lines hold no mark, so there is always a block.
        if let guide = AgentFileFormat.markdownBlock(
            BrowserMcp.serverName, AgentGuide.browserLines())
        {
            files.append(RunHomeFile(path: userGuidePath, mode: userFileMode, data: guide))
        }
        return files
    }

    /// The launch of the Desktop run: a program that waits, no credential, no saved state, no
    /// task text. Desktop holds its own Claude sign-in; Aviary adds none.
    static func launch(from base: RunAgentLaunch) -> RunAgentLaunch {
        RunAgentLaunch(
            displayName: label, argv: argv, sessions: base.sessions, files: base.files,
            hooks: base.hooks, home: base.home, defaultEnvironment: base.defaultEnvironment)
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

    /// The roots of one start, each opened once and kept open for the run.
    struct Opened {
        var roots: [String]
        var share: CombinedRootsShare
        var skipped: [DesktopSkippedRoot]
    }

    /// Like `roots`, but each root is opened once (`openRoot`) and the opened share is kept for
    /// the run. A root that is refused, too large, or held by another running run (`heldBy`
    /// gives the reason) is left out and listed in `skipped`. Throws as `roots` does.
    static func open(
        setup: DesktopRunSetup,
        openRoot: (String) throws(AviaryError) -> any RunDirectRootsShare,
        heldBy: (String) -> String?, log: (String) -> Void
    ) throws(AviaryError) -> Opened {
        let listed = try settingsRoots(file: setup.settingsFile)
        let candidates = listed ?? homeFolders(setup.home)
        var chosen: [String] = []
        var shares: [any RunDirectRootsShare] = []
        var skipped: [DesktopSkippedRoot] = []
        func skip(_ path: String, _ reason: String) {
            log("Desktop run: \(path) is not shared: \(reason)")
            skipped.append(DesktopSkippedRoot(path: path, reason: reason))
        }
        for path in candidates {
            if chosen.contains(path) { continue }
            if chosen.count == maxRoots {
                skip(path, "more than \(maxRoots) folders; the rest are left out.")
                continue
            }
            let share: any RunDirectRootsShare
            do {
                share = try openRoot(path)
            } catch {
                skip(path, error.message)
                continue
            }
            if let held = share.urls.compactMap({ heldBy($0.path) }).first {
                share.close()
                skip(path, held)
                continue
            }
            chosen.append(path)
            shares.append(share)
        }
        guard !chosen.isEmpty else {
            throw AviaryError(
                .shareRefused,
                message: "The Desktop run has no folder to share. Make a folder in your home "
                    + "folder, or list folders in \(setup.settingsFile)."
                    + (skipped.isEmpty
                        ? ""
                        : " Left out: "
                            + skipped.map { "\($0.path) (\($0.reason))" }
                            .joined(separator: "; ")))
        }
        return Opened(
            roots: chosen, share: CombinedRootsShare(shares: shares), skipped: skipped)
    }

    /// What `desktop.json` holds: the person's own list of roots (nil: the default applies) and
    /// the folders Claude Desktop may always change.
    struct Settings: Equatable {
        var roots: [String]?
        var writable: [String]
    }

    /// True when `folder` is `root` or lies below it, by whole components.
    static func isInside(_ folder: String, _ root: String) -> Bool {
        AccessRequests.isInside(folder, root)
    }

    /// True when `path` is a clean absolute folder name other than `/`.
    static func isCleanFolder(_ path: String) -> Bool {
        path != "/" && AccessRequests.normalFolder(path) == path
    }

    /// Writes `settings` as `settingsFile`, atomically; with no roots and no folder the file is
    /// removed, so the default applies again.
    static func write(_ settings: Settings, setup: DesktopRunSetup) throws(AviaryError) {
        if settings.roots == nil && settings.writable.isEmpty {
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
        var object: [String: Any] = [:]
        if let roots = settings.roots { object["roots"] = roots }
        if !settings.writable.isEmpty { object["writable"] = settings.writable }
        do {
            let data = try JSONSerialization.data(
                withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
            try data.write(to: URL(fileURLWithPath: setup.settingsFile), options: .atomic)
        } catch {
            throw AviaryError(.internal, message: "Could not write \(setup.settingsFile): \(error)")
        }
    }

    /// Adds `folder` to the always-writable list (the answer Always). It must
    /// be a clean absolute folder inside one of `roots` (the running Desktop run's roots) and a
    /// real folder on the Mac (not a link), and the list holds at most `maxWritable`. A folder
    /// already listed changes nothing. Nothing is written on a refusal.
    static func addWritable(
        _ folder: String, within roots: [String], setup: DesktopRunSetup
    ) throws(AviaryError) {
        func refuse(_ why: String) -> AviaryError {
            AviaryError(.shareRefused, message: "\(folder) cannot be always writable: \(why).")
        }
        guard isCleanFolder(folder) else { throw refuse("it is not a clean absolute folder path") }
        guard roots.contains(where: { isInside(folder, $0) }) else {
            throw refuse("it is not inside a folder the Desktop run shares")
        }
        var info = stat()
        guard lstat(folder, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else {
            throw refuse("it is not a real folder")
        }
        var current = try settings(file: setup.settingsFile) ?? Settings(roots: nil, writable: [])
        if current.writable.contains(folder) { return }
        guard current.writable.count < maxWritable else {
            throw refuse("the list already holds \(maxWritable) folders")
        }
        current.writable.append(folder)
        try write(current, setup: setup)
    }

    /// Takes `folder` out of the always-writable list. A folder that is not listed changes
    /// nothing. The running Desktop run keeps what it was given until it ends.
    static func removeWritable(_ folder: String, setup: DesktopRunSetup) throws(AviaryError) {
        guard var current = try settings(file: setup.settingsFile),
            current.writable.contains(folder)
        else { return }
        current.writable.removeAll { $0 == folder }
        try write(current, setup: setup)
    }

    /// The always-writable folders of the settings file; empty with no file.
    static func writableList(setup: DesktopRunSetup) throws(AviaryError) -> [String] {
        try settings(file: setup.settingsFile)?.writable ?? []
    }

    /// The folders `configureRun` marks writable, for the root at `roots[i]`: the listed folders
    /// that lie inside that root and are real folders on the Mac now (a folder that went away
    /// would fail the guest's bind), at most `maxWritable` per root.
    static func writable(for roots: [String], listed: [String]) -> [[String]] {
        roots.map { root in
            Array(
                listed.filter { folder in
                    guard isInside(folder, root) else { return false }
                    var info = stat()
                    return lstat(folder, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR
                }.prefix(maxWritable))
        }
    }

    /// Writes the person's list as `settingsFile`. Every path must be
    /// absolute and pass `accept` (the share rules); at most `maxRoots`; no repeats. The first
    /// fault refuses the whole list and writes nothing. An empty list removes the roots, so the
    /// default applies again. The always-writable folders stay, those outside the new roots go.
    static func save(
        roots: [String], setup: DesktopRunSetup, accept: (String) throws(AviaryError) -> Void
    ) throws(AviaryError) {
        // The always-writable folders stay; a broken file is replaced as before.
        let listed = ((try? settings(file: setup.settingsFile)) ?? nil)?.writable ?? []
        if roots.isEmpty {
            try write(Settings(roots: nil, writable: listed), setup: setup)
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
        let kept = listed.filter { folder in roots.contains { isInside(folder, $0) } }
        try write(Settings(roots: roots, writable: kept), setup: setup)
    }

    /// The visible top-level real folders of `home`, by name, with the full path.
    static func homeFolders(_ home: String) -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: home)) ?? []
        var out: [String] = []
        for name in names.sorted() {
            guard !name.hasPrefix("."), !excludedNames.contains(name.lowercased()) else { continue }
            let path = (home as NSString).appendingPathComponent(name)
            // lstat: a link, even one to a folder, is not a real folder.
            var info = stat()
            guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else { continue }
            out.append(path)
        }
        return out
    }

    /// The `roots` of the settings file, or nil when there is no file or it lists none.
    static func settingsRoots(file: String) throws(AviaryError) -> [String]? {
        try settings(file: file)?.roots
    }

    /// The settings file, or nil when there is none. `roots` and `writable` may each be missing,
    /// not both. A `writable` folder must be a clean absolute folder path; at most `maxWritable`.
    static func settings(file: String) throws(AviaryError) -> Settings? {
        guard FileManager.default.fileExists(atPath: file) else { return nil }
        func bad(_ why: String) -> AviaryError {
            AviaryError(.configInvalid, message: "\(file) \(why). The Desktop run did not start.")
        }
        guard let data = FileManager.default.contents(atPath: file),
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            object["roots"] != nil || object["writable"] != nil
        else { throw bad("is not a JSON object with a \"roots\" list of paths") }
        var roots: [String]?
        if let raw = object["roots"] {
            guard let list = raw as? [String] else {
                throw bad("is not a JSON object with a \"roots\" list of paths")
            }
            roots = list
        }
        var writable: [String] = []
        if let raw = object["writable"] {
            guard let list = raw as? [String], list.count <= maxWritable,
                list.allSatisfy(isCleanFolder)
            else {
                throw bad(
                    "has a \"writable\" that is not a list of at most \(maxWritable) clean "
                        + "absolute folder paths")
            }
            writable = list
        }
        return Settings(roots: roots, writable: writable)
    }
}

/// Several opened root shares that act as one, for a run that opened each root on its own.
struct CombinedRootsShare: RunDirectRootsShare {
    let shares: [any RunDirectRootsShare]

    func verify() throws(AviaryError) {
        for share in shares { try share.verify() }
    }

    func close() { for share in shares { share.close() } }

    var urls: [URL] { shares.flatMap(\.urls) }
}
