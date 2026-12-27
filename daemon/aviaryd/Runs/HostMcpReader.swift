import AviaryConfig
import AviaryImages
import AviaryKit
import Foundation

// The MCP servers of the Mac. The daemon reads the project's `.mcp.json`
// and the person's files that the agent definitions name in `mcp.onMac`, each of them an entry of
// `McpSourceAllowed.files`. Each file is untrusted: it is read once, without
// following a link, up to `maxFileBytes`, and parsed strictly. Only the server entries are kept;
// nothing else of a file is kept, logged or shown.
//
// An environment value and a header value are held as `McpSecretValue`, which prints as
// `<secret>`. Every description of an entry shows only names: the server's name, its transport,
// its command's name, its host and port, and the names of its environment keys and headers.
//
// The paths are parameters: the daemon passes the person's files, the tests pass fixtures.

/// A value of an MCP entry that may be a secret: an environment value or a header value. Every
/// textual form shows `<secret>`. `reveal()` is only for the file sent to the VM (the environment
/// of a copied stdio server, which the person allowed) and for a gateway credential.
public struct McpSecretValue: Sendable, CustomStringConvertible, CustomDebugStringConvertible,
    CustomReflectable
{
    private let text: String

    init(_ text: String) { self.text = text }

    public var description: String { "<secret>" }
    public var debugDescription: String { "<secret>" }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

    /// The value. Never for a list, a log line or an error text.
    public func reveal() -> String { text }
}

/// One MCP server entry of a file on the Mac.
public struct HostMcpEntry: Sendable, CustomStringConvertible, CustomReflectable {
    public var name: String
    public var source: McpServerSource
    public var transport: McpTransport
    /// The program of a stdio server.
    public var command: String?
    /// The arguments of a stdio server. Never shown: an argument may hold a token.
    public var args: [String]
    /// The environment of a stdio server, by key.
    public var env: [String: McpSecretValue]
    /// The URL of an http or sse server, as the file gives it.
    public var url: String?
    /// The URL's host, lower case, without brackets.
    public var host: String?
    /// The URL's port, or the scheme's default.
    public var port: Int?
    /// The URL's scheme, `http` or `https`.
    public var scheme: String?
    /// The headers of an http or sse server, by name.
    public var headers: [String: McpSecretValue]

    /// The last part of the command's path.
    public var commandName: String? {
        command.map { $0.split(separator: "/").last.map(String.init) ?? $0 }
    }
    public var envKeys: [String] { env.keys.sorted() }
    public var headerKeys: [String] { headers.keys.sorted() }
    public var hasSecret: Bool { !env.isEmpty || !headers.isEmpty }
    /// True when the URL's host is the Mac's own loopback.
    public var isLoopback: Bool { host.map(HostMcpReader.isLoopbackHost) ?? false }

    /// Names only.
    public var description: String {
        var parts = ["\(source.rawValue)/\(name)", transport.rawValue]
        if let commandName { parts.append("command \(commandName)") }
        if let host, let port { parts.append("host \(host):\(port)") }
        if !env.isEmpty { parts.append("env keys \(envKeys.joined(separator: ","))") }
        if !headers.isEmpty { parts.append("headers \(headerKeys.joined(separator: ","))") }
        return parts.joined(separator: " ")
    }

    /// Names only, so `dump` shows no value either.
    public var customMirror: Mirror {
        Mirror(
            self,
            children: [
                "name": name, "source": source, "transport": transport,
                "commandName": commandName as Any, "host": host as Any, "port": port as Any,
                "envKeys": envKeys, "headerKeys": headerKeys,
            ], displayStyle: .struct)
    }
}

/// An entry that was left out, with a reason in the daemon's own words. The name is given only
/// when it is a safe id.
public struct HostMcpSkip: Sendable, Equatable {
    public var source: McpServerSource
    public var name: String?
    public var reason: String
}

/// What reading the Mac's files gave.
public struct HostMcpRead: Sendable {
    public var entries: [HostMcpEntry] = []
    public var skipped: [HostMcpSkip] = []
    /// One plain note per file that could not be used. Never quotes the file's text.
    public var notes: [String] = []
}

