import AviaryKit
import Foundation

// The tools given to a run's agent. The person switches MCP
// servers off for one run; the choice is kept in a file of its own and read when the agent
// starts again (a resume of the run), where it narrows `run.agent.mcp.allow` and the Mac
// servers' ways. It never changes a run that is going.

/// Where the per-run choice lives.
public protocol RunToolStoring: Sendable {
    /// The MCP servers switched off for `run`; empty when none, or when the file is unusable.
    func disabledMcp(run: String) -> [String]
    /// Saves the choice. An empty list removes it.
    func save(run: String, disabledMcp: [String]) throws(AviaryError)
}

/// The default: no choice is ever kept.
public struct NoRunTools: RunToolStoring {
    public init() {}
    public func disabledMcp(run: String) -> [String] { [] }
    public func save(run: String, disabledMcp: [String]) throws(AviaryError) {}
}

/// One small JSON file per run in `directory`: `{"disabledMcp":[...]}`.
public struct FileRunToolStore: RunToolStoring {
    private struct Body: Codable { var disabledMcp: [String] }

    public let directory: String

    public init(directory: String) { self.directory = directory }

    private func path(_ run: String) -> String? {
        // The run id is the file's name, so only the daemon's own spelling is accepted.
        guard RunID(rawValue: run) != nil,
            run.utf8.allSatisfy({ $0.isASCIIAlphanumeric || $0 == 0x5F })
        else { return nil }
        return directory + "/" + run + ".json"
    }

    public func disabledMcp(run: String) -> [String] {
        guard let file = path(run), let data = FileManager.default.contents(atPath: file),
            let body = try? JSONDecoder().decode(Body.self, from: data)
        else { return [] }
        let names = body.disabledMcp.filter(ProjectSettingLimits.isMcpServerName)
        return Array(Set(names).sorted().prefix(RunToolsLimits.maxNames))
    }

    public func save(run: String, disabledMcp: [String]) throws(AviaryError) {
        guard let file = path(run) else {
            throw AviaryError(.invalidState, message: "The tool choice is not valid.")
        }
        let manager = FileManager.default
        do {
            if disabledMcp.isEmpty {
                try? manager.removeItem(atPath: file)
                return
            }
            try manager.createDirectory(
                atPath: directory, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            let data = try JSONEncoder().encode(Body(disabledMcp: disabledMcp.sorted()))
            guard
                manager.createFile(
                    atPath: file, contents: data, attributes: [.posixPermissions: 0o600])
            else { throw CocoaError(.fileWriteUnknown) }
        } catch {
            throw AviaryError(.internal, message: "The tool choice could not be saved.")
        }
    }
}

extension UInt8 {
    fileprivate var isASCIIAlphanumeric: Bool {
        (0x30...0x39).contains(self) || (0x41...0x5A).contains(self) || (0x61...0x7A).contains(self)
    }
}

public enum RunToolChoice {
    /// `allow` and `ways` of a run with `disabled` servers switched off. A switch only narrows:
    /// - A Mac server that is switched off gets the way `off`.
    /// - A project server (`.mcp.json`) leaves the allow list only when `allow` is set. With
    ///   no allow list the agent gets no MCP file from Aviary and loads project servers only
    ///   after its own approval, so building a list here would give it servers it never
    ///   approved. The switch then changes nothing, and the app does not offer it.
    /// - It never throws: an unreadable `.mcp.json` leaves the allow list as it was.
    public static func apply(
        disabled: [String], allow: [String]?, ways: [String: McpWay]
    ) -> (allow: [String]?, ways: [String: McpWay]) {
        guard !disabled.isEmpty else { return (allow, ways) }
        let off = Set(disabled)
        var ways = ways
        for name in off where ways[name] != nil { ways[name] = McpWay.off }
        return (allow.map { $0.filter { !off.contains($0) } }, ways)
    }
}
