import Foundation

// The MCP servers of the Mac and their ways into a run. Two calls:
// `mcpServers` lists the servers the daemon found, one row per server and source, with the way
// the settings give it; `setMcpServerWay` writes `mcp.servers.<name>.way` at the Global level or
// for one project. A row says whether the server has a secret, never what it is.

/// Where the daemon found an MCP server: the project's file, or the id of an entry of
/// `McpSourceAllowed.files`. The daemon names each source (`McpSourceInfo`); a program that shows
/// it needs no list of its own.
public struct McpServerSource: RawRepresentable, Codable, Sendable, Hashable {
    public let rawValue: String

    public init(rawValue: String) { self.rawValue = rawValue }

    /// The project's `.mcp.json`.
    public static let project = McpServerSource(rawValue: "project")

    /// The project, or the source of a file of `McpSourceAllowed`. Both ends speak the same
    /// protocol number, so a reply holds no other.
    public var isValid: Bool {
        self == .project || McpSourceAllowed.files.contains { $0.source == self }
    }
}

/// One file of this Mac that may list a person's MCP servers.
public struct McpSourceFile: Sendable, Equatable {
    public enum Form: Sendable, Equatable {
        case json, toml
    }

    public let source: McpServerSource
    /// `~/` and a path below the home folder.
    public let path: String
    /// The key or the table that holds the servers by name.
    public let key: String
    public let form: Form
    /// The most bytes read. Nil for the bound of a project file.
    public let maxBytes: Int?
    /// What the file is called in a note, after the agent's name.
    public let noun: String
}

/// The files an agent definition may name in `mcp.onMac`. The daemon reads no
/// other file for them: a definition a person writes cannot widen the list. The order is the order
/// in which the sources are shown.
public enum McpSourceAllowed {
    public static let files: [McpSourceFile] = [
        McpSourceFile(
            source: McpServerSource(rawValue: "claude-user"), path: "~/.claude.json",
            key: "mcpServers", form: .json, maxBytes: 16 << 20, noun: "user configuration"),
        McpSourceFile(
            source: McpServerSource(rawValue: "codex-user"), path: "~/.codex/config.toml",
            key: "mcp_servers", form: .toml, maxBytes: nil, noun: "configuration"),
    ]

    public static func file(path: String, key: String) -> McpSourceFile? {
        files.first { $0.path == path && $0.key == key }
    }
}

/// What the daemon says of one source of a list (protocol 60).
public struct McpSourceInfo: Codable, Sendable, Equatable {
    public var source: McpServerSource
    /// The heading of the app: "<agent> on this Mac".
    public var title: String
    /// The column of the command line: "<agent> (Mac)".
    public var shortTitle: String
    /// How a note about the whole file begins: "The <agent> configuration".
    public var subject: String

    public init(source: McpServerSource, title: String, shortTitle: String, subject: String) {
        self.source = source
        self.title = title
        self.shortTitle = shortTitle
        self.subject = subject
    }

    /// The source of `file`, for the agent the daemon calls `name`.
    public init(file: McpSourceFile, agentName name: String) {
        self.init(
            source: file.source, title: "\(name) on this Mac", shortTitle: "\(name) (Mac)",
            subject: "The \(name) \(file.noun)")
    }

    var isValid: Bool {
        source.isValid
            && [title, shortTitle, subject].allSatisfy {
                !$0.isEmpty && $0.utf8.count <= McpLimits.maxSourceTextBytes
            }
    }
}

/// How the agent talks to an MCP server.
public enum McpTransport: String, Codable, Sendable, Equatable, CaseIterable {
    case stdio, http, sse
}

/// The way of one MCP server into a run (`mcp.servers.<name>.way`).
public enum McpWay: String, Codable, Sendable, Equatable, CaseIterable {
    /// The server stays on the Mac. The default.
    case off
    /// The server's entry goes into the VM and runs there.
    case copy
    /// The VM connects to the server, through the gateway.
    case connect
}

/// The bounds of the MCP calls.
public enum McpLimits {
    /// The most sources of one reply: the files of `McpSourceAllowed` and the project's.
    public static let maxSources = McpSourceAllowed.files.count + 1
    public static let maxSourceTextBytes = 128
    /// The longest name of an agent, in characters (Unicode scalars, as JSON Schema counts).
    public static let maxAgentNameCharacters = 64
    /// The longest name in bytes: the longest text of `McpSourceInfo`, the subject, adds
    /// "The " and " user configuration" to it.
    public static let maxAgentNameBytes =
        maxSourceTextBytes - "The  user configuration".utf8.count
    /// The most rows of one `mcpServers` reply: the most servers of each of the three sources.
    public static let maxRows = ProjectSettingLimits.maxMcpServers * maxSources
    /// The most hosts of one row. The same bound as the count of servers, as
    /// the configuration's `mcp.servers.<name>.hosts`.
    public static let maxHosts = ProjectSettingLimits.maxMcpServers

    /// The most notes of one reply, and the most bytes of one. One note per
    /// row and file, of a plain sentence.
    public static let maxNotes = maxRows + 8
    public static let maxNoteBytes = 512

    static let notValid = AviaryError(.invalidState, message: "The MCP request is not valid.")

    static func checkProjectRoot(_ root: String?) throws(AviaryError) {
        guard let root else { return }
        do { try CustomImageLimits.checkProjectRoot(root) } catch { throw notValid }
    }
}

