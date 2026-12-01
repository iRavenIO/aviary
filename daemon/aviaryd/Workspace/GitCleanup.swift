import AviaryKit
import Darwin
import Foundation

/// The cleaning of `.git` in a workspace (spec 9.3 step 4, amendment A5, ruling R11).
///
/// Nothing here runs `git` (MC-8). It reads git's configuration format itself, as text, and
/// writes the cleaned text back. Every file named `config` below `.git` is cleaned, as is
/// `config.worktree` (spec is silent: git reads the same keys from it). Every folder named
/// `hooks` below `.git` is replaced by an empty one. When `.git` is a file or a link, it is
/// removed and the workspace has no git data.
///
/// What is removed from a configuration: the sections `credential`, `include` and `includeIf`
/// with every key in them; the keys `core.fsmonitor`, `core.sshCommand` and `core.hooksPath`;
/// and the user information of URLs in `remote.*.url`, `remote.*.pushurl` and
/// `url.*.insteadOf` (and the section `url "<base>"` when the base itself holds a password).
/// Spec is silent on token-as-user URLs: for http, https, ftp and ftps the whole user
/// information goes; for other schemes only the password goes. A configuration that this
/// parser can't read with certainty is replaced by an empty file, never kept.
public struct GitCleanup: Sendable {
    /// What the workspace holds of git.
    public enum GitData: Sendable, Equatable {
        /// There was no `.git`.
        case none
        /// A `.git` folder, kept and cleaned.
        case folder
        /// `.git` was a file (a worktree or submodule), a link or something else. It was removed.
        case removed
    }

    /// What the cleaning did.
    public struct Result: Sendable, Equatable {
        public var gitData: GitData = .none
        /// Paths of configuration files that were rewritten, relative to the workspace.
        public var configsCleaned: [String] = []
        /// Paths of configuration files that could not be read with certainty and were emptied.
        public var configsEmptied: [String] = []
        /// Paths of configuration links and special files that were removed.
        public var configsRemoved: [String] = []
        /// Paths of every `.git` folder that was cleaned, the root's included.
        public var gitFoldersCleaned: [String] = []
        /// Paths of nested `.git` files and links (worktree or submodule pointers) removed.
        public var gitPointersRemoved: [String] = []
        /// Paths of `hooks` folders that were replaced by empty ones.
        public var hooksEmptied: [String] = []
        /// What was taken out, such as `core.fsmonitor in .git/config`.
        public var removedKeys: [String] = []

        public init() {}
    }

    /// The most bytes of a configuration file that are read. A larger file is emptied.
    public static let maxConfigBytes = 4 * 1024 * 1024

    public init() {}

    /// Cleans every git metadata folder below the folder behind `root`, at any depth (finding
    /// H1): `root/.git` and the `.git` of every nested clone the walk copied. A project root
    /// without `.git` that holds several clones is cleaned the same way. A `.git` that is a
    /// file or a link, nested or not, is removed. Links to folders are never entered.
    public func run(on root: Int32) throws -> Result {
        var result = Result()
        try find(in: root, relative: "", depth: 0, result: &result)
        return result
    }

    /// Looks for `.git` entries in one folder and goes down into the other folders.
    private func find(
        in folder: Int32, relative: String, depth: Int, result: inout Result
    ) throws {
        guard depth <= CloneWalk.maxDepth + 1 else {
            throw AviaryError(
                .capacity, message: "\(relative) is nested too deep to clean for a workspace.")
        }
        var ignored = 0
        for name in try DirOps.names(of: folder, unreadable: &ignored) {
            let path = relative.isEmpty ? name : relative + "/" + name
            var st = stat()
            guard fstatat(folder, name, &st, AT_SYMLINK_NOFOLLOW) == 0 else {
                if errno == ENOENT { continue }
                throw DirOps.fail("Can't read", path)
            }
            let type = st.st_mode & S_IFMT
            if name.lowercased() == ".git" {
                try cleanGit(
                    parent: folder, name: name, path: path, type: type, isRoot: relative.isEmpty,
                    depth: depth, result: &result)
            } else if type == S_IFDIR {
                let child = DirOps.openFolder(folder, name)
                guard child >= 0 else { throw DirOps.fail("Can't open", path) }
                defer { Darwin.close(child) }
                try find(in: child, relative: path, depth: depth + 1, result: &result)
            }
        }
    }

