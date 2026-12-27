import AviaryKit
import Foundation
import Testing

@testable import aviary

extension RunWorld {
    /// Parses `aviary mcp <arguments>` and runs it against the fake daemon.
    func mcp(_ arguments: [String], reachable: Bool = true) async throws -> Int32 {
        let command = try AviaryCommand.parseAsRoot(["mcp"] + arguments)
        let services = McpServices(launcher: launcher(reachable: reachable))
        switch command {
        case let list as McpCommand.List:
            return await list.perform(in: context, services: services)
        case let set as McpCommand.Set:
            return await set.perform(in: context, services: services)
        default:
            Issue.record("not an mcp command")
            return -1
        }
    }
}

@Suite struct McpCommandTests {
    static let reply = McpServersReply(
        servers: [
            McpServerRow(
                name: "github", source: .claudeUser, transport: .http, way: .connect,
                hosts: ["api.githubcopilot.com"], hasSecret: true),
            McpServerRow(name: "git", source: .codexUser, transport: .stdio, way: .copy),
            McpServerRow(name: "docs", source: .project, transport: nil, way: nil),
        ],
        notes: ["The environment of the MCP server git is visible to the agent: GIT_DIR."],
        sources: McpSourceInfo.shipped)

    // MARK: list

    @Test func listShowsATableForTheProjectOfTheFolder() async throws {
        let world = try RunWorld()
        world.daemon.mcp.withLock { $0.reply = Self.reply }
        let status = try await world.mcp(["list"])
        #expect(status == 0)
        #expect(world.daemon.mcp.withLock { $0.listed.map(\.projectRoot) } == [world.project])
        let out = world.stdout
        #expect(out.contains("Name"))
        #expect(out.contains("Claude Code (Mac)"))
        #expect(out.contains("api.githubcopilot.com"))
        #expect(out.contains("yes, not shown"))
        #expect(out.contains("unknown"))
        #expect(out.contains("Note: The environment of the MCP server git"))
    }

    @Test func listGlobalSendsNoProject() async throws {
        let world = try RunWorld()
        _ = try await world.mcp(["list", "--global"])
        #expect(world.daemon.mcp.withLock { $0.listed.map(\.projectRoot) } == [nil])
        #expect(world.stdout.contains("No MCP servers found."))
    }

    @Test func listFallsBackToGlobalWithoutAProject() async throws {
        let world = try RunWorld()
        world.daemon.mcp.withLock {
            $0.reply = Self.reply
            $0.unknownProjects = [world.project]
        }
        let status = try await world.mcp(["list"])
        #expect(status == 0)
        #expect(
            world.daemon.mcp.withLock { $0.listed.map(\.projectRoot) } == [world.project, nil])
        #expect(world.stdout.contains(McpText.noProject))
    }

    @Test func listJSONHoldsServersAndNotes() async throws {
        let world = try RunWorld()
        world.daemon.mcp.withLock { $0.reply = Self.reply }
        let status = try await world.mcp(["list", "--json"])
        #expect(status == 0)
        let object = try JSONSerialization.jsonObject(with: Data(world.stdout.utf8))
        let dict = try #require(object as? [String: Any])
        #expect((dict["servers"] as? [Any])?.count == 3)
        #expect((dict["notes"] as? [String])?.count == 1)
    }

    @Test func listWithoutTheServiceFails() async throws {
        let world = try RunWorld()
        let status = try await world.mcp(["list"], reachable: false)
        #expect(status != 0)
        #expect(world.daemon.mcp.withLock { $0.listed }.isEmpty)
    }

    // MARK: set

    @Test func setWritesGlobalByDefault() async throws {
        let world = try RunWorld()
        let status = try await world.mcp(["set", "github", "--way", "connect"])
        #expect(status == 0)
        #expect(
            world.daemon.mcp.withLock { $0.sets }
                == [SetMcpServerWayRequest(name: "github", way: .connect)])
        #expect(world.stdout.contains("github is now connect for every project"))
        #expect(world.stdout.contains(McpText.connectHint))
    }

    @Test func setProjectWritesForTheFolder() async throws {
        let world = try RunWorld()
        let status = try await world.mcp(["set", "docs", "--way", "off", "--project"])
        #expect(status == 0)
        #expect(world.daemon.mcp.withLock { $0.sets.first?.projectRoot } == world.project)
        #expect(world.stdout.contains("for this project"))
        #expect(!world.stdout.contains(McpText.connectHint))
    }

    @Test func anUnknownWayIsAUsageError() async throws {
        let world = try RunWorld()
        #expect(throws: (any Error).self) {
            _ = try AviaryCommand.parseAsRoot(["mcp", "set", "github", "--way", "on"])
        }
        #expect(throws: (any Error).self) {
            _ = try AviaryCommand.parseAsRoot(["mcp", "set", "github"])
        }
        #expect(world.daemon.mcp.withLock { $0.sets }.isEmpty)
    }

    @Test func aBadNameIsRefusedBeforeTheDaemon() async throws {
        let world = try RunWorld()
        let status = try await world.mcp(["set", "../x", "--way", "copy"])
        #expect(status == ExitStatus.usage)
        #expect(world.stderr.contains(McpText.badName))
        #expect(world.daemon.mcp.withLock { $0.sets }.isEmpty)
    }

    @Test func aRefusalShowsTheDaemonsSentence() async throws {
        let world = try RunWorld()
        world.daemon.mcp.withLock {
            $0.setError = AviaryError(
                .configInvalid, message: "mcp.servers.git.way was not saved: fix the file.")
        }
        let status = try await world.mcp(["set", "git", "--way", "copy"])
        #expect(status != 0)
        #expect(world.stderr.contains("mcp.servers.git.way was not saved"))
    }

    @Test func setProjectWithoutAProjectSaysSo() async throws {
        let world = try RunWorld()
        world.daemon.mcp.withLock { $0.unknownProjects = [world.project] }
        let status = try await world.mcp(["set", "git", "--way", "copy", "--project"])
        #expect(status != 0)
        #expect(world.stderr.contains("No project is recorded for this folder."))
    }

    @Test func theCommandIsListed() {
        #expect(AviaryCommand.helpMessage().contains("mcp"))
    }
}
