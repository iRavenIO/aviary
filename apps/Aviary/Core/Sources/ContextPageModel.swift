import AviaryKit
import Foundation
import Observation

/// The two MCP calls of the Context page. Tests use a fake.
public protocol McpServersClient: Sendable {
    /// The servers the daemon found, with their ways, and its notes. Never a secret value.
    func mcpServers(_ request: McpServersRequest) async throws -> McpServersReply
    /// Writes `mcp.servers.<name>.way` at the Global level, or for one project.
    func setMcpServerWay(_ request: SetMcpServerWayRequest) async throws
}

/// One MCP server row of the Context page. It holds names only: the reply carries whether a
/// server has a secret, never the value, and this row keeps it so.
public struct McpServerLine: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let source: McpServerSource
    /// "stdio", "http", "sse", or "unknown" when this build does not know the transport.
    public let kindText: String
    /// Nil when the daemon named a way this build does not know.
    public let way: McpWay?
    /// "api.example.com, mcp.example.com", or nil with no host.
    public let hostsText: String?
    public let hasSecret: Bool
    /// The daemon's notes that name this server: a refusal, a reason it is left out, or what
    /// of it is visible to the agent.
    public let notes: [String]
    /// The names of what the agent can see of this server: environment keys, "arguments",
    /// "URL query". Names only, never a value.
    public let visibleToAgent: [String]
    /// The way, and who closed it, when a policy leaves nothing to choose.
    public var closed: ClosedKey? = nil

    /// "Has a secret. It is never shown." or nil.
    public var secretText: String? {
        hasSecret ? "Has a secret. It is never shown." : nil
    }

    /// "Visible to the agent: API_KEY, arguments" or nil.
    public var visibleText: String? {
        visibleToAgent.isEmpty
            ? nil : "Visible to the agent: " + visibleToAgent.joined(separator: ", ")
    }
}

/// The servers of one source, in the order of `ContextPageModel.sourceOrder`.
public struct McpSourceGroup: Identifiable, Equatable, Sendable {
    public var id: String { source.rawValue }
    public let source: McpServerSource
    /// The daemon's name of the source.
    public let title: String
    public let servers: [McpServerLine]
    /// The daemon's notes about this source as a whole, such as a file it could not read or a
    /// server it left out.
    public let notes: [String]
}

/// The MCP part of the Context page: the servers of each
/// source the daemon names (the files of this Mac that the agents use, and the project), each with its kind, its way, its
/// hosts, whether it has a secret, the daemon's notes on it and the names of what is visible to
/// the agent. The scope is Global or one project; changing a way writes it at that scope and
/// loads the list again. It holds no view code.
@MainActor @Observable
public final class ContextPageModel {
    /// The groups: the sources of the reply in its order, then the project, each present even
    /// with no server.
    public private(set) var groups: [McpSourceGroup] = []
    /// The notes that name no listed server and no source.
    public private(set) var generalNotes: [String] = []
    public private(set) var isLoading = false
    public private(set) var hasLoaded = false
    public private(set) var errorText: String? {
        didSet { AppLog.showed(errorText, on: "ContextPageModel") }
    }
    /// The server whose way is being saved (its row id).
    public private(set) var savingId: String?
    /// The project whose overrides are shown and written; nil for Global.
    public private(set) var projectRoot: String?

    @ObservationIgnored private let client: (any McpServersClient)?
    @ObservationIgnored private var generation = 0

    /// - Parameter client: the daemon's MCP calls; nil when the app has no daemon.
    public init(client: (any McpServersClient)?) {
        self.client = client
    }

    /// True when no source has a server.
    public var isEmpty: Bool { groups.allSatisfy(\.servers.isEmpty) }

    /// Loads the list for the current scope.
    public func refresh() async {
        guard let client else {
            errorText = "Aviary's background service is not connected."
            hasLoaded = true
            return
        }
        generation += 1
        let mine = generation
        isLoading = true
        defer { if mine == generation { isLoading = false } }
        do {
            let reply = try await client.mcpServers(McpServersRequest(projectRoot: projectRoot))
            guard mine == generation else { return }
            apply(reply)
            errorText = nil
        } catch {
            guard mine == generation else { return }
            groups = []
            generalNotes = []
            errorText = AppModel.describe(error)
        }
        hasLoaded = true
    }

    /// Shows and writes the overrides of `root`; nil for Global. Loads the list again.
    public func setProject(_ root: String?) async {
        guard root != projectRoot else { return }
        projectRoot = root
        await refresh()
    }

    /// Writes `way` for the server of `line` at the current scope, then loads the list again.
    /// A refusal shows the daemon's sentence.
    public func setWay(_ way: McpWay, for line: McpServerLine) async {
        guard let client, savingId == nil, line.way != way, line.closed == nil else { return }
        savingId = line.id
        defer { savingId = nil }
        do {
            try await client.setMcpServerWay(
                SetMcpServerWayRequest(name: line.name, way: way, projectRoot: projectRoot))
        } catch {
            errorText = AppModel.describe(error)
            return
        }
        await refresh()
    }

    // MARK: Building the rows

