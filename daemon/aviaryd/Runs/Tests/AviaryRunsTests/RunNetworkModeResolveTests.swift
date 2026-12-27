import AviaryConfig
import AviaryKit
import Foundation
import Testing

@testable import AviaryRuns

/// An open network comes from `run.network.mode` or `--net open`,
/// not only from a profile. The frozen configuration, which the run record stores, holds the
/// mode while the profile stays `strict`. Every file lives in a temporary home.
@Suite struct RunNetworkModeResolveTests {
    private func frozen(global: String, net: NetworkMode?) async throws -> FrozenRunConfig {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(
            "aviary-net-home-\(UUID().uuidString)", isDirectory: true)
        let root = home.appendingPathComponent(ConfigRoot.folderName, isDirectory: true)
        let project = root.appendingPathComponent("projects/work-a1b2c3", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let work = home.appendingPathComponent("work", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let folder = work.resolvingSymlinksInPath().path
        try "schema: 1\nkind: Global\n\(global)".write(
            to: root.appendingPathComponent(ConfigRoot.fileName), atomically: true,
            encoding: .utf8)
        try
            "schema: 1\nkind: Project\nproject:\n  id: work-a1b2c3\n  name: work\n  path: \(folder)\n"
            .write(
                to: project.appendingPathComponent(ConfigRoot.fileName), atomically: true,
                encoding: .utf8)
        let loader = ConfigLoader(
            homeDirectory: home.path, fileSystem: LocalConfigFileSystem(),
            physicalMemory: 16 << 30, clock: { Date(timeIntervalSince1970: 0) })
        let snapshot = loader.load()
        try #require(snapshot.isValid, "\(snapshot.renderedDiagnostics())")
        let resolver = LiveRunConfigResolver(
            snapshot: { loader.load() }, resolver: RunConfigResolver(physicalMemory: 16 << 30),
            memoryLimit: 16 << 30)
        var request = StartRunRequest(
            agentId: "claude-code", projectRoot: folder, workingFolder: folder,
            environment: [:], arguments: [])
        request.networkMode = net
        return try await resolver.resolve(request, projectFolder: folder)
    }

    @Test func theConfigurationModeOpenWithoutAProfileIsOpen() async throws {
        let config = try await frozen(global: "run:\n  network:\n    mode: open\n", net: nil)
        #expect(config.networkMode == .open)
        #expect(config.profile == "open-network")
    }

    @Test func theRunFlagNetOpenIsOpen() async throws {
        let config = try await frozen(global: "", net: .open)
        #expect(config.networkMode == .open)
        #expect(config.profile == "open-network")
    }

    /// With neither, the run takes the built-in default, open.
    @Test func neitherIsOpen() async throws {
        let config = try await frozen(global: "", net: nil)
        #expect(config.networkMode == .open)
        #expect(config.profile == "open-network")
    }

    /// Security negative test: a stored mode or profile is kept; the new default does not
    /// open a configuration that names the allowlist or strict.
    @Test func aStoredAllowlistOrStrictIsKept() async throws {
        let mode = try await frozen(global: "run:\n  network:\n    mode: allowlist\n", net: nil)
        #expect(mode.networkMode == .allowlist)
        let strict = try await frozen(global: "run:\n  profile: strict\n", net: nil)
        #expect(strict.networkMode == .allowlist)
        #expect(strict.profile == "strict")
        let blocked = try await frozen(global: "run:\n  network:\n    mode: blocked\n", net: nil)
        #expect(blocked.networkMode == .blocked)
    }
}