public enum HostMcpReader {
    /// The most bytes of one file. Each file is read with the limits of the project's `.mcp.json`.
    public static let maxFileBytes = McpConfig.maxProjectFileBytes
    /// The most servers taken from one file, as the names of `mcp.servers`.
    public static let maxServersPerFile = McpChecks.maxCount
    /// The bounds of one entry. Far above what an MCP entry needs.
    public static let maxTextBytes = 4096
    public static let maxArgs = 64
    public static let maxEnv = 64
    public static let maxHeaders = 32

    /// The hosts that name the Mac's own loopback.
    public static func isLoopbackHost(_ host: String) -> Bool {
        ["127.0.0.1", "localhost", "::1"].contains(host.lowercased())
    }

    /// One file of the Mac to read: an entry of `McpSourceAllowed.files`, where it is, and the
    /// words a note calls it by.
    public struct Source: Sendable, Equatable {
        public let file: McpSourceFile
        public let path: String
        public let subject: String

        public init(file: McpSourceFile, path: String, subject: String) {
            self.file = file
            self.path = path
            self.subject = subject
        }
    }

    /// The files the definitions name, below `home`, in the order of `McpSourceAllowed.files`.
    /// A file that two definitions name is read once, under the first one's name.
    public static func sources(of definitions: [AgentDefinition], home: String) -> [Source] {
        McpSourceAllowed.files.compactMap { file in
            guard let agent = definitions.first(where: { $0.mcpOnMac == file }) else { return nil }
            return Source(
                file: file, path: home + String(file.path.dropFirst()),
                subject: McpSourceInfo(file: file, agentName: agent.name).subject)
        }
    }

    /// Reads the files that are given, and the project's `.mcp.json` when there is a root.
    public static func read(_ sources: [Source], projectRoot: String? = nil) -> HostMcpRead {
        var out = HostMcpRead()
        if let root = projectRoot {
            let path = (root as NSString).appendingPathComponent(McpConfig.projectFileName)
            readJSON(
                path: path, limit: maxFileBytes, key: "mcpServers", source: .project,
                label: "The project's .mcp.json", into: &out)
        }
        for source in sources {
            let id = source.file.source
            let limit = source.file.maxBytes ?? maxFileBytes
            switch source.file.form {
            case .json:
                readJSON(
                    path: source.path, limit: limit, key: source.file.key, source: id,
                    label: source.subject, into: &out)
            case .toml:
                switch readFile(path: source.path, limit: limit) {
                case .missing: break
                case .unusable(let reason): out.notes.append("\(source.subject) \(reason).")
                case .bytes(let bytes):
                    if let servers = CodexMcpToml.parse(bytes) {
                        for server in servers { take(server, source: id, into: &out) }
                    } else {
                        out.notes.append(
                            "\(source.subject) is not valid TOML of the form this version "
                                + "reads, so its MCP servers are left out.")
                    }
                }
            }
        }
        out.entries.sort { ($0.source.rawValue, $0.name) < ($1.source.rawValue, $1.name) }
        return out
    }

    // MARK: Files

    enum FileRead {
        case missing
        case unusable(String)
        case bytes([UInt8])
    }

    /// Reads `path` without following a link at its last part, without blocking, and only when
    /// it is a regular file of at most `limit` bytes.
    static func readFile(path: String, limit: Int) -> FileRead {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            switch errno {
            case ENOENT, ENOTDIR: return .missing
            case ELOOP: return .unusable("is a link, which is not followed")
            default: return .unusable("could not be read")
            }
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { return .unusable("could not be read") }
        guard info.st_mode & S_IFMT == S_IFREG else { return .unusable("is not a plain file") }
        let tooLarge = "is larger than \(limit) bytes, so its MCP servers are left out"
        guard info.st_size <= off_t(limit) else { return .unusable(tooLarge) }
        // One byte past the bound, so a file that grew since `fstat` is caught too.
        var bytes = [UInt8](repeating: 0, count: limit + 1)
        var count = 0
        while count < bytes.count {
            let got = bytes.withUnsafeMutableBytes { buffer in
                Darwin.read(fd, buffer.baseAddress! + count, buffer.count - count)
            }
            if got < 0 {
                if errno == EINTR { continue }
                return .unusable("could not be read")
            }
            if got == 0 { break }
            count += got
        }
        guard count <= limit else { return .unusable(tooLarge) }
        bytes.removeSubrange(count...)
        return .bytes(bytes)
    }

