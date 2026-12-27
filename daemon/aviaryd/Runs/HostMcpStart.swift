import AviaryConfig
import AviaryCredentials
import AviaryGateway
import AviaryKit
import Foundation

// The Mac's MCP servers at the start of a run. The run start
// reads the person's files through `HostMcpReader`, plans the servers whose way is `connect`
// or `copy` with `HostMcpPlanner`, and then:
//
// - adds the planned entries to the guest's MCP file, next to the project's entries;
// - adds their names to `allowedMcpServers`;
// - gives the gateway the copied servers' rules and header credentials, and the connected
//   servers' Mac loopback ports for mode `agent-mcp`.
//
// A server that is refused or left out does not stop the run; a note names it and the reason,
// never a value.

/// What the Mac's MCP servers add to the gateway of one run. The credentials hold the header
/// secrets of copied servers; they go to the gateway at `prepare` and never into the VM.
public struct HostMcpNetwork: Sendable {
    public var rules: [GatewayRule] = []
    public var loopbackPorts: [Int] = []
    public var credentials: [GatewayCredential] = []

    public init(
        rules: [GatewayRule] = [], loopbackPorts: [Int] = [],
        credentials: [GatewayCredential] = []
    ) {
        self.rules = rules
        self.loopbackPorts = loopbackPorts
        self.credentials = credentials
    }

    public static let none = HostMcpNetwork()
}

/// The planned servers of one run: the guest's entries, the gateway's part, the notes.
public struct HostMcpStart: Sendable {
    public var members: [(name: String, json: [UInt8])] = []
    public var network = HostMcpNetwork.none
    /// The Mac loopback port of each connected member and the slot of each copied http or sse
    /// member, by name, so a member left out takes exactly its own part with it.
    public var portOf: [String: Int] = [:]
    public var slotOf: [String: String] = [:]
    /// The names of the variables of each copied stdio member, by name.
    public var programOf: [String: [String]] = [:]
    public var notes: [String] = []

    public static let none = HostMcpStart()

    /// The plan for `ways`. `read` is called only when a way is `connect` or `copy`. `mode` is
    /// the run's network mode: the loopback ports are used only in `agent-mcp`.
    public static func make(
        ways: [String: McpWay], mode: ConfigNetworkMode?, read: () -> HostMcpRead,
        mint: (SlotName) throws -> String = HostMcpStart.mintPlaceholder
    ) -> HostMcpStart {
        let wanted = ways.filter { $0.value != .off }
        guard !wanted.isEmpty else { return .none }
        let found = read()
        var out = HostMcpStart()
        out.notes = found.notes
        // Only the refusals of servers the configuration asks for; a refused name that is not
        // a safe id is named by its file only.
        for skip in found.skipped where skip.name.map({ wanted[$0] != nil }) ?? true {
            let who =
                skip.name.map { "The MCP server \($0) of \(skip.source.rawValue)" }
                ?? "An MCP server of \(skip.source.rawValue)"
            out.notes.append("\(who) is left out. \(skip.reason)")
        }
        let present = Set(found.entries.map(\.name))
        for name in wanted.keys.sorted() where !present.contains(name) {
            let skipped = found.skipped.contains { $0.name == name }
            if !skipped {
                out.notes.append(
                    "The MCP server \(name) is set to \(wanted[name]!.rawValue), but no file on "
                        + "this Mac defines it, so it is left out.")
            }
        }
        let plan = HostMcpPlanner.plan(entries: found.entries, ways: wanted, mint: mint)
        out.notes += plan.notes
        out.members = plan.members
        out.portOf = plan.portOf
        out.slotOf = plan.slotOf
        out.programOf = plan.programOf
        out.network = HostMcpNetwork(
            rules: plan.rules, loopbackPorts: plan.loopbackPorts, credentials: plan.credentials)
        if !plan.loopbackPorts.isEmpty, mode != .agentMcp {
            // The forward exists only in mode agent-mcp; the run's mode is
            // not changed, the connected servers stay in the file and cannot be reached.
            out.notes.append(
                "The connected MCP servers are reached only in network mode agent-mcp; "
                    + "this run's mode is \(mode?.rawValue ?? "allowlist").")
        }
        if !plan.visibleToAgent.isEmpty {
            // The environment of a copied stdio server enters the VM.
            out.notes.append(
                "These parts of MCP servers enter the VM and are \(HostMcpPlanner.visibleNote): "
                    + plan.visibleToAgent.joined(separator: ", ") + ".")
        }
        return out
    }

    /// The gateway's part of the members the guest file holds, `added` by name (a member is
    /// left out on a name clash, or when the agent cannot be given servers).
    func network(added: [String]) -> HostMcpNetwork {
        let kept = Set(added)
        let slots = Set(members.map(\.name).filter(kept.contains).compactMap { slotOf[$0] })
        var out = network
        out.rules.removeAll { !slots.contains($0.id) }
        out.credentials.removeAll { !slots.contains($0.slot) }
        out.loopbackPorts = []
        for member in members where kept.contains(member.name) {
            if let port = portOf[member.name], !out.loopbackPorts.contains(port) {
                out.loopbackPorts.append(port)
            }
        }
        return out
    }

