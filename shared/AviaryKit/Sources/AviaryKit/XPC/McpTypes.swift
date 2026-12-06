import Foundation

// The MCP servers of the Mac and their ways into a run (amendment C71, protocol 33). Two calls:
// `mcpServers` lists the servers the daemon found, one row per server and source, with the way
// the settings give it; `setMcpServerWay` writes `mcp.servers.<name>.way` at the Global level or
// for one project. A row says whether the server has a secret, never what it is.

/// Where the daemon found an MCP server.
public enum McpServerSource: String, Codable, Sendable, Equatable, CaseIterable {
    /// The project's `.mcp.json` (amendment C46).
    case project
    /// The `mcpServers` part of the person's Claude Code user configuration.
    case claudeUser = "claude-user"
    /// The `mcp_servers` tables of the person's Codex configuration.
    case codexUser = "codex-user"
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
    /// The most rows of one `mcpServers` reply: the most servers of each of the three sources.
    public static let maxRows = ProjectSettingLimits.maxMcpServers * McpServerSource.allCases.count
    /// The most hosts of one row. Spec is silent: the same bound as the count of servers, as
    /// the configuration's `mcp.servers.<name>.hosts`.
    public static let maxHosts = ProjectSettingLimits.maxMcpServers

    /// The most notes of one reply, and the most bytes of one. Spec is silent: one note per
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
        case name, source, transport, way, hosts, hasSecret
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
        guard ProjectSettingLimits.isMcpServerName(name), hosts.count <= McpLimits.maxHosts,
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

    public init(servers: [McpServerRow], notes: [String] = []) {
        self.servers = servers
        self.notes = notes
    }

    private enum CodingKeys: String, CodingKey { case servers, notes }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        servers = try c.decodeIfPresent([McpServerRow].self, forKey: .servers) ?? []
        notes = try c.decodeIfPresent([String].self, forKey: .notes) ?? []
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
