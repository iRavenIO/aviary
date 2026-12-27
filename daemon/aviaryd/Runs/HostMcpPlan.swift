import AviaryCredentials
import AviaryGateway
import AviaryKit
import Foundation

// What the Mac's MCP servers add to a run, by their ways.
//
// - `connect` reaches a server on the Mac's loopback through the gateway's forward: the entry
//   sent to the VM names `http://mac.aviary.internal:<port>/...`, and the port goes to the
//   gateway's list for mode `agent-mcp`. A URL whose host is not the Mac's loopback is refused.
// - `copy` sends the entry into the VM. A stdio server's environment enters the VM as it is
//   and every list marks it "visible to the agent". An http or sse server's
//   header never enters the VM: the entry holds a placeholder, and the gateway injects the
//   secret into requests to the server's host, as for a declared host.
//
// No note quotes a value of an entry.

/// The guest's entries, the gateway's rules, credentials and ports, and the notes of one run.
public struct HostMcpRunPlan: Sendable {
    /// The members of the guest's `mcpServers` object: the name and the entry's JSON.
    public var members: [(name: String, json: [UInt8])] = []
    /// The Mac loopback ports of the connected servers, each once, in entry order.
    public var loopbackPorts: [Int] = []
    /// One rule per copied http or sse server, for its host.
    public var rules: [GatewayRule] = []
    /// One header credential per copied http or sse server that has a header.
    public var credentials: [GatewayCredential] = []
    /// The Mac loopback port of each connected server, by name.
    public var portOf: [String: Int] = [:]
    /// The rule id and credential slot of each copied http or sse server, by name.
    public var slotOf: [String: String] = [:]
    /// The names of the environment variables of each copied stdio server, by server name.
    public var programOf: [String: [String]] = [:]
    /// `<server>: <key>` of each environment secret, and `<server>: args` or
    /// `<server>: URL query` of arguments and a query, that enter the VM. Visible to the agent.
    public var visibleToAgent: [String] = []
    /// One plain note per server left out.
    public var notes: [String] = []
}

public enum HostMcpPlanner {
    /// The VM-side name of the Mac loopback forward, as the Go `policy.LoopbackName`.
    public static let loopbackName = "mac.aviary.internal"
    /// The lowest loopback port, as the Go `policy.MinLoopbackPort`: the system ports are
    /// refused, since the gateway cannot check that a port belongs to an MCP server.
    public static let minLoopbackPort = 1024
    /// The text every list shows next to an environment secret that enters the VM.
    public static let visibleNote = "visible to the agent"

    /// The plan for `entries` with `ways` by server name. `mint` gives the placeholder of a
    /// slot. A server without a way, or with way `off`, adds nothing.
    public static func plan(
        entries: [HostMcpEntry], ways: [String: McpWay],
        mint: (SlotName) throws -> String
    ) -> HostMcpRunPlan {
        var out = HostMcpRunPlan()
        var names = Set<String>()
        for entry in entries {
            guard let way = ways[entry.name], way != .off else { continue }
            // The first entry of a name wins, in the order `entries` gives (the reader sorts by
            // source, then name). A run reads only the person's files here; the project's
            // `.mcp.json` is read elsewhere and a clash with it is settled there.
            guard names.insert(entry.name).inserted else {
                out.notes.append(
                    "The MCP server \(entry.name) is defined in more than one place; only the "
                        + "first is used.")
                continue
            }
            switch way {
            case .off: continue
            case .connect: connect(entry, into: &out)
            case .copy: copy(entry, mint: mint, into: &out)
            }
        }
        return out
    }

    private static func connect(_ entry: HostMcpEntry, into out: inout HostMcpRunPlan) {
        func no(_ why: String) { out.notes.append("The MCP server \(entry.name) \(why)") }
        guard entry.transport != .stdio else {
            return no("runs a program, so it cannot be connected; use the way copy.")
        }
        guard entry.isLoopback, let port = entry.port, let url = entry.url else {
            return no(
                "is not on the Mac's loopback (127.0.0.1, localhost or ::1), so it cannot "
                    + "be connected.")
        }
        guard entry.scheme == "http" else {
            return no("uses https on the Mac's loopback; the forward takes plain HTTP only.")
        }
        guard port >= minLoopbackPort else {
            return no("uses a system port below \(minLoopbackPort), which is not forwarded.")
        }
        // A header to a Mac loopback server has no gateway credential path,
        // and a secret must not enter the VM, so the server is refused.
        guard entry.headers.isEmpty else {
            return no("sends headers, which a server on the Mac's loopback cannot be given.")
        }
        guard var parts = URLComponents(string: url) else {
            return no("has a URL that cannot be read.")
        }
        parts.scheme = "http"
        parts.host = loopbackName
        parts.port = port
        guard let rewritten = parts.string else { return no("has a URL that cannot be read.") }
        if !out.loopbackPorts.contains(port) {
            guard out.loopbackPorts.count < GatewayWire.maxLoopbackPorts else {
                return no("is past the most loopback ports a run may forward.")
            }
            out.loopbackPorts.append(port)
        }
        out.members.append(
            (entry.name, json(["type": entry.transport.rawValue, "url": rewritten])))
        out.portOf[entry.name] = port
        if parts.query != nil { out.visibleToAgent.append("\(entry.name): URL query") }
    }