    private static func readJSON(
        path: String, limit: Int, key: String, source: McpServerSource, label: String,
        into out: inout HostMcpRead
    ) {
        switch readFile(path: path, limit: limit) {
        case .missing: return
        case .unusable(let reason): out.notes.append("\(label) \(reason).")
        case .bytes(let bytes):
            guard let servers = McpConfig.parseServers(bytes) else {
                out.notes.append(
                    "\(label) is not valid (it must be one JSON object with an object "
                        + "mcpServers), so its MCP servers are left out.")
                return
            }
            if countUnsafeNames(bytes, key: key) > 0 {
                out.skipped.append(
                    HostMcpSkip(
                        source: source, name: nil,
                        reason: "An MCP server whose name is not a safe id is left out."))
            }
            for (name, server) in servers.sorted(by: { $0.key < $1.key }) {
                take(RawServer(name: name, fields: jsonFields(server)), source: source, into: &out)
            }
        }
    }

    /// The count of `mcpServers` members whose name `parseServers` dropped.
    private static func countUnsafeNames(_ bytes: [UInt8], key: String) -> Int {
        guard
            let top = try? JSONSerialization.jsonObject(with: Data(bytes)) as? [String: Any],
            let servers = top[key] as? [String: Any]
        else { return 0 }
        return servers.keys.filter { !McpChecks.isValidName($0) }.count
    }

    // MARK: Entries

    /// One entry's fields, in a form both parsers give.
    struct RawServer {
        var name: String
        /// Nil when the entry is not an object or not readable.
        var fields: [String: RawValue]?
        /// A reason of the parser's own, when it could not read the entry.
        var problem: String?
    }

    enum RawValue {
        case string(String)
        case strings([String])
        case table([String: String])
        case other
    }

    private static func jsonFields(_ server: McpConfig.Server) -> [String: RawValue]? {
        guard server.isObject,
            let object = try? JSONSerialization.jsonObject(with: Data(server.bytes))
                as? [String: Any]
        else { return nil }
        var fields: [String: RawValue] = [:]
        for (key, value) in object {
            switch value {
            case let text as String where !(value is NSNumber):
                fields[key] = .string(text)
            case let list as [Any]:
                let texts = list.compactMap { $0 as? String }
                fields[key] = texts.count == list.count ? .strings(texts) : .other
            case let map as [String: Any]:
                var table: [String: String] = [:]
                var ok = true
                for (k, v) in map {
                    guard let text = v as? String else {
                        ok = false
                        break
                    }
                    table[k] = text
                }
                fields[key] = ok ? .table(table) : .other
            default:
                fields[key] = .other
            }
        }
        return fields
    }

    static func take(_ raw: RawServer, source: McpServerSource, into out: inout HostMcpRead) {
        let more = "More than \(maxServersPerFile) MCP servers are defined; the rest are left out."
        let taken =
            out.entries.count(where: { $0.source == source })
            + out.skipped.count(where: { $0.source == source && $0.reason != more })
        guard taken < maxServersPerFile else {
            if !out.skipped.contains(where: { $0.source == source && $0.reason == more }) {
                out.skipped.append(HostMcpSkip(source: source, name: nil, reason: more))
            }
            return
        }
        guard McpChecks.isValidName(raw.name) else {
            out.skipped.append(
                HostMcpSkip(
                    source: source, name: nil,
                    reason: "An MCP server whose name is not a safe id is left out."))
            return
        }
        switch entry(raw, source: source) {
        case .success(let entry): out.entries.append(entry)
        case .failure(let refusal):
            out.skipped.append(HostMcpSkip(source: source, name: raw.name, reason: refusal.text))
        }
    }

    struct Refusal: Error {
        var text: String
    }

