import AviaryConfig
import AviaryKit
import Foundation
import Testing

@testable import AviaryRuns

/// `run.agent.subagents` as the live resolver freezes it,
/// from the Global file and a Project file, in a temporary home (never the real `~/.aviary`).
@Suite struct RunSubagentsSettingTests {
    private static func frozen(global: String?, project: String?) async throws -> Bool {
        try await config(key: "subagents", global: global, project: project).agentSubagents
    }

    /// `run.agent.fold` as frozen.
    private static func fold(global: String?, project: String?) async throws -> String {
        try await config(key: "fold", global: global, project: project).agentFold
    }

    private static func config(key: String, global: String?, project: String?) async throws
        -> FrozenRunConfig
    {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(
            "aviary-subagents-\(UUID().uuidString)", isDirectory: true)
        let root = home.appendingPathComponent(".aviary", isDirectory: true)
        let projectDir = root.appendingPathComponent("projects/app-91c2e0", isDirectory: true)
        try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        func agent(_ value: String?) -> String {
            value.map { "run:\n  agent:\n    \(key): \($0)\n" } ?? ""
        }
        try ("schema: 1\nkind: Global\n" + agent(global)).write(
            to: root.appendingPathComponent("config.yaml"), atomically: true, encoding: .utf8)
        let folder = home.appendingPathComponent("proj").path
        try FileManager.default.createDirectory(
            atPath: folder, withIntermediateDirectories: true)
        try
            ("schema: 1\nkind: Project\nproject:\n  id: app-91c2e0\n  name: app\n  path: \(folder)\n"
            + agent(project)).write(
                to: projectDir.appendingPathComponent("config.yaml"), atomically: true,
                encoding: .utf8)
        let loader = ConfigLoader(
            homeDirectory: home.path, fileSystem: LocalConfigFileSystem(),
            physicalMemory: 16 << 30, clock: { Date(timeIntervalSince1970: 0) })
        let snapshot = try loader.load()
        let resolver = LiveRunConfigResolver(
            snapshot: { snapshot }, resolver: RunConfigResolver(physicalMemory: 16 << 30))
        let request = StartRunRequest(
            agentId: "claude-code", projectRoot: folder, workingFolder: folder,
            environment: [:], arguments: [])
        return try await resolver.resolve(request, projectFolder: folder)
    }

    @Test func notSetIsOn() async throws {
        #expect(try await Self.frozen(global: nil, project: nil))
    }

    @Test func globalFalseIsOff() async throws {
        #expect(try await Self.frozen(global: "false", project: nil) == false)
    }

    @Test func projectTrueOverGlobalFalseIsOn() async throws {
        #expect(try await Self.frozen(global: "false", project: "true"))
        #expect(try await Self.frozen(global: "true", project: "false") == false)
    }

    @Test func theFoldModeIsOffUnlessSetAndTheProjectWins() async throws {
        #expect(try await Self.fold(global: nil, project: nil) == "off")
        #expect(try await Self.fold(global: "rules", project: nil) == "rules")
        #expect(try await Self.fold(global: "rules", project: "model") == "model")
        #expect(try await Self.fold(global: "model", project: "off") == "off")
    }
}
