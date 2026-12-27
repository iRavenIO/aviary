import AviaryKit
import Foundation
import Observation

/// What the "Tools given to the agent" section needs of the daemon (context and memory plan,
/// Q5, protocol 48): the MCP servers found, the run's choice, and a stop and resume.
public protocol RunToolsClient: Sendable {
    func mcpServers(_ request: McpServersRequest) async throws -> McpServersReply
    func runTools(_ request: RunToolsRequest) async throws -> RunToolsReply
    /// Stops the run and returns when it has ended (a long limit, no retry).
    func stopRunAndWait(_ runId: String) async throws -> RunSummary
    func resumeRun(_ run: RunSummary) async throws -> String
}

extension LiveDaemonClient: RunToolsClient {
    public func stopRunAndWait(_ runId: String) async throws -> RunSummary {
        try await perform(limit: Self.stopWaitLimit, retry: false) { try await $0.stopRun(runId) }
    }

    public func runTools(_ request: RunToolsRequest) async throws -> RunToolsReply {
        try await perform { try await $0.runTools(request) }
    }
}

/// Where an MCP server comes from.
public enum ToolOrigin: Sendable, Equatable {
    /// The agent in the VM reported it; no file the daemon reads names it.
    case run
    /// The project's `.mcp.json`.
    case project
    /// The person's own MCP files on this Mac.
    case mac

    public var label: String {
        switch self {
        case .run: "This run"
        case .project: "Project"
        case .mac: "This Mac"
        }
    }
}

/// One MCP server of the section.
public struct ToolRow: Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let origin: ToolOrigin
    /// "stdio", "http" or "sse"; nil when not known.
    public let transport: String?
    /// True when the agent has the server: the run reported it, or the daemon gives it to the
    /// run (a project server, or a Mac server whose way is not off).
    public let given: Bool
    /// False when the person cannot switch it: the run's own, or a Mac server that is off.
    public let switchable: Bool
    /// Why it cannot be switched, when it cannot.
    public let note: String?
}

public enum RunToolsText {
    public static let title = "Tools given to the agent"
    public static let appliesLater = "Applies when the agent starts again"
    public static let restart = "Restart the agent"
    public static let restarting = "Restarting…"
    public static let mcpTitle = "MCP servers"
    public static let builtInTitle = "Built-in tools used so far"
    public static let builtInNote = "Built-in tools cannot be switched."
    public static let pluginsTitle = "Plugins and skills"
    public static let pluginsNote =
        "Plugins and skills are read from the agent's own settings in the VM and cannot be "
        + "switched for one run yet."
    public static let none = "No MCP servers."
    public static let ended =
        "This run has ended, so its tools cannot be changed. Resume it, then change them."
    public static let runOwn = "Set in the agent's own settings in the VM."
    public static let macOff = "This server is not given to runs. Set its way in Context."
    public static let saveFailed = "The choice could not be saved."
    public static let restartFailed = "The agent could not be restarted."
    public static let restarted = "The agent restarted as a new run."
    public static let stoppedOnly =
        "The agent stopped but could not start again. Resume it from the list."
    public static let confirmTitle = "Restart the agent?"
    public static let confirmBody =
        "The agent stops now and starts again in a new run with the same conversation and your "
        + "tool choices. Anything it is doing is interrupted."
    public static let projectNeedsAllow =
        "A project server can be switched only when this run limits its MCP servers "
        + "(Settings, MCP servers)."
}

public enum ToolsListing {
    /// The rows: every server the daemon found, then the servers only the run reported.
    /// `inRun` holds the names the run's agent reported in its requests.
    public static func rows(
        servers: [McpServerRow], inRun: [String], projectLimited: Bool = true
    ) -> [ToolRow] {
        let reported = Set(inRun)
        var rows: [ToolRow] = []
        var seen = Set<String>()
        for server in servers {
            let origin: ToolOrigin = server.source == .project ? .project : .mac
            let off = origin == .mac && server.way != .copy && server.way != .connect
            // A switch only narrows: a project server has one only with an allow list.
            let locked = origin == .project && !projectLimited
            rows.append(
                ToolRow(
                    id: server.id, name: server.name, origin: origin,
                    transport: server.transport?.rawValue,
                    given: !off || reported.contains(server.name),
                    switchable: !off && !locked,
                    note: off
                        ? RunToolsText.macOff : (locked ? RunToolsText.projectNeedsAllow : nil)))
            seen.insert(server.name)
        }
        for name in inRun.sorted() where !seen.contains(name) {
            rows.append(
                ToolRow(
                    id: "run/\(name)", name: name, origin: .run, transport: nil, given: true,
                    switchable: false, note: RunToolsText.runOwn))
            seen.insert(name)
        }
        return rows
    }

    /// The built-in tools the run called, sorted: tool names that are not MCP tools.
    public static func builtIn(events: [Event]) -> [String] {
        var names = Set<String>()
        for event in events where event.kind == .tool && !EventRows.isToolResult(event) {
            if let name = FileTools.toolName(of: event), !name.hasPrefix("mcp__") {
                names.insert(name)
            }
        }
        return names.sorted()
    }