    /// A placeholder for a copied server's header: the form, from the system's
    /// random generator. It is unique per run in practice (64 random bits) and is worth
    /// nothing outside the run's injector.
    public static func mintPlaceholder(_ slot: SlotName) throws -> String {
        let hex = try Placeholder.systemRandom(Placeholder.randomHexDigits / 2)
            .map { String(format: "%02x", $0) }.joined()
        return Placeholder.defaultPrefix + slot.rawValue + Placeholder.separator + hex
    }
}

extension McpConfig {
    /// The valid server names of the project's `.mcp.json` in `projectRoot`, sorted, at most
    /// `McpChecks.maxCount`. Empty when the file is missing or unusable.
    static func projectServerNames(projectRoot: String) throws(AviaryError) -> [String] {
        guard case .servers(let servers) = try readProjectFile(root: projectRoot) else {
            return []
        }
        return Array(
            servers.filter { McpChecks.isValidName($0.key) && $0.value.isObject }.keys.sorted()
                .prefix(McpChecks.maxCount))
    }

    /// `rendered`, the guest file of `render`, with `host` added. A host name the file keeps
    /// already is left out with a note: the project's entry is never replaced.
    static func adding(
        _ host: [(name: String, json: [UInt8])], to rendered: [UInt8], kept: [String]
    ) throws(AviaryError) -> (data: [UInt8], added: [String], notes: [String]) {
        var data = Array(rendered.dropLast(3))  // `}}` and the line break
        var added: [String] = []
        var notes: [String] = []
        var count = kept.count
        for member in host {
            guard !kept.contains(member.name), !added.contains(member.name) else {
                notes.append(
                    "The MCP server \(member.name) of this Mac has the name of a server in the "
                        + "project's \(projectFileName), so it is left out; rename one of them.")
                continue
            }
            if count > 0 { data.append(UInt8(ascii: ",")) }
            data += Array("\"\(member.name)\":".utf8) + member.json
            added.append(member.name)
            count += 1
        }
        data += Array("}}\n".utf8)
        guard data.count <= maxRenderedBytes else {
            throw AviaryError(
                .invalidState,
                message: "The MCP servers of this run take \(data.count) bytes, more than the "
                    + "\(maxRenderedBytes) a run can pass to the agent. Set fewer servers to "
                    + "copy or connect.")
        }
        return (data, added, notes)
    }
}

extension RunAgentLaunch {
    /// The note of a run, and of the list call, when the Mac's servers are on.
    public static let projectLeftOutNote =
        "While MCP servers of this Mac are set to copy or connect, the servers of the "
        + "project's .mcp.json are left out; name the ones to keep in run.agent.mcp.allow."

    /// `mcpStart` with the Mac's planned servers `host` added. With no host
    /// server it is `mcpStart` as before. With one, the file holds the project's servers that
    /// `allow` names, or all of them when `allow` is not set, and the host servers; the
    /// returned list is the one for `allowedMcpServers`. An agent that cannot be told its
    /// servers gets no host server, with a note, and its start is otherwise unchanged.
    public func mcpStart(
        allow: [String]?, personArguments: [String], projectRoot: String,
        host: [(name: String, json: [UInt8])]
    ) throws(AviaryError) -> (start: McpStart, allow: [String]?, added: [String]) {
        guard !host.isEmpty else {
            return (
                try mcpStart(
                    allow: allow, personArguments: personArguments, projectRoot: projectRoot),
                allow, []
            )
        }
        guard let context, context.mcpArgs != nil else {
            var start = try mcpStart(
                allow: allow, personArguments: personArguments, projectRoot: projectRoot)
            start.notes.append(
                "\(displayName) cannot be given MCP servers, so the servers of this Mac are "
                    + "left out: " + host.map(\.name).joined(separator: ", ") + ".")
            return (start, allow, [])
        }
        // Unset means Aviary adds none of the project's servers. The Mac's
        // servers need the file, so the project's servers are left out unless `allow` names
        // them.
        let names = allow ?? []
        var start = try mcpStart(
            allow: names, personArguments: personArguments, projectRoot: projectRoot)
        guard let file = start.file else { return (start, allow, []) }
        let merged = try McpConfig.adding(host, to: file.data, kept: start.kept)
        start.file = RunHomeFile(path: file.path, mode: file.mode, data: merged.data)
        start.notes += merged.notes
        if allow == nil, try !McpConfig.projectServerNames(projectRoot: projectRoot).isEmpty {
            start.notes.append(Self.projectLeftOutNote)
        }
        start.kept += merged.added
        return (start, names + merged.added, merged.added)
    }
}
