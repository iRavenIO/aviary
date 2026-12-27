import AviaryImages
import AviaryKit
import Foundation

// The `aviary-browser` MCP server of a run. The image holds
// `chrome-devtools-mcp`; the guest's proxy answers on 127.0.0.1:9222. The agent's
// own MCP configuration names it:
//
// - An agent that takes servers as an argument (`context.mcpArgs`): the server joins the run's MCP
//   file (`McpConfig.guestPath`). With no allowlist the file holds this server only and is passed
//   without `--strict-mcp-config`, so the project's own servers still load.
// - An agent with a server file of its own (`files.servers`): the server goes into that file.
// - The Desktop run: `DesktopRun.browserFiles`.
//
// Only for a guest that has the browser (protocol 13 or more).

enum BrowserMcp {
    static let serverName = "aviary-browser"
    static let command = "chrome-devtools-mcp"
    static let arguments = [
        "--browserUrl", "http://127.0.0.1:9222", "--no-usage-statistics",
    ]
    /// By itself the program sends usage statistics to Google and asks npm for a newer version.
    static let environment = [
        (key: "CHROME_DEVTOOLS_MCP_NO_USAGE_STATISTICS", text: "1"),
        (key: "CHROME_DEVTOOLS_MCP_NO_UPDATE_CHECKS", text: "1"),
    ]
    /// The mode of an agent's own server file.
    static let serversMode = "0644"
    static let strictSwitch = "--strict-mcp-config"
    /// The server's JSON object for the MCP file.
    static var serverJSON: [UInt8] {
        Array(AgentFileFormat.jsonObject(serverEntries).utf8)
    }

    private static var serverEntries: AgentFileFormat.Entries {
        [
            (key: "command", value: .text(command)), (key: "args", value: .list(arguments)),
            (key: "env", value: .names(environment)),
        ]
    }

    /// An MCP file that holds the server only.
    static var serverFile: [UInt8] {
        AgentFileFormat.json(at: ["mcpServers", serverName], serverEntries)
    }

    /// The agent's own server file with this server in it. The file is replaced, as
    /// the run's other home files are; it is made fresh for each run.
    static func ownFile(_ servers: AgentDefinition.Files.Servers) -> RunHomeFile {
        let place = [servers.table, serverName]
        return RunHomeFile(
            path: servers.homePath, mode: serversMode,
            data: servers.format == .toml
                ? AgentFileFormat.toml(at: place, serverEntries)
                : AgentFileFormat.json(at: place, serverEntries))
    }

    struct Plan: Equatable {
        var file: RunHomeFile?
        var extraArguments: [String] = []
        var ownFile: RunHomeFile?
        var desktopFiles: [RunHomeFile] = []
    }

    static func plan(
        context: AgentDefinition.Context?, file: RunHomeFile?, kept: [String],
        servers: AgentDefinition.Files.Servers? = nil, guestProtocol: Int?,
        isDesktop: Bool = false
    ) -> Plan {
        guard (guestProtocol ?? 0) >= GuestProtocol.firstBrowserProtocol else {
            return Plan(file: file)
        }
        if isDesktop { return Plan(file: file, desktopFiles: DesktopRun.browserFiles()) }
        if let servers { return Plan(file: file, ownFile: ownFile(servers)) }
        guard let context, context.mcpArgs != nil else { return Plan(file: file) }
        if let file {
            guard !kept.contains(serverName),
                let merged = try? McpConfig.adding(
                    [(name: serverName, json: serverJSON)], to: file.data, kept: kept)
            else { return Plan(file: file) }
            return Plan(
                file: RunHomeFile(path: file.path, mode: file.mode, data: merged.data))
        }
        // No allowlist: the file holds this server only and is not strict.
        guard let args = context.mcpArguments(file: McpConfig.guestPath) else { return Plan() }
        return Plan(
            file: RunHomeFile(
                path: McpConfig.homeRelativePath, mode: McpConfig.fileMode, data: serverFile),
            extraArguments: args.filter { $0 != strictSwitch })
    }
}