    /// The entry of `raw`, or the reason it is left out. A reason never quotes a value.
    static func entry(_ raw: RawServer, source: McpServerSource) -> Result<HostMcpEntry, Refusal> {
        func no(_ why: String) -> Result<HostMcpEntry, Refusal> { .failure(Refusal(text: why)) }
        if let problem = raw.problem { return no(problem) }
        guard let fields = raw.fields else { return no("The entry is not an object.") }
        func text(_ key: String) -> String?? {
            switch fields[key] {
            case nil: return .some(nil)
            case .string(let value): return .some(value)
            default: return .none
            }
        }
        guard let typeText = text("type"), let command = text("command"), let url = text("url")
        else { return no("A field of the entry has the wrong form.") }
        // Claude Code's `type` is `stdio`, `http` or `sse`; an entry without a
        // type is stdio when it has a command and http when it has only a URL (Codex has no
        // type field).
        let transport: McpTransport
        switch typeText {
        case .some(let value):
            guard let known = McpTransport(rawValue: value) else {
                return no("The entry's transport is not stdio, http or sse.")
            }
            transport = known
        case nil:
            if command != nil {
                transport = .stdio
            } else if url != nil {
                transport = .http
            } else {
                return no("The entry has neither a command nor a URL.")
            }
        }
        var made = HostMcpEntry(
            name: raw.name, source: source, transport: transport, command: nil, args: [],
            env: [:], url: nil, host: nil, port: nil, scheme: nil, headers: [:])
        if transport == .stdio {
            guard let command, isPlainText(command), !command.isEmpty else {
                return no("The entry's command is missing, too long or not plain text.")
            }
            made.command = command
            switch fields["args"] {
            case nil: break
            case .strings(let args):
                guard args.count <= maxArgs, args.allSatisfy(isPlainText) else {
                    return no("The entry's arguments are over the bounds or not plain text.")
                }
                made.args = args
            default: return no("The entry's arguments are not a list of strings.")
            }
            switch secrets(fields["env"], max: maxEnv, key: isEnvKey) {
            case .success(let env): made.env = env
            case .failure(let refusal): return no("Its environment: " + refusal.text)
            }
            guard url == nil, fields["headers"] == nil, fields["http_headers"] == nil else {
                return no("A stdio entry has a URL or headers.")
            }
        } else {
            guard let url else { return no("The entry has no URL.") }
            guard let parts = checkURL(url) else {
                return no("The entry's URL is not a plain http or https URL with a host.")
            }
            made.url = url
            made.scheme = parts.scheme
            made.host = parts.host
            made.port = parts.port
            // Claude Code names them `headers`, Codex `http_headers`.
            let headerField = fields["headers"] ?? fields["http_headers"]
            switch secrets(headerField, max: maxHeaders, key: isHeaderName) {
            case .success(let headers): made.headers = headers
            case .failure(let refusal): return no("Its headers: " + refusal.text)
            }
            guard command == nil, fields["env"] == nil else {
                return no("A URL entry has a command or an environment.")
            }
        }
        return .success(made)
    }

    private static func secrets(
        _ field: RawValue?, max: Int, key: (String) -> Bool
    ) -> Result<[String: McpSecretValue], Refusal> {
        switch field {
        case nil: return .success([:])
        case .table(let table):
            guard table.count <= max else {
                return .failure(Refusal(text: "more than \(max) entries."))
            }
            var out: [String: McpSecretValue] = [:]
            for (name, value) in table {
                guard key(name) else {
                    return .failure(Refusal(text: "a name is not a plain name."))
                }
                guard value.utf8.count <= maxTextBytes,
                    !value.unicodeScalars.contains(where: {
                        $0.value < 0x20 || $0.value == 0x7F
                    })
                else { return .failure(Refusal(text: "a value is too long or not plain text.")) }
                out[name] = McpSecretValue(value)
            }
            return .success(out)
        default:
            return .failure(Refusal(text: "not a table of strings."))
        }
    }

    static func isPlainText(_ text: String) -> Bool {
        text.utf8.count <= maxTextBytes
            && !text.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
    }

    static func isEnvKey(_ key: String) -> Bool {
        guard let first = key.utf8.first, key.utf8.count <= 128 else { return false }
        func letter(_ b: UInt8) -> Bool {
            (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A) || b == UInt8(ascii: "_")
        }
        return letter(first) && key.utf8.allSatisfy { letter($0) || ($0 >= 0x30 && $0 <= 0x39) }
    }

