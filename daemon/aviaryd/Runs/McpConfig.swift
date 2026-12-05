import AviaryConfig
import AviaryKit
import Foundation

// The MCP allowlist of a run (amendment C46, choices S1 to S4 of the context plan's stage 2).
//
// The daemon reads the project's `.mcp.json` on the Mac, keeps the servers whose names are on
// `run.agent.mcp.allow`, and sends the result to the guest as a file of the agent's home. The
// project file is not trusted: it is read once, without following a link, up to a fixed size,
// and parsed by a strict parser with a nesting limit that refuses duplicate keys. A kept
// server's value is copied byte for byte; the names in the result are the list's own, which
// passed `McpChecks.isValidName`. Nothing of the file's text is ever quoted in a message.

public enum McpConfig {
    /// The file the daemon reads, in the project's root folder.
    public static let projectFileName = ".mcp.json"
    /// The most bytes of the project's file that are read. A larger file refuses the start.
    public static let maxProjectFileBytes = 256 * 1024
    /// The deepest nesting of arrays and objects the parser follows.
    public static let maxDepth = 64
    /// The room the guest needs for its own home file (the agent's pre-seeded state, written
    /// next to the host's files and counted in the same limit).
    public static let guestReserveBytes = 16 * 1024
    /// The most bytes of the file sent to the guest: the guest's limit for all home files
    /// (`GuestLimits.homeFilesBytes`) less the guest's own reserve.
    public static let maxRenderedBytes = GuestLimits.homeFilesBytes - guestReserveBytes
    /// The file's path relative to the guest user's home. The guest makes the `.aviary` folder
    /// (mode 0700, owned by the agent user) when it is not there (`WriteHomeFiles`).
    public static let homeRelativePath = ".aviary/mcp.json"
    /// The home of the guest user `agent`, as `configureRun` names it.
    public static let guestHome = "/home/agent"
    /// The absolute path the agent is given (choice S4).
    public static let guestPath = guestHome + "/" + homeRelativePath
    /// The file's mode in the guest.
    public static let fileMode = "0644"

    /// The file for the guest and the plain notes about names that were left out.
    public struct Rendered: Sendable, Equatable {
        /// `{"mcpServers":{...}}` and a line break, keys sorted.
        public var data: [UInt8]
        /// The names that were kept, sorted.
        public var kept: [String]
        /// One plain note per reason a name was left out. Never quotes the file's text.
        public var notes: [String]
    }

    /// What reading the project's file gave.
    enum ProjectFile {
        /// The file is not there.
        case missing
        /// The file could not be used; the reason is a plain phrase of the daemon's own.
        case unusable(String)
        /// The members of `mcpServers`: each name (unescaped) with its value's raw bytes, and
        /// whether that value is an object.
        case servers([String: Server])
    }

    /// One member of `mcpServers`.
    struct Server {
        var bytes: ArraySlice<UInt8>
        var isObject: Bool
    }

