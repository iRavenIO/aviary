import AviaryKit
import Darwin
import Foundation

/// The secret list of a Direct mount run (spec 9.12 step 3): files below the project root that
/// match the excluded patterns of 9.11, and git remotes with embedded credentials in
/// `.git/config`. A record only; the run starts anyway.
///
/// The walk opens every folder from its parent's descriptor without following a link, never
/// enters `.git`, and stops at `maxEntries` entries or `timeLimit`; a cut scan says so.
public struct SecretScan: Sendable {
    /// The result of one scan.
    public struct Result: Sendable, Equatable {
        /// The number of secret-looking entries found, `.git/config` remotes included.
        public var count: Int
        /// Up to `SecretScan.maxListed` of them, relative to the root, sorted.
        public var paths: [String]
        /// True when the scan stopped at its entry or time limit before the end.
        public var incomplete: Bool

        public init(count: Int = 0, paths: [String] = [], incomplete: Bool = false) {
            self.count = count
            self.paths = paths
            self.incomplete = incomplete
        }

        /// The banner's text, such as "3 secret-looking files readable", or nil for none.
        public var summary: String? {
            guard count > 0 || incomplete else { return nil }
            let noun = count == 1 ? "file" : "files"
            var text = "\(count) secret-looking \(noun) readable"
            if !paths.isEmpty { text += ": " + paths.joined(separator: ", ") }
            if count > paths.count { text += ", ..." }
            if incomplete { text += " (the scan stopped early; there may be more)" }
            return text
        }
    }

    /// Spec is silent on limits: at most this many entries are looked at.
    public static let defaultMaxEntries = 100_000
    /// Spec is silent on limits: the scan stops after this many seconds.
    public static let defaultTimeLimit: Double = 10
    /// At most this many paths are recorded.
    public static let maxListed = 50
    /// The text listed for a git configuration with a credential in a remote's URL.
    public static let gitConfigPath = ".git/config"
    /// The largest `.git/config` read.
    static let maxGitConfigBytes = 1024 * 1024

    public let exclusions: Exclusions
    public let maxEntries: Int
    public let timeLimit: Double

    public init(
        exclude: [String] = [], maxEntries: Int = SecretScan.defaultMaxEntries,
        timeLimit: Double = SecretScan.defaultTimeLimit
    ) {
        self.exclusions = Exclusions(extraPatterns: exclude)
        self.maxEntries = maxEntries
        self.timeLimit = timeLimit
    }

    /// Scans the folder behind `root`, an open descriptor of the project root.
    public func scan(root: Int32) -> Result {
        var found: [String] = []
        var incomplete = false
        let deadline = Date().addingTimeInterval(timeLimit)
        var seen = 0
        struct Level {
            let fd: Int32
            let owned: Bool
            let prefix: String
            let depth: Int
        }
        var stack = [Level(fd: root, owned: false, prefix: "", depth: 0)]
        defer { for level in stack where level.owned { Darwin.close(level.fd) } }
        walk: while let level = stack.popLast() {
            defer { if level.owned { Darwin.close(level.fd) } }
            var unreadable = 0
            guard let names = try? DirOps.names(of: level.fd, unreadable: &unreadable) else {
                continue
            }
            for name in names {
                seen += 1
                if seen > maxEntries || Date() > deadline {
                    incomplete = true
                    break walk
                }
                let path = level.prefix.isEmpty ? name : level.prefix + "/" + name
                var st = stat()
                guard fstatat(level.fd, name, &st, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
                let type = st.st_mode & S_IFMT
                if exclusions.reason(forPath: path, isFolder: type == S_IFDIR) != nil {
                    found.append(path)
                    continue
                }
                guard type == S_IFDIR, name.lowercased() != ".git",
                    level.depth < CloneWalk.maxDepth
                else { continue }
                let child = DirOps.openFolder(level.fd, name)
                guard child >= 0 else { continue }
                stack.append(Level(fd: child, owned: true, prefix: path, depth: level.depth + 1))
            }
        }
        if Self.gitConfigHasCredential(root: root) { found.append(Self.gitConfigPath) }
        found.sort()
        return Result(
            count: found.count, paths: Array(found.prefix(Self.maxListed)), incomplete: incomplete)
    }

    /// True when `.git/config` below `root` names a URL with a password or token in it.
    static func gitConfigHasCredential(root: Int32) -> Bool {
        let git = DirOps.openFolder(root, ".git")
        guard git >= 0 else { return false }
        defer { Darwin.close(git) }
        let fd = openat(git, "config", DirOps.readFlags)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG else { return false }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while data.count <= maxGitConfigBytes {
            let count = read(fd, &buffer, buffer.count)
            if count <= 0 { break }
            data.append(contentsOf: buffer[0..<count])
        }
        let text = String(decoding: data.prefix(maxGitConfigBytes), as: UTF8.self)
        return credentialInConfig(text)
    }

    /// True when a `url`, `pushurl` or `insteadOf` value, or a `[url "..."]` section name, of
    /// the configuration text holds a password (the same rule as `GitCleanup`).
    static func credentialInConfig(_ text: String) -> Bool {
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("["), let open = line.firstIndex(of: "\""),
                let close = line.lastIndex(of: "\""), open < close
            {
                let name = String(line[line.index(after: open)..<close])
                if GitCleanup.stripPassword(fromURL: name) != name { return true }
                continue
            }
            guard let equals = line.firstIndex(of: "=") else { continue }
            let key = line[..<equals].trimmingCharacters(in: .whitespaces).lowercased()
            guard ["url", "pushurl", "insteadof", "pushinsteadof"].contains(key) else { continue }
            var value = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            if value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\"") {
                value = String(value.dropFirst().dropLast())
            }
            if GitCleanup.stripPassword(fromURL: value) != value { return true }
        }
        return false
    }
}