    private func cleanGit(
        parent: Int32, name: String, path: String, type: mode_t, isRoot: Bool, depth: Int,
        result: inout Result
    ) throws {
        guard type == S_IFDIR else {
            try DirOps.removeTree(parent: parent, name: name)
            if isRoot {
                result.gitData = .removed
            } else {
                result.gitPointersRemoved.append(path)
            }
            return
        }
        let git = DirOps.openFolder(parent, name)
        guard git >= 0 else { throw DirOps.fail("Can't open", path) }
        defer { Darwin.close(git) }
        if isRoot { result.gitData = .folder }
        result.gitFoldersCleaned.append(path)
        try visit(folder: git, relative: path, scope: .main, depth: depth, result: &result)
    }

    /// Where a folder under `.git` sits. The cleaning is limited to the places git reads
    /// hooks and configuration from (finding L2), so a branch named `hooks` or `config` stays.
    private enum Scope {
        /// The `.git` folder itself: `hooks`, `config`, `config.worktree`, `modules`, `worktrees`.
        case main
        /// Below `modules`, at any depth: every folder may be a repository of a submodule.
        case modules
        /// The `worktrees` folder: one folder per worktree.
        case worktrees
        /// One worktree's folder, of which only `config.worktree` is read.
        case worktree
    }

    /// Folders of a repository that hold references and objects, never configuration.
    private static let dataFolders: Set<String> = ["refs", "objects", "logs"]

