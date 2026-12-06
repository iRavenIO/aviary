import AviaryKit
import Foundation

/// The checks of `run.agent.mcp.allow` (amendment C46) and of `mcp.servers` (amendment C71)
/// that the schema cannot express, and the name rule shared with the daemon's settings and the
/// start of a run:
///
/// - at most `maxCount` names;
/// - each name 1 to `maxNameBytes` bytes of ASCII letters, digits, `-` and `_`.
///
/// The schema's pattern holds the same name rule; it is checked here again because the Run
/// level's list reaches the daemon without a file. A name listed twice is allowed: it names the
/// same server. Whether the project's `.mcp.json` defines a name is checked at run start, and an
/// unknown name gives a note there, not a refusal.
public enum McpChecks {
    /// The most server names a list may hold (amendment C46).
    public static let maxCount = ProjectSettingLimits.maxMcpServers
    /// The longest server name in bytes (amendment C46).
    public static let maxNameBytes = ProjectSettingLimits.maxMcpNameBytes

    /// The path of the key inside a `run` block.
    static let relative = KeyPath(keys: "agent", "mcp", "allow")

    /// True when `name` is 1 to `maxNameBytes` bytes of ASCII letters, digits, `-` and `_`.
    public static func isValidName(_ name: String) -> Bool {
        ProjectSettingLimits.isMcpServerName(name)
    }

    /// The plain problem of one name with its hint, or `nil` when the name is valid.
    public static func nameProblem(_ name: String) -> (problem: String, hint: String)? {
        let hint = "use 1 to \(maxNameBytes) ASCII letters, digits, '-' and '_', such as github"
        if name.isEmpty {
            return ("an MCP server name is empty", hint)
        }
        if name.utf8.count > maxNameBytes {
            return ("an MCP server name is \(name.utf8.count) bytes long", hint)
        }
        if !isValidName(name) {
            return ("\(name.debugDescription) is not a valid MCP server name", hint)
        }
        return nil
    }

    /// The plain problem of a whole list, or `nil` when every name and the count are valid.
    public static func listProblem(_ names: [String]) -> (problem: String, hint: String)? {
        if names.count > maxCount {
            return (
                "\(names.count) MCP servers are listed; at most \(maxCount) are allowed",
                "remove servers until \(maxCount) or fewer are left"
            )
        }
        for name in names {
            if let found = nameProblem(name) { return found }
        }
        return nil
    }

    static func check(_ file: MeaningFile) -> [Diagnostic] {
        var out: [Diagnostic] = []
        for block in file.runBlocks {
            guard let node = block.node.node(at: relative) else { continue }
            out += checkList(KeyPath(block.path.components + relative.components), node)
        }
        if file.kind == "Global" || file.kind == "Project", let node = file.root.node(at: servers) {
            out += checkServers(servers, node)
        }
        return out
    }

    // MARK: mcp.servers (amendment C71)

    /// The path of the way of each MCP server, at the Global and the Project level.
    public static let servers = KeyPath(keys: "mcp", "servers")
    /// The most hosts one server may list (amendment C71). Spec is silent: the plan names no
    /// limit; the limit of server names is reused so that a server's rules stay few.
    public static let maxHostsPerServer = ProjectSettingLimits.maxMcpServers

    /// Every finding for the `mcp.servers` map `node` at `path`: at most `maxCount` servers, a
    /// valid name for each, and at most `maxHostsPerServer` hosts per server. The schema checks
    /// the shape, the ways and each host's form; a value of the wrong shape is skipped here.
    /// The effective tree is checked again, because the Global and the Project entries add up.
    static func checkServers(_ path: KeyPath, _ node: ConfigNode) -> [Diagnostic] {
        guard let entries = node.entries else { return [] }
        var out: [Diagnostic] = []
        if entries.count > maxCount {
            out.append(
                MeaningDiagnostic.make(
                    at: node.mark, path: path,
                    problem:
                        "\(entries.count) MCP servers are listed; at most \(maxCount) are allowed",
                    hint: "remove servers until \(maxCount) or fewer are left"))
        }
        for entry in entries {
            let serverPath = path.appending(key: entry.key)
            if let found = nameProblem(entry.key) {
                out.append(
                    MeaningDiagnostic.make(
                        at: entry.value.mark, path: serverPath,
                        problem: found.problem, hint: found.hint))
            }
            guard let hosts = entry.value["hosts"], let items = hosts.sequence else { continue }
            if items.count > maxHostsPerServer {
                out.append(
                    MeaningDiagnostic.make(
                        at: hosts.mark, path: serverPath.appending(key: "hosts"),
                        problem:
                            "\(items.count) hosts are listed for one MCP server; at most "
                            + "\(maxHostsPerServer) are allowed",
                        hint: "remove hosts until \(maxHostsPerServer) or fewer are left"))
            }
        }
        return out
    }

    /// Every finding for the list `node` at `listPath`. A value of the wrong shape is skipped:
    /// the schema pass reports it.
    static func checkList(_ listPath: KeyPath, _ node: ConfigNode) -> [Diagnostic] {
        guard let items = node.sequence else { return [] }
        var out: [Diagnostic] = []
        if items.count > maxCount {
            out.append(
                MeaningDiagnostic.make(
                    at: node.mark, path: listPath,
                    problem:
                        "\(items.count) MCP servers are listed; at most \(maxCount) are allowed",
                    hint: "remove servers until \(maxCount) or fewer are left"))
        }
        for (index, item) in items.enumerated() {
            guard let text = item.string, let found = nameProblem(text) else { continue }
            out.append(
                MeaningDiagnostic.make(
                    at: item.mark, path: listPath.appending(index: index),
                    problem: found.problem, hint: found.hint))
        }
        return out
    }
}