    /// An HTTP token (RFC 9110), at most 128 bytes.
    static func isHeaderName(_ name: String) -> Bool {
        let extra = Array("!#$%&'*+-.^_`|~".utf8)
        return !name.isEmpty && name.utf8.count <= 128
            && name.utf8.allSatisfy { b in
                (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A)
                    || extra.contains(b)
            }
    }

    /// The scheme, host and port of an http or https URL with a host and no user part, or nil.
    /// A host that is not loopback must be a host name of the schema's form.
    static func checkURL(_ text: String) -> (scheme: String, host: String, port: Int)? {
        guard isPlainText(text), !text.contains(" "), let parts = URLComponents(string: text),
            let scheme = parts.scheme?.lowercased(), scheme == "http" || scheme == "https",
            parts.user == nil, parts.password == nil, var host = parts.host?.lowercased(),
            !host.isEmpty
        else { return nil }
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        let port = parts.port ?? (scheme == "https" ? 443 : 80)
        guard (1...65535).contains(port) else { return nil }
        guard isLoopbackHost(host) || ProjectSettingLimits.isHostPatternForm(host),
            !host.contains("*")
        else { return nil }
        return (scheme, host, port)
    }
}

/// A reader of the `mcp_servers` tables of Codex's `config.toml`. The form is
/// assumed, not checked against a real file: `[mcp_servers.<name>]` with `command`,
/// `args`, `env` (an inline table or a `[mcp_servers.<name>.env]` table), or `url` with
/// `http_headers`. Only one-line values are read inside those tables: a basic or literal string,
/// an array of strings, an inline table of strings. The rest of the file is only scanned for
/// table headers, with strings, comments, multi-line strings and arrays over several lines
/// followed so that no line inside a value is taken for a header.
enum CodexMcpToml {
    typealias RawServer = HostMcpReader.RawServer
    typealias RawValue = HostMcpReader.RawValue

