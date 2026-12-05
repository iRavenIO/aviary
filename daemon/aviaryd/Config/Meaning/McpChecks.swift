import AviaryKit
import Foundation

/// The checks of `run.agent.mcp.allow` (amendment C46) that the schema cannot express, and the
/// name rule shared with the daemon's settings and the start of a run:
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
