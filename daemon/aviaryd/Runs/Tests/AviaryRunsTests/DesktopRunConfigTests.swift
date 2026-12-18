import AviaryConfig
import AviaryKit
import Foundation
import Testing

@testable import AviaryRuns

/// The Desktop run's start request through the daemon's own configuration check (task D3c, a
/// fault found in a VM run: the allow rules went in as strings, which the schema refuses). No
/// VM is needed to catch this class of fault.
@Suite struct DesktopRunConfigTests {
    private func frozen(_ make: (String) -> StartRunRequest) async throws -> FrozenRunConfig {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(
            "aviary-desktop-cfg-\(UUID().uuidString)", isDirectory: true)
        let root = home.appendingPathComponent(ConfigRoot.folderName, isDirectory: true)
        let project = root.appendingPathComponent("projects/work-a1b2c3", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let work = home.appendingPathComponent("work", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let folder = work.resolvingSymlinksInPath().path
        try "schema: 1\nkind: Global\n".write(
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
        try #require(loader.load().isValid)
        let resolver = LiveRunConfigResolver(
            snapshot: { loader.load() }, resolver: RunConfigResolver(physicalMemory: 16 << 30),
            memoryLimit: 16 << 30)
        return try await resolver.resolve(make(folder), projectFolder: folder)
    }

    @Test func theDesktopRunRequestPassesTheConfigurationCheck() async throws {
        let config = try await frozen { folder in
            var request = DesktopRun.request(roots: [folder])
            request.filesystemMode = .direct
            return request
        }
        #expect(config.allowRuleCount == DesktopRun.allowedHosts.count)
        #expect(config.filesystemMode == .direct)
    }

    /// The command line's `-A host:port` goes the same way.
    @Test func aHostAndPortFromTheRequestPass() async throws {
        let config = try await frozen { folder in
            var request = StartRunRequest(
                agentId: "claude-code", projectRoot: folder, workingFolder: folder,
                environment: [:], arguments: [])
            request.allow = ["example.com", "api.example.com:8443"]
            return request
        }
        #expect(config.allowRuleCount == 2)
    }

    /// Negative: a value that is not a host is still refused by the check, not passed through.
    @Test func aBadHostIsRefused() async throws {
        await #expect(throws: AviaryError.self) {
            _ = try await self.frozen { folder in
                var request = StartRunRequest(
                    agentId: "claude-code", projectRoot: folder, workingFolder: folder,
                    environment: [:], arguments: [])
                request.allow = ["a b\nc: d"]
                return request
            }
        }
    }
}