    /// The file for `allow`, from the `.mcp.json` in `projectRoot`. An empty list gives
    /// `{"mcpServers":{}}` and reads nothing. A missing or unusable file, or a name the file
    /// does not define, leaves the name out with a note. Throws `invalidState` when the project
    /// file is larger than `maxProjectFileBytes` or the result larger than `maxRenderedBytes`.
    public static func render(allow: [String], projectRoot: String) throws(AviaryError)
        -> Rendered
    {
        // The configuration checked the list; it is checked again so that only a valid name can
        // reach the file. A name that fails is never looked up or copied.
        let names = Array(Set(allow.filter { McpChecks.isValidName($0) })).sorted()
        guard !names.isEmpty else {
            return Rendered(data: Array(#"{"mcpServers":{}}"#.utf8) + [0x0A], kept: [], notes: [])
        }
        let file = try readProjectFile(root: projectRoot)
        var kept: [(String, ArraySlice<UInt8>)] = []
        var notes: [String] = []
        let listed = names.joined(separator: ", ")
        switch file {
        case .missing:
            notes.append(
                "The project has no \(projectFileName), so these MCP servers on "
                    + "run.agent.mcp.allow are left out: \(listed).")
        case .unusable(let reason):
            notes.append(
                "The project's \(projectFileName) \(reason), so these MCP servers on "
                    + "run.agent.mcp.allow are left out: \(listed).")
        case .servers(let servers):
            var missing: [String] = []
            var notObjects: [String] = []
            for name in names {
                guard let server = servers[name] else {
                    missing.append(name)
                    continue
                }
                guard server.isObject else {
                    notObjects.append(name)
                    continue
                }
                kept.append((name, server.bytes))
            }
            if !missing.isEmpty {
                notes.append(
                    "The project's \(projectFileName) does not define these MCP servers on "
                        + "run.agent.mcp.allow, so they are left out: "
                        + missing.joined(separator: ", ") + ".")
            }
            if !notObjects.isEmpty {
                notes.append(
                    "In the project's \(projectFileName) these MCP servers are not objects, so "
                        + "they are left out: " + notObjects.joined(separator: ", ") + ".")
            }
        }
        var out = Array(#"{"mcpServers":{"#.utf8)
        for (index, (name, bytes)) in kept.enumerated() {
            if index > 0 { out.append(UInt8(ascii: ",")) }
            // A valid name is ASCII letters, digits, `-` and `_`: nothing to escape.
            out += Array("\"\(name)\":".utf8)
            out += bytes
        }
        out += Array("}}\n".utf8)
        guard out.count <= maxRenderedBytes else {
            throw AviaryError(
                .invalidState,
                message: "The MCP servers on run.agent.mcp.allow take \(out.count) bytes, more "
                    + "than the \(maxRenderedBytes) a run can pass to the agent. Remove servers "
                    + "from the list.")
        }
        return Rendered(data: out, kept: kept.map(\.0), notes: notes)
    }

    // MARK: Reading

    /// Reads `.mcp.json` in `root`: the root opened as a folder, the file opened below it
    /// without following a link, without blocking, and only when it is a regular file of at
    /// most `maxProjectFileBytes`.
    static func readProjectFile(root: String) throws(AviaryError) -> ProjectFile {
        let rootFD = open(root, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard rootFD >= 0 else { return .unusable("could not be read") }
        defer { close(rootFD) }
        let fd = openat(rootFD, projectFileName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            switch errno {
            case ENOENT: return .missing
            case ELOOP: return .unusable("is a link, which is not followed")
            default: return .unusable("could not be read")
            }
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { return .unusable("could not be read") }
        guard info.st_mode & S_IFMT == S_IFREG else { return .unusable("is not a plain file") }
        guard info.st_size <= off_t(maxProjectFileBytes) else { throw tooLarge() }
        // Read one byte past the bound, so a file that grew since `fstat` is caught too.
        var bytes = [UInt8](repeating: 0, count: maxProjectFileBytes + 1)
        var count = 0
        while count < bytes.count {
            let got = bytes.withUnsafeMutableBytes { buffer in
                read(fd, buffer.baseAddress! + count, buffer.count - count)
            }
            if got < 0 {
                if errno == EINTR { continue }
                return .unusable("could not be read")
            }
            if got == 0 { break }
            count += got
        }
        guard count <= maxProjectFileBytes else { throw tooLarge() }
        bytes.removeSubrange(count...)
        guard let servers = parseServers(bytes) else {
            return .unusable("is not valid (it must be one JSON object with an object mcpServers)")
        }
        return .servers(servers)
    }

    private static func tooLarge() -> AviaryError {
        AviaryError(
            .invalidState,
            message: "The project's \(projectFileName) is larger than \(maxProjectFileBytes) "
                + "bytes, so run.agent.mcp.allow cannot be used. Make the file smaller, or remove "
                + "run.agent.mcp.allow.")
    }

    /// The members of the top level's `mcpServers`, or nil when `bytes` is not one valid JSON
    /// object (RFC 8259, UTF-8, no byte order mark, at most `maxDepth` deep, no duplicate key
    /// in any object) whose `mcpServers` is an object.
    static func parseServers(_ bytes: [UInt8]) -> [String: Server]? {
        guard String(validating: bytes, as: UTF8.self) != nil else { return nil }
        var parser = StrictJSON(bytes: bytes)
        guard let top = parser.document(), case .object(let members) = top.kind,
            let servers = members.first(where: { $0.key == "mcpServers" })?.value,
            case .object(let entries) = servers.kind
        else { return nil }
        var out: [String: Server] = [:]
        // Only a key that passes the name rule is kept: it is ASCII, so Swift's canonical
        // string equality (U+212A KELVIN SIGN equals "K") can never join two keys here. Any
        // other key is never looked up and never copied.
        for entry in entries where McpChecks.isValidName(entry.key) {
            let isObject: Bool
            if case .object = entry.value.kind { isObject = true } else { isObject = false }
            out[entry.key] = Server(bytes: bytes[entry.value.range], isObject: isObject)
        }
        return out
    }
}

/// A strict JSON parser that keeps the byte range of each value. It refuses anything RFC 8259
/// does not allow, nesting past `McpConfig.maxDepth`, and a key that appears twice in one
/// object (compared after unescaping, scalar by scalar). Only the members of objects at the
/// top two levels are kept; deeper values are checked and skipped.
struct StrictJSON {
    struct Value {
        enum Kind {
            case object([(key: String, value: Value)])
            case other
        }
        var kind: Kind
        var range: Range<Int>
    }

    let bytes: [UInt8]
    var at = 0

    init(bytes: [UInt8]) { self.bytes = bytes }

    /// The one value of the document, with only white space around it.
    mutating func document() -> Value? {
        skipSpace()
        guard let value = value(depth: 1, keep: 2) else { return nil }
        skipSpace()
        return at == bytes.count ? value : nil
    }

    private mutating func skipSpace() {
        while at < bytes.count, [0x20, 0x09, 0x0A, 0x0D].contains(bytes[at]) { at += 1 }
    }

    private mutating func literal(_ word: String) -> Bool {
        let text = Array(word.utf8)
        guard at + text.count <= bytes.count, bytes[at..<(at + text.count)].elementsEqual(text)
        else { return false }
        at += text.count
        return true
    }

    /// `keep`: how many more levels of object members to keep.
    private mutating func value(depth: Int, keep: Int) -> Value? {
        guard at < bytes.count else { return nil }
        let start = at
        switch bytes[at] {
        case UInt8(ascii: "{"):
            guard depth <= McpConfig.maxDepth else { return nil }
            guard let members = object(depth: depth, keep: keep) else { return nil }
            return Value(kind: .object(members), range: start..<at)
        case UInt8(ascii: "["):
            guard depth <= McpConfig.maxDepth, array(depth: depth) else { return nil }
        case UInt8(ascii: "\""):
            guard string() != nil else { return nil }
        case UInt8(ascii: "t"):
            guard literal("true") else { return nil }
        case UInt8(ascii: "f"):
            guard literal("false") else { return nil }
        case UInt8(ascii: "n"):
            guard literal("null") else { return nil }
        default:
            guard number() else { return nil }
        }
        return Value(kind: .other, range: start..<at)
    }

    private mutating func object(depth: Int, keep: Int) -> [(key: String, value: Value)]? {
        at += 1
        var members: [(key: String, value: Value)] = []
        var keys = Set<[UInt32]>()
        skipSpace()
        if at < bytes.count, bytes[at] == UInt8(ascii: "}") {
            at += 1
            return members
        }
        while true {
            skipSpace()
            guard at < bytes.count, bytes[at] == UInt8(ascii: "\""), let key = string() else {
                return nil
            }
            // Duplicate keys: compared scalar by scalar, not by Swift's canonical equality.
            guard keys.insert(key).inserted else { return nil }
            skipSpace()
            guard at < bytes.count, bytes[at] == UInt8(ascii: ":") else { return nil }
            at += 1
            skipSpace()
            guard let item = value(depth: depth + 1, keep: keep - 1) else { return nil }
            if keep > 0 {
                var text = String.UnicodeScalarView()
                for scalar in key { text.append(Unicode.Scalar(scalar)!) }
                members.append((String(text), item))
            }
            skipSpace()
            guard at < bytes.count else { return nil }
            if bytes[at] == UInt8(ascii: ",") {
                at += 1
                continue
            }
            guard bytes[at] == UInt8(ascii: "}") else { return nil }
            at += 1
            return members
        }
    }

    private mutating func array(depth: Int) -> Bool {
        at += 1
        skipSpace()
        if at < bytes.count, bytes[at] == UInt8(ascii: "]") {
            at += 1
            return true
        }
        while true {
            skipSpace()
            guard value(depth: depth + 1, keep: 0) != nil else { return false }
            skipSpace()
            guard at < bytes.count else { return false }
            if bytes[at] == UInt8(ascii: ",") {
                at += 1
                continue
            }
            guard bytes[at] == UInt8(ascii: "]") else { return false }
            at += 1
            return true
        }
    }

    /// A string at `at`; returns its scalars, unescaped. Refuses a control character, a bad
    /// escape and a lone surrogate. The input is valid UTF-8 (checked before).
    private mutating func string() -> [UInt32]? {
        at += 1
        var scalars: [UInt32] = []
        var runStart = at
        func flush(_ end: Int) {
            if end > runStart, let text = String(validating: bytes[runStart..<end], as: UTF8.self) {
                scalars += text.unicodeScalars.map(\.value)
            }
        }
        while at < bytes.count {
            let byte = bytes[at]
            switch byte {
            case UInt8(ascii: "\""):
                flush(at)
                at += 1
                return scalars
            case 0x00..<0x20:
                return nil
            case UInt8(ascii: "\\"):
                flush(at)
                at += 1
                guard at < bytes.count else { return nil }
                switch bytes[at] {
                case UInt8(ascii: "\""): scalars.append(0x22)
                case UInt8(ascii: "\\"): scalars.append(0x5C)
                case UInt8(ascii: "/"): scalars.append(0x2F)
                case UInt8(ascii: "b"): scalars.append(0x08)
                case UInt8(ascii: "f"): scalars.append(0x0C)
                case UInt8(ascii: "n"): scalars.append(0x0A)
                case UInt8(ascii: "r"): scalars.append(0x0D)
                case UInt8(ascii: "t"): scalars.append(0x09)
                case UInt8(ascii: "u"):
                    guard let first = hex4(at + 1) else { return nil }
                    at += 4
                    if (0xD800...0xDBFF).contains(first) {
                        guard at + 2 < bytes.count, bytes[at + 1] == UInt8(ascii: "\\"),
                            bytes[at + 2] == UInt8(ascii: "u"), let second = hex4(at + 3),
                            (0xDC00...0xDFFF).contains(second)
                        else { return nil }
                        at += 6
                        scalars.append(0x10000 + ((first - 0xD800) << 10) + (second - 0xDC00))
                    } else if (0xDC00...0xDFFF).contains(first) {
                        return nil
                    } else {
                        scalars.append(first)
                    }
                default:
                    return nil
                }
                at += 1
                runStart = at
            default:
                at += 1
            }
        }
        return nil
    }

    private func hex4(_ from: Int) -> UInt32? {
        guard from + 4 <= bytes.count else { return nil }
        var result: UInt32 = 0
        for byte in bytes[from..<(from + 4)] {
            let digit: UInt32
            switch byte {
            case UInt8(ascii: "0")...UInt8(ascii: "9"): digit = UInt32(byte - UInt8(ascii: "0"))
            case UInt8(ascii: "a")...UInt8(ascii: "f"):
                digit = UInt32(byte - UInt8(ascii: "a")) + 10
            case UInt8(ascii: "A")...UInt8(ascii: "F"):
                digit = UInt32(byte - UInt8(ascii: "A")) + 10
            default: return nil
            }
            result = result << 4 | digit
        }
        return result
    }

    /// `-? (0 | [1-9][0-9]*) (. [0-9]+)? ([eE] [+-]? [0-9]+)?`
    private mutating func number() -> Bool {
        func digits() -> Int {
            let start = at
            while at < bytes.count, (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(bytes[at]) {
                at += 1
            }
            return at - start
        }
        if at < bytes.count, bytes[at] == UInt8(ascii: "-") { at += 1 }
        guard at < bytes.count else { return false }
        if bytes[at] == UInt8(ascii: "0") {
            at += 1
        } else {
            guard digits() > 0 else { return false }
        }
        if at < bytes.count, bytes[at] == UInt8(ascii: ".") {
            at += 1
            guard digits() > 0 else { return false }
        }
        if at < bytes.count, bytes[at] == UInt8(ascii: "e") || bytes[at] == UInt8(ascii: "E") {
            at += 1
            if at < bytes.count, bytes[at] == UInt8(ascii: "+") || bytes[at] == UInt8(ascii: "-") {
                at += 1
            }
            guard digits() > 0 else { return false }
        }
        return true
    }
}
