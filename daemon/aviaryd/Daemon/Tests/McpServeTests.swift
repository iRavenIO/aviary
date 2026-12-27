import AviaryConfig
import AviaryImages
import AviaryKit
import AviaryRuns
import Foundation
import Testing

@testable import aviaryd

/// Fixtures only: the home folder
/// is a sandbox, never the person's own.
@Suite struct McpServeTests {
    static let secrets = [
        "FIXTURE_ENV_SECRET_1", "FIXTURE_HEADER_SECRET_2", "FIXTURE_OTHER_SECRET_3",
        "FIXTURE_CODEX_ENV_4", "FIXTURE_CODEX_HEADER_5", "FIXTURE_URL_SECRET_6",
    ]

    static var shipped: [AgentDefinition] {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { url.deleteLastPathComponent() }
        return BaseImageResources(
            bundleContents: url.appendingPathComponent("apps/Aviary", isDirectory: true)
        ).allAgentDefinitions()
    }

    static func fixture(_ name: String) -> URL {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { url.deleteLastPathComponent() }
        return url.appendingPathComponent("tests/fixtures/mcp/\(name)")
    }

    static func request(prompt: String) -> StartRunRequest {
        StartRunRequest(
            agentId: "claude-code", projectRoot: "/Users/test/Projects/web-app",
            workingFolder: "/Users/test/Projects/web-app", columns: 80, rows: 24,
            environment: [:], arguments: [], stdin: .pipe, prompt: RunPrompt(prompt))
    }

    @Test func aPromptTheGuestCannotTakeIsRefused() throws {
        func parse(_ text: String) throws -> StartRunRequest {
            try DaemonAPI.parse(startRequest: XPCEnvelope.encode(Self.request(prompt: text)))
        }
        #expect(try parse("fix the tests").prompt?.text == "fix the tests")
        // A control character, and a text past the prompt's own limit
        // (a text over one argument is split by the daemon, not refused).
        #expect(throws: AviaryError.self) { try parse("a\u{1}b") }
        // Past the limit no `RunPrompt` can be made, so no request carries one.
        #expect(RunPrompt(String(repeating: "a", count: RunPrompt.maxBytes + 1)) == nil)
        #expect(
            Self.request(prompt: String(repeating: "a", count: RunPrompt.maxBytes + 1)).prompt
                == nil)
    }

    @Test func aLongPromptUpToThePromptLimitIsAccepted() throws {
        func parse(_ text: String) throws -> StartRunRequest {
            try DaemonAPI.parse(startRequest: XPCEnvelope.encode(Self.request(prompt: text)))
        }
        let text = String(repeating: "a", count: 2000)
        #expect(try parse(text).prompt?.text == text)
        let largest = String(repeating: "a", count: RunPrompt.maxBytes)
        #expect(try parse(largest).prompt?.text == largest)
    }

    /// On a fresh install there is no Global file, and a way
    /// was refused as "not valid here" because the new file had no header.
    @Test func aWayIsSavedWhenNoGlobalFileExistsYet() async throws {
        let box = try DaemonSandbox()
        let root = ConfigRoot(path: box.sandbox.root)
        try? FileManager.default.removeItem(atPath: root.globalFilePath)
        let store = ConfigStore(
            homeDirectory: box.sandbox.home, root: root, fileSystem: LocalConfigStoreFileSystem(),
            physicalMemory: 16 << 30, clock: { Date() })
        let mcp = LiveMcpServers(
            store: store, root: root, homeDirectory: box.sandbox.home, projectId: { _ in nil },
            definitions: { Self.shipped })
        try await mcp.setWay(SetMcpServerWayRequest(name: "MCP_DOCKER", way: .copy))
        let global = try String(contentsOfFile: root.globalFilePath, encoding: .utf8)
        #expect(global.hasPrefix("schema: 1\nkind: Global\n"))
        #expect(global.contains("MCP_DOCKER"))
        #expect(try await store.read(path: root.globalFilePath).diagnostics.isEmpty)
        // A file of only comments keeps them and gains the header.
        #expect(
            LiveMcpServers.withHeader("# mine\n", global: true)
                == "# mine\nschema: 1\nkind: Global\n")
        #expect(LiveMcpServers.withHeader("", global: false) == "")
    }

    @Test func theListNamesServersAndNeverHoldsASecret() async throws {
        let box = try DaemonSandbox()
        let home = URL(fileURLWithPath: box.sandbox.home)
        let files = FileManager.default
        try files.createDirectory(
            at: home.appendingPathComponent(".codex"), withIntermediateDirectories: true)
        try files.copyItem(
            at: Self.fixture("claude-user.json"), to: home.appendingPathComponent(".claude.json"))
        try files.copyItem(
            at: Self.fixture("codex-config.toml"),
            to: home.appendingPathComponent(".codex/config.toml"))
        let root = ConfigRoot(path: box.sandbox.root)
        let store = ConfigStore(
            homeDirectory: box.sandbox.home, root: root, fileSystem: LocalConfigStoreFileSystem(),
            physicalMemory: 16 << 30, clock: { Date() })
        let mcp = LiveMcpServers(
            store: store, root: root, homeDirectory: box.sandbox.home, projectId: { _ in nil },
            definitions: { Self.shipped })

        try await mcp.setWay(SetMcpServerWayRequest(name: "github", way: .copy))
        try await mcp.setWay(SetMcpServerWayRequest(name: "tracker", way: .copy))
        let reply = try await mcp.servers(McpServersRequest())
        #expect(reply.sources.map(\.source.rawValue) == ["claude-user", "codex-user"])
        #expect(
            reply.sources.map(\.title) == ["Claude Code on this Mac", "Codex on this Mac"])
        #expect(reply.servers.first { $0.name == "github" }?.way == .copy)
        #expect(reply.servers.first { $0.name == "tracker" }?.hasSecret == true)
        #expect(reply.servers.first { $0.name == "remote" }?.way == .off)
        #expect(
            reply.notes.contains {
                $0.contains("visible to the agent") && $0.contains("GITHUB_TOKEN")
            })
        #expect(reply.notes.contains { $0.contains("ftp") })
        // The Mac's MCP servers.
        #expect(reply.notes.contains { $0.contains("github") && $0.contains("its arguments") })
        #expect(reply.notes.contains(RunAgentLaunch.projectLeftOutNote))

        let encoded = String(decoding: try XPCEnvelope.encode(reply), as: UTF8.self)
        let global = try String(contentsOfFile: root.globalFilePath, encoding: .utf8)
        for secret in Self.secrets {
            #expect(!encoded.contains(secret), "the list answer holds \(secret.prefix(14))")
            #expect(!global.contains(secret))
        }
        // A project folder that is not recorded is refused, naming no value.
        await #expect(throws: AviaryError.self) {
            try await mcp.servers(McpServersRequest(projectRoot: "/Users/test/none"))
        }
    }
}
