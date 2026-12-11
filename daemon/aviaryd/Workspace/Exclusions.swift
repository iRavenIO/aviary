import AviaryKit
import Darwin
import Foundation

/// A file that was kept out of a workspace, for the run record.
public struct ExcludedFile: Sendable, Equatable, Codable {
    /// The path relative to the project root.
    public let path: String
    /// Why it was left out, in words for the person using Aviary.
    public let reason: String

    public init(path: String, reason: String) {
        self.path = path
        self.reason = reason
    }
}

/// The files that never enter a workspace (spec 9.11), and the removal of them.
///
/// The built-in patterns are the specification's. `extraPatterns` is `run.security.exclude`.
/// A pattern without a slash matches a name at any depth; a pattern with a slash is anchored
/// at the project root and `*` does not cross a slash. Spec is silent: an extra pattern may
/// also remove a folder, with everything in it.
/// Patterns match without regard to case, as the default volume does (L5).
/// Folders named `.git` are never entered: their configuration is the job of `GitCleanup`.
public struct Exclusions: Sendable {
    /// The most bytes of an `.npmrc`, `.pypirc` or `.yarnrc.yml` that are read. A larger file,
    /// or one that can't be read as text, counts as holding a token.
    public static let maxAuthFileBytes = 1024 * 1024

    public let extraPatterns: [String]

    public init(extraPatterns: [String] = []) {
        self.extraPatterns = extraPatterns
    }

    // MARK: Names

    /// The reason a file of this name is excluded by the built-in patterns, or nil. Does not
    /// look at the content: `.npmrc`, `.pypirc` and `.yarnrc.yml` need `hasAuthToken`.
    public static func builtInReason(forName name: String) -> String? {
        let lower = name.lowercased()
        if lower == ".env" { return "an environment file" }
        if lower.hasPrefix(".env.") {
            if [".env.example", ".env.sample", ".env.template"].contains(name) { return nil }
            return "an environment file"
        }
        for suffix in [".pem", ".key", ".p12", ".pfx", ".jks", ".keystore"]
        where lower.hasSuffix(suffix) {
            return "a key or certificate file"
        }
        for prefix in ["id_rsa", "id_ecdsa", "id_ed25519"] where lower.hasPrefix(prefix) {
            return "an SSH key"
        }
        if lower == ".netrc" || lower == ".git-credentials" { return "a credentials file" }
        return nil
    }

    static let authFileNames = [".npmrc", ".pypirc", ".yarnrc.yml"]

    /// True when the text of `.npmrc`, `.pypirc` or `.yarnrc.yml` holds an auth token or
    /// password. A value that is only an environment reference (`${NPM_TOKEN}`) is not one.
    public static func hasAuthToken(fileName: String, text: String) -> Bool {
        let keys: (String) -> Bool
        if fileName.lowercased() == ".yarnrc.yml" {
            // Quoted keys and flow style hide a key from a line reader, so the name is looked for
            // anywhere in the text, and a file that has it is excluded (finding L1).
            let lower = text.lowercased()
            if lower.contains("npmauthtoken") || lower.contains("npmauthident") { return true }
        }
        switch fileName.lowercased() {
        case ".npmrc":
            keys = {
                $0.hasSuffix("_authtoken") || $0.hasSuffix("_auth") || $0.hasSuffix("_password")
            }
        case ".pypirc":
            keys = { $0 == "password" || $0 == "token" }
        case ".yarnrc.yml":
            keys = { ["npmauthtoken", "npmauthident", "npmpassword"].contains($0) }
        default:
            return false
        }
        let yaml = fileName.lowercased() == ".yarnrc.yml"
        for rawLine in text.split(whereSeparator: { $0 == "\n" || $0 == "\r" }) {
            var line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#") || line.hasPrefix(";") || line.isEmpty { continue }
            if yaml, line.hasPrefix("- ") { line.removeFirst(2) }
            let splitters: [Character] =
                switch fileName.lowercased() {
                case ".npmrc": ["="]
                case ".pypirc": ["=", ":"]
                default: [":"]
                }
            guard let at = line.firstIndex(where: { splitters.contains($0) }) else { continue }
            let key = line[..<at].trimmingCharacters(in: .whitespaces).lowercased()
            var value = line[line.index(after: at)...].trimmingCharacters(in: .whitespaces)
            if yaml, let hash = value.range(of: " #") { value = String(value[..<hash.lowerBound]) }
            value = value.trimmingCharacters(in: CharacterSet(charactersIn: "\"' \t"))
            guard keys(key), !value.isEmpty else { continue }
            if value.hasPrefix("${") && value.hasSuffix("}")
                && !value.dropFirst(2).dropLast().contains("${")
            {
                continue
            }
            return true
        }
        return false
    }

    // MARK: Removal

    /// Deletes every excluded file below `root` (a descriptor of the workspace being built)
    /// and returns what it deleted, sorted by path. Links with an excluded name are deleted as
    /// links; nothing is followed.
    public func apply(to root: Int32) throws -> [ExcludedFile] {
        var found: [ExcludedFile] = []
        try visit(folder: root, relative: "", depth: 0, found: &found)
        return found.sorted { $0.path < $1.path }
    }