/// One MCP server of `mcpServers`.
public struct McpServerRow: Codable, Sendable, Equatable, Identifiable {
    /// The server's name, as C46 allows it.
    public var name: String
    public var source: McpServerSource
    /// Nil when the entry names a transport this build does not know.
    public var transport: McpTransport?
    /// The way the settings give the server. Nil when the reply names a way this build does
    /// not know, so an older app shows the server without a way rather than failing.
    public var way: McpWay?
    /// The hosts the server reaches, host patterns of the schema.
    public var hosts: [String]
    /// True when the server's entry holds a secret (an environment value or a header). Only
    /// this flag crosses the connection, never the value.
    public var hasSecret: Bool
    /// The policy that closes the way; nil when the person may choose it.
    public var policyId: String?
    /// Nil also when several documents close it: `policyId` then names each with its version.
    public var policyVersion: Int?

    public var id: String { "\(source.rawValue)/\(name)" }

    public init(
        name: String, source: McpServerSource, transport: McpTransport?, way: McpWay?,
        hosts: [String] = [], hasSecret: Bool = false
    ) {
        self.name = name
        self.source = source
        self.transport = transport
        self.way = way
        self.hosts = hosts
        self.hasSecret = hasSecret
    }

    private enum CodingKeys: String, CodingKey {
        case name, source, transport, way, hosts, hasSecret, policyId, policyVersion
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        source = try c.decode(McpServerSource.self, forKey: .source)
        transport = try c.decodeIfPresent(String.self, forKey: .transport)
            .flatMap(McpTransport.init(rawValue:))
        way = try c.decodeIfPresent(String.self, forKey: .way).flatMap(McpWay.init(rawValue:))
        hosts = try c.decodeIfPresent([String].self, forKey: .hosts) ?? []
        hasSecret = try c.decodeIfPresent(Bool.self, forKey: .hasSecret) ?? false
        policyId = try c.decodeIfPresent(String.self, forKey: .policyId)
        policyVersion = try c.decodeIfPresent(Int.self, forKey: .policyVersion)
        guard source.isValid, ProjectSettingLimits.isMcpServerName(name),
            hosts.count <= McpLimits.maxHosts,
            hosts.allSatisfy(ProjectSettingLimits.isHostPatternForm)
        else {
            throw DecodingError.dataCorruptedError(
                forKey: .name, in: c, debugDescription: "The MCP server row is not valid.")
        }
    }
}

/// `mcpServers(McpServersRequest) -> McpServersReply`.
public struct McpServersRequest: Codable, Sendable, Equatable {
    /// The project whose `.mcp.json` and overrides count. Nil for the Global settings only.
    public var projectRoot: String?

    public init(projectRoot: String? = nil) {
        self.projectRoot = projectRoot
    }

    public func validate() throws(AviaryError) {
        try McpLimits.checkProjectRoot(projectRoot)
    }
}

/// The reply of `mcpServers`.
public struct McpServersReply: Codable, Sendable, Equatable {
    public var servers: [McpServerRow]
    /// Protocol 34: one plain note per file or server that was left out, in the daemon's own
    /// words. A note names a server only when its name is a safe id and never quotes a value.
    public var notes: [String]
    /// Protocol 60: the sources the daemon looks at, in the order they are shown.
    public var sources: [McpSourceInfo]

    public init(servers: [McpServerRow], notes: [String] = [], sources: [McpSourceInfo] = []) {
        self.servers = servers
        self.notes = notes
        self.sources = sources
    }

    private enum CodingKeys: String, CodingKey { case servers, notes, sources }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        servers = try c.decodeIfPresent([McpServerRow].self, forKey: .servers) ?? []
        notes = try c.decodeIfPresent([String].self, forKey: .notes) ?? []
        sources = try c.decodeIfPresent([McpSourceInfo].self, forKey: .sources) ?? []
        guard sources.count <= McpLimits.maxSources, sources.allSatisfy(\.isValid) else {
            throw DecodingError.dataCorruptedError(
                forKey: .sources, in: c, debugDescription: "The MCP sources are not valid.")
        }
        guard servers.count <= McpLimits.maxRows, notes.count <= McpLimits.maxNotes,
            notes.allSatisfy({ $0.utf8.count <= McpLimits.maxNoteBytes })
        else {
            throw DecodingError.dataCorruptedError(
                forKey: .servers, in: c, debugDescription: "Too many MCP server rows.")
        }
    }
}

/// `setMcpServerWay(SetMcpServerWayRequest) -> McpServerWayDone`.
public struct SetMcpServerWayRequest: Codable, Sendable, Equatable {
    public var name: String
    /// A way this build knows; a request never carries an unknown one.
    public var way: McpWay
    /// The project whose override is written. Nil writes the Global setting.
    public var projectRoot: String?

    public init(name: String, way: McpWay, projectRoot: String? = nil) {
        self.name = name
        self.way = way
        self.projectRoot = projectRoot
    }

    public func validate() throws(AviaryError) {
        guard ProjectSettingLimits.isMcpServerName(name) else { throw McpLimits.notValid }
        try McpLimits.checkProjectRoot(projectRoot)
    }
}

/// The reply of `setMcpServerWay`.
public struct McpServerWayDone: Codable, Sendable, Equatable {
    public init() {}
}
