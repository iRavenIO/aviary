import AviaryConfig
import AviaryKit
import AviaryRuns
import Foundation

/// The MCP calls of amendment C71 (task J7). The list reads the project's `.mcp.json` and the
/// person's Claude Code and Codex files through `HostMcpReader`, which keeps only names and
/// holds every value as a secret; the way of each server comes from `mcp.servers.<name>.way`,
/// the project's override first, then the Global setting, then `off`.
struct LiveMcpServers: McpServing {
    let store: ConfigStore
    let root: ConfigRoot
    /// The person's home folder. Tests pass a folder of fixtures.
    let homeDirectory: String
    /// The project id of a project folder, or nil when no project is recorded for it.
    let projectId: @Sendable (String) -> String?
    let gate = AsyncGate()

    /// Spec is silent: Claude Code keeps the person's MCP servers in `~/.claude.json` and Codex
    /// in `~/.codex/config.toml` (spike S19, not checked against real files).
    var claudeUserFile: String { homeDirectory + "/.claude.json" }
    var codexFile: String { homeDirectory + "/.codex/config.toml" }

    func servers(_ request: McpServersRequest) async throws(AviaryError) -> McpServersReply {
        var projectPath: String?
        if let folder = request.projectRoot {
            guard let id = projectId(folder) else {
                throw AviaryError(.notFound, message: "No project is recorded for this folder.")
            }
            projectPath = root.projectFilePath(id: id)
        }
        let read = HostMcpReader.read(
            claudeUserFile: claudeUserFile, codexFile: codexFile,
            projectRoot: request.projectRoot)
        let global = await text(root.globalFilePath)
        let project = await projectPath.asyncMap { await text($0) } ?? nil
        var rows: [McpServerRow] = []
        var notes = read.notes
        for entry in read.entries {
            guard rows.count < McpLimits.maxRows else {
                notes.append(
                    "More MCP servers were found than can be listed; the rest are left out.")
                break
            }
            let way =
                Self.way(entry.name, in: project) ?? Self.way(entry.name, in: global) ?? .off
            var hosts: [String] = []
            if let host = entry.host, !entry.isLoopback,
                ProjectSettingLimits.isHostPatternForm(host)
            {
                hosts = [host]
            }
            rows.append(
                McpServerRow(
                    name: entry.name, source: entry.source, transport: entry.transport, way: way,
                    hosts: hosts, hasSecret: entry.hasSecret))
            if way == .copy, entry.transport == .stdio, !entry.env.isEmpty {
                // Decision 8b: the environment of a copied stdio server enters the VM.
                notes.append(
                    "The environment of the MCP server \(entry.name) is "
                        + "\(HostMcpPlanner.visibleNote): " + entry.envKeys.joined(separator: ", ")
                        + ".")
            }
            // Review of group 2, point 4: the arguments of a copied stdio server and the query
            // of a URL enter the VM too. Only their presence is named, never a value.
            var parts: [String] = []
            if way == .copy, entry.transport == .stdio, !entry.args.isEmpty {
                parts.append("its arguments")
            }
            if way != .off, entry.transport != .stdio,
                let url = entry.url, URLComponents(string: url)?.query != nil
            {
                parts.append("the query of its URL")
            }
            if !parts.isEmpty {
                notes.append(
                    "For the MCP server \(entry.name), " + parts.joined(separator: " and ")
                        + " \(parts.count == 1 ? "is" : "are") \(HostMcpPlanner.visibleNote).")
            }
        }
        // Review of group 2, point 1: a run with a Mac server on keeps no project server that
        // run.agent.mcp.allow does not name.
        if rows.contains(where: { $0.way == .copy || $0.way == .connect }) {
            notes.append(RunAgentLaunch.projectLeftOutNote)
        }
        for skip in read.skipped {
            let who =
                skip.name.map { "The MCP server \($0) of \(skip.source.rawValue)" }
                ?? "An MCP server of \(skip.source.rawValue)"
            notes.append("\(who) is left out. \(skip.reason)")
        }
        notes = Array(
            notes.filter { $0.utf8.count <= McpLimits.maxNoteBytes }
                .prefix(McpLimits.maxNotes))
        return McpServersReply(servers: rows, notes: notes)
    }

    func setWay(_ request: SetMcpServerWayRequest) async throws(AviaryError) {
        var path = root.globalFilePath
        if let folder = request.projectRoot {
            guard let id = projectId(folder), let file = root.projectFilePath(id: id) else {
                throw AviaryError(.notFound, message: "No project is recorded for this folder.")
            }
            path = file
        }
        let keys = ["mcp", "servers", request.name, "way"]
        let dotted = keys.joined(separator: ".")
        await gate.acquire()
        defer { gate.release() }
        let file = try await store.read(path: path)
        guard file.diagnostics.isEmpty else {
            throw AviaryError(
                .configInvalid,
                message: "The configuration file has problems, so \(dotted) was not saved. Fix "
                    + "the file first.")
        }
        // A fresh install has no Global file yet: the written file needs its header, or the
        // schema refuses it (owner's test, 6 December 2026).
        let base = Self.withHeader(file.text, global: request.projectRoot == nil)
        let text = try AgentPermissionFile.setting(
            keys: keys, to: .string(request.way.rawValue), in: base, path: path)
        if text == file.text { return }
        let invalid = AviaryError(
            .configInvalid, message: "\(dotted) was not saved: the value is not valid here.")
        guard try await store.validate(path: path, text: text).isEmpty else { throw invalid }
        do {
            _ = try await store.save(path: path, text: text, baseHash: file.hash)
        } catch let error where error.code == .configInvalid {
            throw invalid
        }
    }

    /// `text`, or the header a new Global file starts with when `text` holds nothing. A
    /// project file is written with its header when the project is created, so only the
    /// Global file can be missing.
    static func withHeader(_ text: String, global: Bool) -> String {
        let holdsValues = text.split(whereSeparator: \.isNewline).contains {
            let line = $0.trimmingCharacters(in: .whitespaces)
            return !line.isEmpty && !line.hasPrefix("#")
        }
        guard global, !holdsValues else { return text }
        let separator = text.isEmpty || text.hasSuffix("\n") ? "" : "\n"
        return text + separator + "schema: 1\nkind: Global\n"
    }

    private func text(_ path: String) async -> (text: String, url: URL)? {
        guard let file = try? await store.read(path: path), file.diagnostics.isEmpty else {
            return nil
        }
        return (file.text, URL(fileURLWithPath: path))
    }

    /// The way `mcp.servers.<name>.way` gives in `file`, or nil when the file does not set it.
    static func way(_ name: String, in file: (text: String, url: URL)?) -> McpWay? {
        guard let file,
            let node = AgentPermissionFile.node(
                keys: ["mcp", "servers", name, "way"], in: file.text, url: file.url),
            let text = node.string
        else { return nil }
        return McpWay(rawValue: text)
    }
}

extension Optional {
    fileprivate func asyncMap<T>(_ body: (Wrapped) async -> T) async -> T? {
        guard let self else { return nil }
        return await body(self)
    }
}