    /// What `apply` would delete below `root`, without deleting anything.
    public func list(in root: Int32) throws -> [ExcludedFile] {
        var found: [ExcludedFile] = []
        try visit(folder: root, relative: "", depth: 0, found: &found, remove: false)
        return found.sorted { $0.path < $1.path }
    }

    private func visit(
        folder: Int32, relative: String, depth: Int, found: inout [ExcludedFile],
        remove: Bool = true
    ) throws {
        guard depth <= CloneWalk.maxDepth + 1 else { return }
        var ignored = 0
        for name in try DirOps.names(of: folder, unreadable: &ignored) {
            let path = relative.isEmpty ? name : relative + "/" + name
            var st = stat()
            guard fstatat(folder, name, &st, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
            let type = st.st_mode & S_IFMT
            if let reason = try reason(
                folder: folder, name: name, path: path, type: type, size: Int64(st.st_size))
            {
                if remove { try DirOps.removeTree(parent: folder, name: name) }
                found.append(ExcludedFile(path: path, reason: reason))
                continue
            }
            if type == S_IFDIR && name.lowercased() != ".git" {
                let child = DirOps.openFolder(folder, name)
                guard child >= 0 else { throw DirOps.fail("Can't open", path) }
                defer { Darwin.close(child) }
                try visit(
                    folder: child, relative: path, depth: depth + 1, found: &found, remove: remove)
            }
        }
    }

    private func reason(
        folder: Int32, name: String, path: String, type: mode_t, size: Int64
    ) throws -> String? {
        if type != S_IFDIR, let builtIn = Self.builtInReason(forName: name) { return builtIn }
        if type == S_IFREG, Self.authFileNames.contains(name.lowercased()) {
            if try Self.readsAsToken(folder: folder, name: name, size: size) {
                return "holds an auth token"
            }
        }
        if type != S_IFREG && type != S_IFDIR && type != S_IFLNK { return nil }
        for pattern in extraPatterns where Self.matches(pattern: pattern, name: name, path: path) {
            return "matches the exclude pattern \(pattern)"
        }
        return nil
    }

    private static func readsAsToken(folder: Int32, name: String, size: Int64) throws -> Bool {
        guard size <= Int64(maxAuthFileBytes) else { return true }
        let fd = openat(folder, name, DirOps.readFlags)
        guard fd >= 0 else { return true }
        defer { Darwin.close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG else { return true }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = read(fd, &buffer, buffer.count)
            if count < 0 { return true }
            if count == 0 { break }
            data.append(contentsOf: buffer[0..<count])
            if data.count > maxAuthFileBytes { return true }
        }
        guard let text = String(data: data, encoding: .utf8) else { return true }
        return hasAuthToken(fileName: name, text: text)
    }

    // MARK: Paths without a file

    /// The reason given for an `.npmrc`, `.pypirc` or `.yarnrc.yml` matched by name alone.
    public static let authFileByNameReason =
        "may hold an auth token (matched by name only; the content was not read)"

    /// The reason a path would be kept out of a workspace, judged from the path alone, with no
    /// file on disk (amendment A5). `path` is relative to the project root and `/` separated.
    /// It follows `apply(to:)`: a folder on the path that an extra pattern matches excludes
    /// everything in it, a folder named `.git` is never entered, and the built-in names apply
    /// to the last part only, unless `isFolder` (a submodule) is set. An `.npmrc`, `.pypirc`
    /// or `.yarnrc.yml` that no other rule matches gets `authFileByNameReason`.
    ///
    /// The path so far is built only when an extra pattern holds a `/`, since only such a
    /// pattern matches against it: otherwise a deep path would cost time in the square of its
    /// depth (review A finding 1.2).
    public func reason(forPath path: String, isFolder: Bool = false) -> String? {
        // By byte: a `/` joined to a neighbour in one `Character` must still split the path.
        let parts = path.utf8.split(separator: UInt8(ascii: "/")).map {
            String(decoding: $0, as: UTF8.self)
        }
        let needsPrefix = extraPatterns.contains { $0.contains("/") }
        var prefix = ""
        for (index, part) in parts.enumerated() {
            if needsPrefix { prefix = prefix.isEmpty ? part : prefix + "/" + part }
            let folder = index < parts.count - 1 || isFolder
            if !folder, let builtIn = Self.builtInReason(forName: part) { return builtIn }
            for pattern in extraPatterns
            where Self.matches(pattern: pattern, name: part, path: prefix) {
                return "matches the exclude pattern \(pattern)"
            }
            if folder {
                if part.lowercased() == ".git" { return nil }
            } else if Self.authFileNames.contains(part.lowercased()) {
                return Self.authFileByNameReason
            }
        }
        return nil
    }

    static func matches(pattern: String, name: String, path: String) -> Bool {
        var text = pattern.trimmingCharacters(in: .whitespaces)
        while text.hasPrefix("./") { text.removeFirst(2) }
        if text.hasPrefix("**/") { text.removeFirst(3) }
        while text.hasSuffix("/") { text.removeLast() }
        guard !text.isEmpty else { return false }
        if text.hasPrefix("/") {
            text.removeFirst()
            return fnmatch(text, path, FNM_PATHNAME | FNM_CASEFOLD) == 0
        }
        if text.contains("/") { return fnmatch(text, path, FNM_PATHNAME | FNM_CASEFOLD) == 0 }
        return fnmatch(text, name, FNM_CASEFOLD) == 0
    }
}
