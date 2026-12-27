import ArgumentParser
import AviaryKit
import Foundation

/// `aviary mcp list` and `aviary mcp set`: the MCP servers
/// of this Mac and of the project, and the way each one takes into a run. No command prints a
/// secret; the daemon's reply says only whether a server has one.
struct McpCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "mcp",
        abstract: "List the MCP servers of this Mac and the project, and set how a run uses them.",
        discussion: """
            Each server has a way into a run:
              off      the server stays on this Mac. The default.
              copy     the server's entry goes into the VM and the server runs there.
              connect  the agent in the VM reaches the server through Aviary's gateway. A \
            server on this Mac's loopback needs network mode agent-mcp.
            """,
        subcommands: [List.self, Set.self])
}

/// What the MCP commands need from the outside, injected so tests use a fake daemon.
struct McpServices: Sendable {
    var launcher: DaemonLauncher

    static func live(context: CLIContext) -> McpServices {
        McpServices(
            launcher: .live(
                environment: context.environment, homeDirectory: context.homeDirectory,
                currentDirectory: context.currentDirectory))
    }

    func connect(context: CLIContext) async -> (DaemonConnection?, Int32) {
        await ImageClient.connect(
            ImageServices(launcher: launcher, signals: { SystemSignalSource() }), context: context)
    }
}

extension McpCommand {
    /// `aviary mcp list [--global] [--json]`.
    struct List: ContextCommand {
        static let configuration = CommandConfiguration(
            abstract: "List the MCP servers and their ways. A secret is never shown.",
            discussion: """
                By default the list is for the project of the current folder: its .mcp.json \
                and its overrides count. When no project is recorded for the folder, the \
                list falls back to the servers of this Mac and the Global ways.
                """)

        @Flag(help: "Only the servers of this Mac and the Global ways, without the project.")
        var global = false

        @Flag(help: "Print the servers and notes as JSON. Default: a table.")
        var json = false

        func perform(in context: CLIContext) async -> Int32 {
            await perform(in: context, services: .live(context: context))
        }

        func perform(in context: CLIContext, services: McpServices) async -> Int32 {
            let (made, status) = await services.connect(context: context)
            guard let connection = made else { return status }
            defer { connection.close() }
            var notes: [String] = []
            let reply: McpServersReply
            do {
                if global {
                    reply = try await connection.mcpServers(McpServersRequest())
                } else {
                    let root = ImageClient.projectRoot(context)
                    do {
                        reply = try await connection.mcpServers(
                            McpServersRequest(projectRoot: root))
                    } catch let error as AviaryError where error.code == .notFound {
                        notes.append(McpText.noProject)
                        reply = try await connection.mcpServers(McpServersRequest())
                    }
                }
            } catch {
                return ImageClient.fail(error, context: context)
            }
            notes += reply.notes
            if json {
                do {
                    context.print(
                        try ListSupport.json(McpListJSON(servers: reply.servers, notes: notes)))
                } catch {
                    context.printError(RunText.prefix + "the servers could not be written as JSON.")
                    return ExitStatus.failure
                }
            } else {
                let lines = McpText.lines(
                    reply.servers, notes: notes, sources: reply.sources, style: context.listStyle)
                for line in lines { context.print(line) }
            }
            return ExitStatus.valid
        }
    }

    /// `aviary mcp set <name> --way off|copy|connect [--project]`.
    struct Set: ContextCommand {
        static let configuration = CommandConfiguration(
            abstract: "Set the way of one MCP server: off, copy or connect.",
            discussion: """
                The way is written at the Global level, for every project, unless --project \
                is given; then it is written for the project of the current folder only. It \
                holds from the next run. Examples:

                  aviary mcp set github --way connect
                  aviary mcp set docs --way off --project
                """)

        @Argument(
            help: ArgumentHelp(
                "The server's name, as aviary mcp list shows it.", valueName: "name"))
        var name: String

        @Option(help: ArgumentHelp("off, copy or connect.", valueName: "way"))
        var way: McpWay

        @Flag(help: "Write the way for the project of the current folder only. Default: Global.")
        var project = false

        func perform(in context: CLIContext) async -> Int32 {
            await perform(in: context, services: .live(context: context))
        }

        func perform(in context: CLIContext, services: McpServices) async -> Int32 {
            guard ProjectSettingLimits.isMcpServerName(name) else {
                context.printError(RunText.prefix + McpText.badName)
                return ExitStatus.usage
            }
            let root = project ? ImageClient.projectRoot(context) : nil
            let (made, status) = await services.connect(context: context)
            guard let connection = made else { return status }
            defer { connection.close() }
            do {
                try await connection.setMcpServerWay(
                    SetMcpServerWayRequest(name: name, way: way, projectRoot: root))
            } catch {
                return ImageClient.fail(error, context: context)
            }
            let scope = root == nil ? "for every project" : "for this project"
            context.print(
                "The MCP server \(ImageText.safe(name)) is now \(way.rawValue) \(scope). "
                    + "It holds from the next run.")
            if way == .connect {
                context.print(McpText.connectHint)
            }
            return ExitStatus.valid
        }
    }
}

/// The JSON of `aviary mcp list --json`.
struct McpListJSON: Encodable {
    var servers: [McpServerRow]
    var notes: [String]
}

/// The words of the MCP commands.
enum McpText {
    static let noProject =
        "No project is recorded for this folder, so the list holds the servers of this Mac "
        + "and the Global ways."
    static let badName =
        "the server name is not valid. Use the name aviary mcp list shows."
    static let connectHint =
        "A server on this Mac's loopback is reached only in network mode agent-mcp."

    /// The daemon's short name of a source, or "Project". A source the daemon did not name is
    /// shown by its id.
    static func source(_ source: McpServerSource, _ sources: [McpSourceInfo]) -> String {
        if source == .project { return "Project" }
        return ImageText.safe(
            sources.first { $0.source == source }?.shortTitle ?? source.rawValue)
    }

    /// The table of the servers, then the notes, one a line.
    static func lines(
        _ servers: [McpServerRow], notes: [String], sources: [McpSourceInfo] = [],
        style: TerminalStyle = .plain
    ) -> [String] {
        var out: [String] = []
        if servers.isEmpty {
            out.append(style.empty("No MCP servers found."))
        } else {
            var rows = [["Name", "Source", "Kind", "Way", "Hosts", "Secret"]]
            for server in servers {
                rows.append([
                    ImageText.safe(server.name), source(server.source, sources),
                    server.transport?.rawValue ?? "unknown", server.way?.rawValue ?? "unknown",
                    server.hosts.isEmpty
                        ? "-" : server.hosts.map(ImageText.safe).joined(separator: ","),
                    server.hasSecret ? "yes, not shown" : "no",
                ])
            }
            out += ImageText.table(rows, style: style)
        }
        if !notes.isEmpty {
            out.append("")
            out += notes.map { "Note: " + ImageText.safe($0) }
        }
        return out
    }
}

extension McpWay: ExpressibleByArgument {}