    private func visit(
        folder: Int32, relative: String, scope: Scope, depth: Int, result: inout Result
    ) throws {
        guard depth <= CloneWalk.maxDepth + 1 else {
            throw AviaryError(
                .capacity, message: "\(relative) is nested too deep to clean for a workspace.")
        }
        var ignored = 0
        var isRepository = false
        let names = try DirOps.names(of: folder, unreadable: &ignored)
        if scope != .main, names.contains("HEAD") {
            var head = stat()
            isRepository =
                fstatat(folder, "HEAD", &head, AT_SYMLINK_NOFOLLOW) == 0
                && head.st_mode & S_IFMT == S_IFREG
        }
        for name in names {
            let path = relative + "/" + name
            var st = stat()
            guard fstatat(folder, name, &st, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
            let type = st.st_mode & S_IFMT
            let lower = name.lowercased()
            let below: Scope?
            switch scope {
            case .main:
                if lower == "hooks" {
                    try emptyHooks(folder: folder, name: name, path: path, result: &result)
                    continue
                }
                if lower == "config" || lower == "config.worktree" {
                    try cleanIfFile(
                        folder: folder, name: name, path: path, st: st, result: &result)
                    continue
                }
                below = lower == "modules" ? .modules : lower == "worktrees" ? .worktrees : nil
            case .modules:
                if lower == "hooks" {
                    try emptyHooks(folder: folder, name: name, path: path, result: &result)
                    continue
                }
                if lower == "config" || lower == "config.worktree" {
                    try cleanIfFile(
                        folder: folder, name: name, path: path, st: st, result: &result)
                    continue
                }
                // The references and objects of a repository can hold any name.
                below = isRepository && Self.dataFolders.contains(lower) ? nil : .modules
            case .worktrees:
                below = type == S_IFDIR ? .worktree : nil
            case .worktree:
                if lower == "config.worktree" {
                    try cleanIfFile(
                        folder: folder, name: name, path: path, st: st, result: &result)
                    continue
                }
                below = nil
            }
            if type == S_IFDIR, let below {
                let child = DirOps.openFolder(folder, name)
                guard child >= 0 else { throw DirOps.fail("Can't open", path) }
                defer { Darwin.close(child) }
                try visit(
                    folder: child, relative: path, scope: below, depth: depth + 1, result: &result)
            }
        }
    }

    private func emptyHooks(
        folder: Int32, name: String, path: String, result: inout Result
    ) throws {
        try DirOps.removeTree(parent: folder, name: name)
        guard mkdirat(folder, name, 0o755) == 0 else {
            throw DirOps.fail("Can't make", path)
        }
        result.hooksEmptied.append(path)
    }

    /// Cleans a configuration file. A folder of that name is not one, and is left alone.
    private func cleanIfFile(
        folder: Int32, name: String, path: String, st: stat, result: inout Result
    ) throws {
        guard st.st_mode & S_IFMT != S_IFDIR else { return }
        try cleanFile(
            folder: folder, name: name, path: path, type: st.st_mode & S_IFMT, mode: st.st_mode,
            result: &result)
    }

    private func cleanFile(
        folder: Int32, name: String, path: String, type: mode_t, mode: mode_t,
        result: inout Result
    ) throws {
        guard type == S_IFREG else {
            try DirOps.removeTree(parent: folder, name: name)
            result.configsRemoved.append(path)
            return
        }
        let output: Data
        if let original = Self.read(folder: folder, name: name),
            let cleaned = Self.cleanConfig(original)
        {
            result.removedKeys += cleaned.removed.map { "\($0) in \(path)" }
            result.configsCleaned.append(path)
            output = cleaned.data
        } else {
            result.configsEmptied.append(path)
            output = Data()
        }
        try Self.replace(folder: folder, name: name, path: path, mode: mode, data: output)
    }

    private static func read(folder: Int32, name: String) -> Data? {
        let fd = openat(folder, name, DirOps.readFlags)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG,
            st.st_size <= off_t(maxConfigBytes)
        else { return nil }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count < 0 { return nil }
            if count == 0 { return data }
            data.append(contentsOf: buffer[0..<count])
            if data.count > maxConfigBytes { return nil }
        }
    }