    private static func copy(
        _ entry: HostMcpEntry, mint: (SlotName) throws -> String, into out: inout HostMcpRunPlan
    ) {
        func no(_ why: String) { out.notes.append("The MCP server \(entry.name) \(why)") }
        if entry.transport == .stdio {
            guard let command = entry.command else { return no("has no command.") }
            var object: [String: Any] = ["type": "stdio", "command": command, "args": entry.args]
            if !entry.env.isEmpty {
                // The environment enters the VM, visible to the agent.
                object["env"] = entry.env.mapValues { $0.reveal() }
                out.visibleToAgent += entry.envKeys.map { "\(entry.name): \($0)" }
            }
            // The arguments enter the VM too and may hold a token.
            if !entry.args.isEmpty { out.visibleToAgent.append("\(entry.name): args") }
            out.members.append((entry.name, json(object)))
            out.programOf[entry.name] = entry.envKeys
            return
        }
        guard !entry.isLoopback else {
            return no("is on the Mac's loopback, so it cannot be copied; use the way connect.")
        }
        guard let host = entry.host, let port = entry.port, let url = entry.url,
            let scheme = entry.scheme
        else { return no("has no URL.") }
        let base = slot(for: entry.name)
        guard SlotName.isValid(base), !out.rules.contains(where: { $0.id == base }) else {
            return no("has a name that gives no free credential slot.")
        }
        var rule = GatewayRule(id: base, host: host, port: port)
        var object: [String: Any] = ["type": entry.transport.rawValue, "url": url]
        if !entry.headers.isEmpty {
            // A gateway rule carries one credential, so one header per server.
            guard entry.headers.count == 1, let (header, value) = entry.headers.first else {
                return no("sends more than one header; only one can be injected.")
            }
            guard scheme == "https" else {
                return no("sends a header over plain http; a credential goes over https only.")
            }
            let made: (String, GatewayCredential)
            do {
                let slot = try SlotName.checked(base)
                let placeholder = try mint(slot)
                let secret = try Secret(text: value.reveal())
                made = (
                    placeholder,
                    GatewayCredential(
                        slot: base, kind: .header, header: header.lowercased(), prefix: "",
                        placeholder: placeholder, secret: secret)
                )
            } catch {
                // The error of `Secret` names no value; it is not passed on all the same.
                return no("has a header value that cannot be used as a credential.")
            }
            rule.credential = base
            object["headers"] = [header: made.0]
            out.credentials.append(made.1)
        }
        out.rules.append(rule)
        out.members.append((entry.name, json(object)))
        out.slotOf[entry.name] = base
        if URLComponents(string: url)?.query != nil {
            out.visibleToAgent.append("\(entry.name): URL query")
        }
    }

    /// The rule id and credential slot of a copied server: `mcp-<name>`, lower case, `_` as `-`.
    static func slot(for name: String) -> String {
        "mcp-" + name.lowercased().replacingOccurrences(of: "_", with: "-")
    }

    private static func json(_ object: [String: Any]) -> [UInt8] {
        let data =
            (try? JSONSerialization.data(
                withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
        return Array(data)
    }

    /// `{"mcpServers":{...}}` and a line break, for the guest, from `members`.
    public static func render(_ members: [(name: String, json: [UInt8])]) -> [UInt8] {
        var out = Array(#"{"mcpServers":{"#.utf8)
        for (index, member) in members.enumerated() {
            if index > 0 { out.append(UInt8(ascii: ",")) }
            // A valid name is ASCII letters, digits, `-` and `_`: nothing to escape.
            out += Array("\"\(member.name)\":".utf8)
            out += member.json
        }
        out += Array("}}\n".utf8)
        return out
    }
}