    /// The servers in file order, or nil when the file is not of the form read.
    static func parse(_ bytes: [UInt8]) -> [RawServer]? {
        guard let text = String(validating: bytes, as: UTF8.self) else { return nil }
        var order: [String] = []
        var servers: [String: RawServer] = [:]
        var table: [String] = []
        var multiline: String?
        var depth = 0
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
            var line = Substring(rawLine)
            if line.hasSuffix("\r") { line = line.dropLast() }
            if let delimiter = multiline {
                if line.contains(delimiter) { multiline = nil }
                continue
            }
            if depth > 0 {
                guard let delta = scan(line) else { return nil }
                depth += delta.depth
                if depth < 0 { return nil }
                if let open = delta.openString { multiline = open }
                continue
            }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            if trimmed.hasPrefix("[") {
                guard let header = tableHeader(trimmed) else { return nil }
                table = header
                if header.count >= 2, header[0] == "mcp_servers", servers[header[1]] == nil {
                    servers[header[1]] = RawServer(name: header[1], fields: [:])
                    order.append(header[1])
                }
                continue
            }
            guard let (key, valueText) = keyValue(trimmed) else { return nil }
            let inServer = table.count >= 2 && table[0] == "mcp_servers"
            if !inServer {
                guard let delta = scan(Substring(valueText)) else { return nil }
                depth += delta.depth
                if depth < 0 { return nil }
                if let open = delta.openString { multiline = open }
                continue
            }
            let name = table[1]
            guard var server = servers[name], server.problem == nil else { continue }
            let value = parseValue(valueText)
            if table.count == 2 {
                if server.fields?[key] != nil {
                    server.problem = "A key of the entry appears twice."
                } else if let value {
                    server.fields?[key] = value
                } else {
                    server.problem = "A value of the entry has a form this version does not read."
                    // Follow a value over several lines so its lines are not misread.
                    if let delta = scan(Substring(valueText)) {
                        depth += max(delta.depth, 0)
                        if let open = delta.openString { multiline = open }
                    } else {
                        return nil
                    }
                }
            } else if table.count == 3, ["env", "http_headers"].contains(table[2]) {
                guard case .string(let text) = value else {
                    server.problem = "A value of the entry has a form this version does not read."
                    servers[name] = server
                    continue
                }
                var sub: [String: String] = [:]
                switch server.fields?[table[2]] {
                case nil: break
                case .table(let have): sub = have
                default:
                    server.problem = "A key of the entry appears twice."
                    servers[name] = server
                    continue
                }
                if sub[key] != nil {
                    server.problem = "A key of the entry appears twice."
                } else {
                    sub[key] = text
                    server.fields?[table[2]] = .table(sub)
                }
            } else {
                server.problem = "The entry has a table this version does not read."
            }
            servers[name] = server
        }
        guard multiline == nil, depth == 0 else { return nil }
        return order.compactMap { servers[$0] }
    }

    /// The keys of a `[a.b."c"]` header, or nil. An array of tables `[[...]]` gives `["[["]`.
    static func tableHeader(_ line: String) -> [String]? {
        if line.hasPrefix("[[") { return ["[["] }
        var scalars = Array(line.unicodeScalars.dropFirst())
        guard let close = scalars.lastIndex(of: "]") else { return nil }
        let rest = String(String.UnicodeScalarView(scalars[(close + 1)...]))
            .trimmingCharacters(in: .whitespaces)
        guard rest.isEmpty || rest.hasPrefix("#") else { return nil }
        scalars = Array(scalars[..<close])
        var keys: [String] = []
        var i = 0
        while true {
            while i < scalars.count, scalars[i] == " " || scalars[i] == "\t" { i += 1 }
            guard i < scalars.count else { return nil }
            if scalars[i] == "\"" || scalars[i] == "'" {
                guard let (key, next) = quoted(scalars, from: i) else { return nil }
                keys.append(key)
                i = next
            } else {
                let start = i
                while i < scalars.count, isBare(scalars[i]) { i += 1 }
                guard i > start else { return nil }
                keys.append(String(String.UnicodeScalarView(scalars[start..<i])))
            }
            while i < scalars.count, scalars[i] == " " || scalars[i] == "\t" { i += 1 }
            if i == scalars.count { return keys }
            guard scalars[i] == "." else { return nil }
            i += 1
        }
    }

    private static func isBare(_ s: Unicode.Scalar) -> Bool {
        (s >= "a" && s <= "z") || (s >= "A" && s <= "Z") || (s >= "0" && s <= "9") || s == "-"
            || s == "_"
    }

    /// `key = rest`, the key bare or quoted, not dotted.
    static func keyValue(_ line: String) -> (String, String)? {
        let scalars = Array(line.unicodeScalars)
        var i = 0
        let key: String
        if scalars.first == "\"" || scalars.first == "'" {
            guard let (k, next) = quoted(scalars, from: 0) else { return nil }
            key = k
            i = next
        } else {
            while i < scalars.count, isBare(scalars[i]) || scalars[i] == "." { i += 1 }
            guard i > 0 else { return nil }
            key = String(String.UnicodeScalarView(scalars[..<i]))
        }
        while i < scalars.count, scalars[i] == " " || scalars[i] == "\t" { i += 1 }
        guard i < scalars.count, scalars[i] == "=" else { return nil }
        let rest = String(String.UnicodeScalarView(scalars[(i + 1)...]))
        return (key, rest.trimmingCharacters(in: .whitespaces))
    }

    /// A basic or literal string at `from`, unescaped, and the index after it. Multi-line
    /// strings are not read here.
    static func quoted(_ s: [Unicode.Scalar], from: Int) -> (String, Int)? {
        let quote = s[from]
        var out = String.UnicodeScalarView()
        var i = from + 1
        while i < s.count {
            let c = s[i]
            if c == quote { return (String(out), i + 1) }
            if c.value < 0x20 && c != "\t" { return nil }
            if quote == "\"", c == "\\" {
                i += 1
                guard i < s.count else { return nil }
                switch s[i] {
                case "\"": out.append("\"")
                case "\\": out.append("\\")
                case "n": out.append("\n")
                case "t": out.append("\t")
                case "r": out.append("\r")
                case "u", "U":
                    let width = s[i] == "u" ? 4 : 8
                    guard i + width < s.count,
                        let code = UInt32(
                            String(String.UnicodeScalarView(s[(i + 1)...(i + width)])), radix: 16),
                        let scalar = Unicode.Scalar(code)
                    else { return nil }
                    out.append(scalar)
                    i += width
                default: return nil
                }
                i += 1
                continue
            }
            out.append(c)
            i += 1
        }
        return nil
    }

    /// A one-line value: a string, an array of strings, an inline table of strings, or a
    /// number or boolean (`.other`). Nil for any other form.
    static func parseValue(_ text: String) -> RawValue? {
        let s = Array(text.unicodeScalars)
        guard let first = s.first else { return nil }
        func endsClean(_ at: Int) -> Bool {
            let rest = String(String.UnicodeScalarView(s[at...]))
                .trimmingCharacters(in: .whitespaces)
            return rest.isEmpty || rest.hasPrefix("#")
        }
        switch first {
        case "\"", "'":
            if s.count >= 3, s[1] == first, s[2] == first { return nil }
            guard let (value, next) = quoted(s, from: 0), endsClean(next) else { return nil }
            return .string(value)
        case "[":
            var items: [String] = []
            var i = 1
            while true {
                while i < s.count, s[i] == " " || s[i] == "\t" { i += 1 }
                guard i < s.count else { return nil }
                if s[i] == "]" { return endsClean(i + 1) ? .strings(items) : nil }
                guard s[i] == "\"" || s[i] == "'", let (item, next) = quoted(s, from: i) else {
                    return nil
                }
                items.append(item)
                i = next
                while i < s.count, s[i] == " " || s[i] == "\t" { i += 1 }
                guard i < s.count else { return nil }
                if s[i] == "," { i += 1 }
            }
        case "{":
            var table: [String: String] = [:]
            var i = 1
            while true {
                while i < s.count, s[i] == " " || s[i] == "\t" { i += 1 }
                guard i < s.count else { return nil }
                if s[i] == "}" { return endsClean(i + 1) ? .table(table) : nil }
                let key: String
                if s[i] == "\"" || s[i] == "'" {
                    guard let (k, next) = quoted(s, from: i) else { return nil }
                    key = k
                    i = next
                } else {
                    let start = i
                    while i < s.count, isBare(s[i]) { i += 1 }
                    guard i > start else { return nil }
                    key = String(String.UnicodeScalarView(s[start..<i]))
                }
                while i < s.count, s[i] == " " || s[i] == "\t" { i += 1 }
                guard i < s.count, s[i] == "=" else { return nil }
                i += 1
                while i < s.count, s[i] == " " || s[i] == "\t" { i += 1 }
                guard i < s.count, s[i] == "\"" || s[i] == "'",
                    let (value, next) = quoted(s, from: i), table[key] == nil
                else { return nil }
                table[key] = value
                i = next
                while i < s.count, s[i] == " " || s[i] == "\t" { i += 1 }
                guard i < s.count else { return nil }
                if s[i] == "," { i += 1 }
            }
        default:
            let word =
                text.split(separator: "#").first.map {
                    $0.trimmingCharacters(in: .whitespaces)
                } ?? ""
            let plain = word.unicodeScalars.allSatisfy {
                isBare($0) || $0 == "." || $0 == "+" || $0 == ":"
            }
            return !word.isEmpty && plain ? .other : nil
        }
    }

    /// Scans a value part for brackets and strings: the change of `[`/`{` nesting outside
    /// strings and comments, and the delimiter of a multi-line string left open. Nil when a
    /// one-line string is not closed.
    static func scan(_ text: Substring) -> (depth: Int, openString: String?)? {
        let s = Array(text.unicodeScalars)
        var depth = 0
        var i = 0
        while i < s.count {
            let c = s[i]
            if c == "#" { break }
            if c == "\"" || c == "'" {
                if i + 2 < s.count, s[i + 1] == c, s[i + 2] == c {
                    let delimiter = String(repeating: String(c), count: 3)
                    let rest = String(String.UnicodeScalarView(s[(i + 3)...]))
                    guard let range = rest.range(of: delimiter) else {
                        return (depth, delimiter)
                    }
                    let consumed = rest[..<range.upperBound].unicodeScalars.count
                    i += 3 + consumed
                    continue
                }
                guard let (_, next) = quoted(s, from: i) else { return nil }
                i = next
                continue
            }
            if c == "[" || c == "{" { depth += 1 }
            if c == "]" || c == "}" { depth -= 1 }
            i += 1
        }
        return (depth, nil)
    }
}