    /// Writes `data` to a new file beside `name` and renames it over `name`.
    private static func replace(
        folder: Int32, name: String, path: String, mode: mode_t, data: Data
    ) throws {
        let temporary = ".aviary-clean-\(UUID().uuidString)"
        let fd = openat(
            folder, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
            (mode & 0o777) | 0o600)
        guard fd >= 0 else { throw DirOps.fail("Can't write", path) }
        var ok = true
        data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let written = write(fd, raw.baseAddress! + offset, raw.count - offset)
                if written <= 0 {
                    ok = false
                    return
                }
                offset += written
            }
        }
        let code = errno
        Darwin.close(fd)
        guard ok, renameat(folder, temporary, folder, name) == 0 else {
            let failure = ok ? errno : code
            unlinkat(folder, temporary, 0)
            throw DirOps.fail("Can't write", path, code: failure)
        }
    }

    // MARK: Configuration text

    /// The cleaned configuration and what was taken out of it.
    public struct Cleaned: Sendable, Equatable {
        public let data: Data
        public let removed: [String]
    }

    /// Cleans the text of a git configuration file. Returns nil when the text can't be read
    /// with certainty (an unterminated quote, a bad header, a bad escape, a key without a name).
    public static func cleanConfig(_ input: Data) -> Cleaned? {
        var parser = ConfigParser(bytes: [UInt8](input))
        return parser.run()
    }

    /// The same for text.
    public static func cleanConfig(_ text: String) -> (text: String, removed: [String])? {
        guard let cleaned = cleanConfig(Data(text.utf8)) else { return nil }
        return (String(decoding: cleaned.data, as: UTF8.self), cleaned.removed)
    }

    /// Removes the user information that carries a secret from a URL (see the type comment).
    public static func stripPassword(fromURL value: String) -> String {
        guard let marker = value.range(of: "://") else { return value }
        let scheme = value[..<marker.lowerBound].lowercased()
        let rest = value[marker.upperBound...]
        let end = rest.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) ?? rest.endIndex
        let authority = rest[..<end]
        guard let at = authority.lastIndex(of: "@") else { return value }
        let userinfo = authority[..<at]
        let host = authority[authority.index(after: at)...]
        let tail = rest[end...]
        let web = ["http", "https", "ftp", "ftps"].contains(scheme)
        if web {
            return String(value[..<marker.upperBound]) + host + tail
        }
        guard let colon = userinfo.firstIndex(of: ":") else { return value }
        return String(value[..<marker.upperBound]) + userinfo[..<colon] + "@" + host + tail
    }

    /// Removes user information from every URL in a text: a value, or a section's subsection.
    /// The text may hold several URLs, and the authority of one may hold spaces or a CR, which
    /// git keeps as part of a value (findings M3 and L3).
    static func stripURLs(_ text: String) -> String {
        func isSchemeCharacter(_ char: Character) -> Bool {
            char.isASCII && (char.isLetter || char.isNumber || "+-.".contains(char))
        }
        var done = ""
        var rest = Substring(text)
        while let marker = rest.range(of: "://") {
            var start = marker.lowerBound
            while start > rest.startIndex, isSchemeCharacter(rest[rest.index(before: start)]) {
                start = rest.index(before: start)
            }
            let after = rest[marker.upperBound...]
            let end =
                after.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" })
                ?? rest.endIndex
            let stripped = stripPassword(fromURL: String(rest[start..<end]))
            let prefixLength = rest.distance(from: start, to: marker.upperBound)
            done += rest[..<start]
            done += stripped.prefix(prefixLength)
            rest = Substring(String(stripped.dropFirst(prefixLength)) + rest[end...])
        }
        return done + rest
    }

    private struct ConfigParser {
        let bytes: [UInt8]
        var out: [UInt8] = []
        var removed: [String] = []
        var section = ""
        var subsection: String?
        var dropping = false
        /// The text of the header that replaces the one read, when its subsection held user
        /// information.
        var rewrittenHeader: String?

        init(bytes: [UInt8]) { self.bytes = bytes }

        private static let space = UInt8(ascii: " ")
        private static let tab = UInt8(ascii: "\t")
        private static let newline = UInt8(ascii: "\n")
        private static let carriage = UInt8(ascii: "\r")
        private static let quote = UInt8(ascii: "\"")
        private static let backslash = UInt8(ascii: "\\")

        /// Git skips a CR before an LF as white space. A CR elsewhere is part of a value.
        private func isBlank(_ byte: UInt8) -> Bool {
            byte == Self.space || byte == Self.tab || byte == Self.carriage
        }
        /// A line ends on LF only, as in git (finding L3). A bare CR does not end one.
        private func isEOL(_ byte: UInt8) -> Bool { byte == Self.newline }

        mutating func run() -> Cleaned? {
            let n = bytes.count
            var i = 0
            while i < n {
                var j = i
                while j < n, isBlank(bytes[j]) { j += 1 }
                if j >= n {
                    out += bytes[i..<n]
                    break
                }
                let c = bytes[j]
                if isEOL(c) {
                    out += bytes[i...j]
                    i = j + 1
                } else if c == UInt8(ascii: "#") || c == UInt8(ascii: ";") {
                    var k = j
                    while k < n, !isEOL(bytes[k]) { k += 1 }
                    out += bytes[i..<k]
                    i = k
                } else if c == UInt8(ascii: "[") {
                    guard let end = header(at: j) else { return nil }
                    if dropping {
                        removed.append(sectionLabel())
                    } else if let rewrittenHeader {
                        out += bytes[i..<j]
                        out += Array(rewrittenHeader.utf8)
                        removed.append("user information in \(sectionLabel())")
                    } else {
                        out += bytes[i..<end]
                    }
                    i = end
                } else {
                    guard let end = statement(from: i, keyAt: j) else { return nil }
                    i = end
                }
            }
            return Cleaned(data: Data(out), removed: removed)
        }

        private func sectionLabel() -> String {
            "section [\(section)\(safeSubsection.map { " \"\($0)\"" } ?? "")]"
        }

        /// The subsection without user information, for the report: a record must not hold the
        /// secret that was taken out.
        private var safeSubsection: String? { subsection.map(GitCleanup.stripURLs) }

        private static func quoted(_ text: String) -> String {
            var result = "\""
            for char in text {
                if char == "\"" || char == "\\" { result.append("\\") }
                result.append(char)
            }
            return result + "\""
        }

        /// Reads a header at `start` (a `[`). Sets the section state. Returns the index after
        /// the `]`.
        private mutating func header(at start: Int) -> Int? {
            let n = bytes.count
            var i = start + 1
            var name = ""
            while i < n, let char = nameCharacter(bytes[i], allowDot: true) {
                name.append(char)
                i += 1
            }
            guard !name.isEmpty else { return nil }
            var sub: String?
            var skip = i
            while skip < n, isBlank(bytes[skip]) { skip += 1 }
            if skip > i, skip < n, bytes[skip] == Self.quote {
                var text: [UInt8] = []
                i = skip + 1
                while true {
                    guard i < n, !isEOL(bytes[i]) else { return nil }
                    if bytes[i] == Self.quote { break }
                    if bytes[i] == Self.backslash {
                        i += 1
                        guard i < n, !isEOL(bytes[i]) else { return nil }
                    }
                    text.append(bytes[i])
                    i += 1
                }
                sub = String(decoding: text, as: UTF8.self)
                i += 1
            } else if let dot = name.firstIndex(of: ".") {
                sub = String(name[name.index(after: dot)...])
                name = String(name[..<dot])
            }
            guard i < n, bytes[i] == UInt8(ascii: "]") else { return nil }
            section = name.lowercased()
            subsection = sub
            dropping = Self.dropsSection(section, sub)
            rewrittenHeader = nil
            if !dropping, let sub, GitCleanup.stripURLs(sub) != sub {
                rewrittenHeader = "[\(name) \(Self.quoted(GitCleanup.stripURLs(sub)))]"
            }
            return i + 1
        }

        private static func dropsSection(_ section: String, _ sub: String?) -> Bool {
            if ["credential", "include", "includeif"].contains(section) { return true }
            if section == "url", let sub { return GitCleanup.stripPassword(fromURL: sub) != sub }
            return false
        }

        private func nameCharacter(_ byte: UInt8, allowDot: Bool) -> Character? {
            let isAlnum =
                (byte >= UInt8(ascii: "a") && byte <= UInt8(ascii: "z"))
                || (byte >= UInt8(ascii: "A") && byte <= UInt8(ascii: "Z"))
                || (byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9"))
            if isAlnum || byte == UInt8(ascii: "-") || (allowDot && byte == UInt8(ascii: ".")) {
                return Character(UnicodeScalar(byte))
            }
            return nil
        }

        /// Reads one `key`, `key =` or `key = value` and decides. `from` is the line start,
        /// `keyAt` the first byte of the key. Returns the index where the statement ends (at a
        /// comment or a line end, not past it).
        private mutating func statement(from: Int, keyAt: Int) -> Int? {
            let n = bytes.count
            var i = keyAt
            var key = ""
            while i < n, let char = nameCharacter(bytes[i], allowDot: false) {
                key.append(char)
                i += 1
            }
            guard let first = key.unicodeScalars.first, CharacterSet.letters.contains(first),
                first.isASCII
            else { return nil }
            var j = i
            while j < n, isBlank(bytes[j]) { j += 1 }
            var value: String?
            var end = i
            if j < n, bytes[j] == UInt8(ascii: "=") {
                guard let (decoded, stop) = readValue(from: j + 1) else { return nil }
                value = decoded
                end = stop
            } else if j >= n || isEOL(bytes[j]) || bytes[j] == UInt8(ascii: "#")
                || bytes[j] == UInt8(ascii: ";")
            {
                end = i
            } else {
                return nil
            }
            let lowerKey = key.lowercased()
            if dropping || Self.dropsKey(section, subsection, lowerKey) {
                removed.append("\(section)\(safeSubsection.map { ".\($0)" } ?? "").\(lowerKey)")
                return end
            }
            if let value {
                let stripped = GitCleanup.stripURLs(value)
                if stripped != value {
                    out += bytes[from..<keyAt]
                    out += Array("\(key) = \(Self.encode(stripped))".utf8)
                    removed.append(
                        "password in \(section)\(safeSubsection.map { ".\($0)" } ?? "").\(lowerKey)"
                    )
                    return end
                }
            }
            out += bytes[from..<end]
            return end
        }

        private static func dropsKey(_ section: String, _ sub: String?, _ key: String) -> Bool {
            _ = sub
            return
                (section == "core" && sub == nil
                && ["fsmonitor", "sshcommand", "hookspath"].contains(key))
                // A token in a header, a mail password: `http.extraHeader` and
                // `http.<url>.extraHeader`, `sendemail.smtpPass` (finding M3).
                || (section == "http" && key == "extraheader")
                || (section == "sendemail" && key == "smtppass")
        }

        private static func encode(_ value: String) -> String {
            let needs =
                value.hasPrefix(" ") || value.hasSuffix(" ") || value.hasPrefix("\t")
                || value.hasSuffix("\t")
                || value.contains(where: { "#;\"\\\n".contains($0) })
            guard needs else { return value }
            var text = "\""
            for char in value {
                switch char {
                case "\"": text += "\\\""
                case "\\": text += "\\\\"
                case "\n": text += "\\n"
                default: text.append(char)
                }
            }
            return text + "\""
        }

        /// Reads a value after `=`. Returns the decoded value and the index where it ends (at
        /// an unquoted comment character or a line end). Nil on a quote left open, a bad escape
        /// or a line end inside quotes.
        private func readValue(from start: Int) -> (String, Int)? {
            let n = bytes.count
            var i = start
            var decoded: [UInt8] = []
            var inQuote = false
            while i < n {
                let b = bytes[i]
                if b == Self.backslash {
                    guard i + 1 < n else { return nil }
                    let next = bytes[i + 1]
                    if next == Self.newline {
                        i += 2
                        continue
                    }
                    if next == Self.carriage, i + 2 < n, bytes[i + 2] == Self.newline {
                        i += 3
                        continue
                    }
                    switch next {
                    case UInt8(ascii: "n"): decoded.append(Self.newline)
                    case UInt8(ascii: "t"): decoded.append(Self.tab)
                    case UInt8(ascii: "b"): decoded.append(8)
                    case Self.quote, Self.backslash: decoded.append(next)
                    default: return nil
                    }
                    i += 2
                    continue
                }
                if isEOL(b) {
                    if inQuote { return nil }
                    break
                }
                if b == Self.quote {
                    inQuote.toggle()
                    i += 1
                    continue
                }
                if !inQuote, b == UInt8(ascii: "#") || b == UInt8(ascii: ";") { break }
                decoded.append(b)
                i += 1
            }
            if inQuote { return nil }
            let text = String(decoding: decoded, as: UTF8.self)
            let blank = CharacterSet.whitespaces.union(CharacterSet(charactersIn: "\r"))
            return (text.trimmingCharacters(in: blank), i)
        }
    }
}