    private func apply(_ reply: McpServersReply) {
        var left = reply.notes
        var built: [McpSourceGroup] = []
        // Notes naming a listed server go to its row; the longest name first, so "git" does not
        // take a note about "github".
        let names = Set(reply.servers.map(\.name)).sorted { $0.count > $1.count }
        var byName: [String: [String]] = [:]
        left = left.filter { note in
            guard let name = names.first(where: { Self.mentions(note, name: $0) }) else {
                return true
            }
            byName[name, default: []].append(note)
            return false
        }
        var order = reply.sources.map(\.source) + [.project]
        for row in reply.servers where !order.contains(row.source) { order.append(row.source) }
        var bySource: [McpServerSource: [String]] = [:]
        left = left.filter { note in
            guard let source = Self.source(of: note, reply.sources) else { return true }
            bySource[source, default: []].append(Self.plain(note, reply.sources))
            return false
        }
        for source in order {
            let lines = reply.servers.filter { $0.source == source }.map { row in
                let notes = byName[row.name] ?? []
                var line = McpServerLine(
                    id: row.id, name: row.name, source: row.source,
                    kindText: row.transport?.rawValue ?? "unknown", way: row.way,
                    hostsText: row.hosts.isEmpty ? nil : row.hosts.joined(separator: ", "),
                    hasSecret: row.hasSecret,
                    notes: notes.map { Self.plain($0, reply.sources) },
                    visibleToAgent: Self.visible(in: notes))
                if let id = row.policyId {
                    line.closed = ClosedKey(
                        value: row.way.map(Self.title(of:)) ?? "Not known",
                        by: RunSettingsText.policyLine(
                            id: id, version: row.policyVersion, locked: true, isDefault: false,
                            limited: false) ?? ClosedKeys.unnamedPolicy)
                }
                return line
            }
            built.append(
                McpSourceGroup(
                    source: source, title: Self.title(of: source, reply.sources), servers: lines,
                    notes: bySource[source] ?? []))
        }
        groups = built
        generalNotes = left.map { Self.plain($0, reply.sources) }
    }

    /// True when `note` names the server `name` ("MCP server <name>" then a space, comma or
    /// full stop).
    nonisolated static func mentions(_ note: String, name: String) -> Bool {
        let key = "MCP server \(name)"
        var rest = note[...]
        while let range = rest.range(of: key) {
            let after = rest[range.upperBound...].first
            if after == nil || after == " " || after == "," || after == "." { return true }
            rest = rest[range.upperBound...]
        }
        return false
    }

    /// The source a note speaks of as a whole, by the daemon's words.
    nonisolated static func source(
        of note: String, _ sources: [McpSourceInfo]
    ) -> McpServerSource? {
        for info in sources
        where note.contains("of \(info.source.rawValue)") || note.hasPrefix(info.subject + " ") {
            return info.source
        }
        if note.contains("of \(McpServerSource.project.rawValue) ")
            || note.contains("of \(McpServerSource.project.rawValue).")
        {
            return .project
        }
        return nil
    }

    /// The names a server's notes mark as visible to the agent: the environment keys after
    /// "visible to the agent: ", and its arguments or the query of its URL.
    nonisolated static func visible(in notes: [String]) -> [String] {
        var out: [String] = []
        let mark = "visible to the agent: "
        for note in notes {
            if let range = note.range(of: mark) {
                var keys = String(note[range.upperBound...])
                if keys.hasSuffix(".") { keys.removeLast() }
                out += keys.split(separator: ",").map {
                    $0.trimmingCharacters(in: .whitespaces)
                }.filter { !$0.isEmpty }
            }
            if note.contains("its arguments") && note.contains("visible to the agent") {
                out.append("arguments")
            }
            if note.contains("the query of its URL") && note.contains("visible to the agent") {
                out.append("URL query")
            }
        }
        var seen = Set<String>()
        return out.filter { seen.insert($0).inserted }
    }

    /// The note with the daemon's source ids in plain words.
    nonisolated static func plain(_ note: String, _ sources: [McpSourceInfo]) -> String {
        var text = note
        for source in sources.map(\.source) + [.project] {
            let phrase =
                source == .project ? "the project's .mcp.json" : title(of: source, sources)
            for end in [" ", ".", ","] {
                text = text.replacingOccurrences(
                    of: "of \(source.rawValue)\(end)", with: "of \(phrase)\(end)")
            }
        }
        return text
    }

    /// The daemon's title of a source, or "The project's .mcp.json". A source the daemon did not
    /// name is shown by its id.
    nonisolated public static func title(
        of source: McpServerSource, _ sources: [McpSourceInfo]
    ) -> String {
        if source == .project { return "The project's .mcp.json" }
        return sources.first { $0.source == source }?.title ?? source.rawValue
    }

    /// One line on what a way does.
    nonisolated public static func meaning(of way: McpWay) -> String {
        switch way {
        case .off: "Off: the server stays on this Mac and the agent does not use it."
        case .copy:
            "Copy: the server's entry goes into the VM and the server runs there."
        case .connect:
            "Connect: the agent in the VM reaches the server through Aviary's gateway. "
                + "Needs network mode agent-mcp."
        }
    }

    /// The choices of a way picker.
    nonisolated public static func title(of way: McpWay) -> String {
        switch way {
        case .off: "Off"
        case .copy: "Copy"
        case .connect: "Connect"
        }
    }
}
