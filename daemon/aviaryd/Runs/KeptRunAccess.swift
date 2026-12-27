import AviaryGateway
import AviaryKit
import Foundation

/// What a run could reach that its effective configuration does not say: the
/// Mac's MCP servers and the agent definition's own network rules. Both are read anew at every
/// start, so a run that comes back is held to what it really had. Stored as `start.access` of
/// `runs.stats`. It holds names of credential slots and variables, never a value.
struct KeptRunAccess: Codable, Equatable {
    /// `GatewayRule` as it is stored.
    struct Rule: Codable, Equatable {
        var id: String
        var networkProtocol: String
        var host: String
        var port: Int?
        var methods: [String]
        var paths: [String]
        var credential: String?
        var maxRequestBytes: Int64
        var websocket: Bool
        var schema: String?

        init(_ rule: GatewayRule) {
            id = rule.id
            networkProtocol = rule.networkProtocol
            host = rule.host
            port = rule.port
            methods = rule.methods
            paths = rule.paths
            credential = rule.credential
            maxRequestBytes = rule.maxRequestBytes
            websocket = rule.websocket
            schema = rule.schema
        }

        /// The gateway reads no method as GET and HEAD, and no path as every path.
        private var allMethods: Set<String> { Set(methods.isEmpty ? ["GET", "HEAD"] : methods) }

        /// Whether this rule lets through everything `other` lets through.
        func covers(_ other: Rule) -> Bool {
            networkProtocol == other.networkProtocol && host == other.host
                && (port == nil || port == other.port)
                && other.allMethods.isSubset(of: allMethods)
                && (paths.isEmpty || !other.paths.isEmpty && Set(other.paths).isSubset(of: paths))
                && (other.credential == nil || credential == other.credential)
                && other.maxRequestBytes <= maxRequestBytes
                && (websocket || !other.websocket) && (schema == nil || schema == other.schema)
        }
    }

    /// The Mac loopback ports of the connected MCP servers.
    var ports: [Int]
    /// The rules of the copied MCP servers.
    var mcpRules: [Rule]
    /// The copied MCP servers that are programs, each with the names of its variables.
    var programs: [String: [String]]
    /// The agent definition's own rules.
    var agentRules: [Rule]
    /// The credential slots the run's rules name.
    var slots: [String]

    init(_ s: RunSession) {
        ports = s.hostMcp.loopbackPorts
        mcpRules = s.hostMcp.rules.map(Rule.init)
        programs = s.hostPrograms
        agentRules = s.launch.rules.map(Rule.init)
        slots = s.slots
    }

    init?(_ value: RecordJSON?) {
        guard let value, let data = try? JSONEncoder().encode(value),
            let read = try? JSONDecoder().decode(Self.self, from: data)
        else { return nil }
        self = read
    }

    var record: RecordJSON? {
        guard let data = try? JSONEncoder().encode(self) else { return nil }
        return try? JSONDecoder().decode(RecordJSON.self, from: data)
    }

    // MARK: At a restart

    /// The agent's rules the run had, and a note for each one left out. Refused when the agent
    /// would lose a credential the run had: it could not sign in.
    func hold(agentRules rules: [GatewayRule]) throws(AviaryError) -> (
        rules: [GatewayRule], notes: [String]
    ) {
        var kept: [GatewayRule] = []
        var left: [GatewayRule] = []
        for rule in rules {
            if agentRules.contains(where: { $0.covers(Rule(rule)) }) {
                kept.append(rule)
            } else {
                left.append(rule)
            }
        }
        let had = Set(agentRules.compactMap(\.credential))
        for slot in left.compactMap(\.credential)
        where had.contains(slot) && !kept.contains(where: { $0.credential == slot }) {
            throw AviaryError(
                .configInvalid,
                message: "the agent's own network rules changed since it started, and without the "
                    + "new ones the agent could not use its credential \(slot).")
        }
        return (
            kept,
            left.map {
                "The agent's network rule \($0.id) (\($0.host)) is left out: the run before did "
                    + "not have it."
            }
        )
    }

    /// `host` without the MCP servers the run did not have in this way, with a note for each.
    func hold(_ host: HostMcpStart) -> HostMcpStart {
        var out = host
        out.members.removeAll { member in
            let name = member.name
            let had: Bool
            if let port = host.portOf[name] {
                had = ports.contains(port)
            } else if let slot = host.slotOf[name] {
                let rules = host.network.rules.filter { $0.id == slot }
                had =
                    !rules.isEmpty
                    && rules.allSatisfy { rule in mcpRules.contains { $0.covers(Rule(rule)) } }
            } else if let keys = host.programOf[name], let old = programs[name] {
                had = Set(keys).isSubset(of: old)
            } else {
                had = false
            }
            if !had {
                out.notes.append(
                    "The MCP server \(name) is left out: the run before did not have it as it is "
                        + "set now.")
            }
            return !had
        }
        return out
    }

    /// The last check, on what the gateway would get: a credential slot the run did not have,
    /// which no rule the person added names.
    func check(slots now: [String], person: [RecordJSON]) throws(AviaryError) {
        let added = person.compactMap { rule -> String? in
            guard case .object(let members) = rule, case .string(let slot)? = members["credential"]
            else { return nil }
            return slot
        }
        for slot in now where !slots.contains(slot) && !added.contains(slot) {
            throw AviaryError(
                .configInvalid,
                message: "it would use the credential \(slot), which it did not have.")
        }
    }
}