    /// The MCP server names the run's requests reported, newest request first wins.
    public static func inRun(events: [Event]) -> [String] {
        let newest = events.filter { $0.kind == .context && !$0.mcpServers.isEmpty }
            .max { $0.id < $1.id }
        return (newest?.mcpServers.map(\.server) ?? [])
    }
}

/// The choice of one run and what the section does with it.
@MainActor @Observable
public final class RunToolsModel {
    public enum Phase: Equatable { case idle, loading, loaded, failed }

    public private(set) var phase: Phase = .idle
    public private(set) var servers: [McpServerRow] = []
    public private(set) var disabled: Set<String> = []
    /// True once a switch was saved: the choice waits for the next start.
    public private(set) var pendingRestart = false
    public private(set) var message: String?
    public private(set) var isRestarting = false
    public private(set) var restartedAs: String?
    /// True while the person is asked to confirm a restart.
    public var confirmingRestart = false
    /// False for a run that has ended: the switches are shown but cannot change.
    public var runActive: Bool
    /// True when the run limits its MCP servers (`run.agent.mcp.allow` is set): only then does
    /// a project server's switch change anything.
    public var projectLimited = false
    /// Called with the new run's id after a restart, so the app opens it.
    @ObservationIgnored public var onRestarted: (@MainActor (String) -> Void)?

    @ObservationIgnored public let runId: String
    @ObservationIgnored private let projectRoot: String?
    @ObservationIgnored private let client: (any RunToolsClient)?
    /// What the daemon holds now; a refused save puts the switches back to this.
    @ObservationIgnored private var confirmed: Set<String> = []
    @ObservationIgnored private var saving = false

    public init(
        runId: String, projectRoot: String?, runActive: Bool, client: (any RunToolsClient)?
    ) {
        self.runId = runId
        self.projectRoot = projectRoot
        self.runActive = runActive
        self.client = client
    }

    /// For a render: a model that already holds its data.
    public init(
        runId: String, runActive: Bool, servers: [McpServerRow], disabled: Set<String>,
        pendingRestart: Bool = false, projectLimited: Bool = true
    ) {
        self.runId = runId
        self.projectRoot = nil
        self.runActive = runActive
        self.client = nil
        self.servers = servers
        self.disabled = disabled
        self.confirmed = disabled
        self.pendingRestart = pendingRestart
        self.projectLimited = projectLimited
        self.phase = .loaded
    }

    public func rows(events: [Event]) -> [ToolRow] {
        ToolsListing.rows(
            servers: servers, inRun: ToolsListing.inRun(events: events),
            projectLimited: projectLimited)
    }

    public func isOn(_ name: String) -> Bool { !disabled.contains(name) }

    public func load() async {
        guard let client, phase == .idle else { return }
        phase = .loading
        do {
            servers = try await client.mcpServers(McpServersRequest(projectRoot: projectRoot))
                .servers
            disabled = Set(try await client.runTools(RunToolsRequest(runId: runId)).disabledMcp)
            confirmed = disabled
            phase = .loaded
        } catch {
            phase = .failed
        }
    }

    /// Saves one switch. The switch moves at once; saves go one after another, each with the
    /// latest choice, so two quick switches both stay. A refusal puts the switches back
    /// to what the daemon holds and says so.
    public func set(_ name: String, on: Bool) async {
        guard client != nil, runActive else { return }
        var next = disabled
        if on { next.remove(name) } else { next.insert(name) }
        guard next != disabled else { return }
        disabled = next
        guard !saving else { return }
        saving = true
        defer { saving = false }
        while let client {
            let target = disabled
            do {
                let reply = try await client.runTools(
                    RunToolsRequest(runId: runId, disabledMcp: target.sorted()))
                confirmed = Set(reply.disabledMcp)
                pendingRestart = true
                message = nil
            } catch {
                disabled = confirmed
                message = RunToolsText.saveFailed
                return
            }
            if disabled == target { return }
        }
    }

    /// The button: asks once before anything stops.
    public func requestRestart() {
        guard runActive, !isRestarting else { return }
        confirmingRestart = true
    }

    /// Stops the agent, waiting for the real stop, and resumes the same conversation (the
    /// daemon's resume of the run), which reads the saved choice. The page then opens the new
    /// run. If the resume fails the run stays stopped and the message says so.
    public func restart() async {
        guard let client, runActive, !isRestarting else { return }
        confirmingRestart = false
        isRestarting = true
        defer { isRestarting = false }
        let stopped: RunSummary
        do {
            stopped = try await client.stopRunAndWait(runId)
        } catch {
            message = RunToolsText.restartFailed
            return
        }
        runActive = false
        do {
            let newRun = try await client.resumeRun(stopped)
            restartedAs = newRun
            pendingRestart = false
            message = nil
            onRestarted?(newRun)
        } catch {
            message = RunToolsText.stoppedOnly
        }
    }
}
