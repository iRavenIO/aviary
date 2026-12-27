import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

/// A daemon that answers the MCP calls with what the test gives it and records the calls.
final class FakeMcpClient: McpServersClient, @unchecked Sendable {
    private let lock = NSLock()
    private var replies: [Result<McpServersReply, AviaryError>] = []
    private var lists: [McpServersRequest] = []
    private var sets: [SetMcpServerWayRequest] = []
    private var setError: AviaryError?

    func queue(_ reply: McpServersReply) { lock.withLock { replies.append(.success(reply)) } }
    func fail(_ error: AviaryError) { lock.withLock { replies.append(.failure(error)) } }
    func refuseSet(_ error: AviaryError) { lock.withLock { setError = error } }
    var listRequests: [McpServersRequest] { lock.withLock { lists } }
    var setRequests: [SetMcpServerWayRequest] { lock.withLock { sets } }

    func mcpServers(_ request: McpServersRequest) async throws -> McpServersReply {
        let next: Result<McpServersReply, AviaryError> = lock.withLock {
            lists.append(request)
            return replies.isEmpty ? .success(McpServersReply(servers: [])) : replies.removeFirst()
        }
        return try next.get()
    }

    func setMcpServerWay(_ request: SetMcpServerWayRequest) async throws {
        let error: AviaryError? = lock.withLock {
            sets.append(request)
            return setError
        }
        if let error { throw error }
    }
}

@MainActor
struct ContextPageModelTests {
    static let reply = McpServersReply(
        servers: [
            McpServerRow(
                name: "github", source: .claudeUser, transport: .http, way: .connect,
                hosts: ["api.githubcopilot.com"], hasSecret: true),
            McpServerRow(name: "git", source: .claudeUser, transport: .stdio, way: .copy),
            McpServerRow(name: "linear", source: .codexUser, transport: nil, way: nil),
            McpServerRow(name: "docs", source: .project, transport: .sse, way: .off),
        ],
        notes: [
            "The environment of the MCP server git is visible to the agent: GIT_TOKEN, HOME.",
            "For the MCP server git, its arguments are visible to the agent.",
            "For the MCP server github, the query of its URL is visible to the agent.",
            "The MCP server broken of codex-user is left out. Its command is not a string.",
            "The Codex configuration could not be read.",
            "While MCP servers of this Mac are set to copy or connect, the servers of the "
                + "project's .mcp.json are left out; name the ones to keep in run.agent.mcp.allow.",
        ], sources: McpSourceInfo.shipped)

    @Test func rowsComePerSourceInOrder() async {
        let client = FakeMcpClient()
        client.queue(Self.reply)
        let model = ContextPageModel(client: client)
        await model.refresh()
        #expect(model.groups.map(\.source) == [.claudeUser, .codexUser, .project])
        #expect(
            model.groups.map(\.title) == [
                "Claude Code on this Mac", "Codex on this Mac", "The project's .mcp.json",
            ])
        #expect(model.groups[0].servers.map(\.name) == ["github", "git"])
        #expect(model.groups[1].servers.map(\.kindText) == ["unknown"])
        #expect(model.groups[1].servers[0].way == nil)
        #expect(model.groups[2].servers[0].way == .off)
        #expect(model.groups[0].servers[0].hostsText == "api.githubcopilot.com")
        #expect(model.groups[0].servers[0].secretText == "Has a secret. It is never shown.")
        #expect(model.groups[0].servers[1].secretText == nil)
        #expect(!model.isEmpty)
        #expect(model.errorText == nil)
    }

    @Test func notesGoToTheirServerOrSourceAndNameWhatIsVisible() async {
        let client = FakeMcpClient()
        client.queue(Self.reply)
        let model = ContextPageModel(client: client)
        await model.refresh()
        let git = model.groups[0].servers[1]
        #expect(git.notes.count == 2)
        #expect(git.visibleToAgent == ["GIT_TOKEN", "HOME", "arguments"])
        #expect(git.visibleText == "Visible to the agent: GIT_TOKEN, HOME, arguments")
        // A note about "git" does not take the one about "github", and the other way round.
        let github = model.groups[0].servers[0]
        #expect(github.visibleToAgent == ["URL query"])
        #expect(
            model.groups[1].notes == [
                "The MCP server broken of Codex on this Mac is left out. Its command is not a string.",
                "The Codex configuration could not be read.",
            ])
        #expect(model.generalNotes.count == 1)
        #expect(model.generalNotes[0].hasPrefix("While MCP servers of this Mac"))
    }

    @Test func changingAWayWritesItAndLoadsAgain() async {
        let client = FakeMcpClient()
        client.queue(Self.reply)
        client.queue(Self.reply)
        let model = ContextPageModel(client: client)
        await model.refresh()
        let docs = model.groups[2].servers[0]
        await model.setWay(.connect, for: docs)
        #expect(client.setRequests == [SetMcpServerWayRequest(name: "docs", way: .connect)])
        #expect(client.listRequests.count == 2)
        #expect(model.savingId == nil)
        // The same way again writes nothing.
        await model.setWay(.connect, for: model.groups[0].servers[0])
        #expect(client.setRequests.count == 1)
    }

    @Test func aProjectScopeIsSentWithBothCalls() async {
        let client = FakeMcpClient()
        let model = ContextPageModel(client: client)
        client.queue(Self.reply)
        await model.setProject("/Users/x/proj")
        #expect(client.listRequests.last?.projectRoot == "/Users/x/proj")
        await model.setWay(.off, for: model.groups[0].servers[0])
        #expect(client.setRequests.last?.projectRoot == "/Users/x/proj")
        await model.setProject(nil)
        #expect(client.listRequests.last?.projectRoot == nil)
    }

    @Test func aRefusedWayShowsTheDaemonsSentence() async {
        let client = FakeMcpClient()
        client.queue(Self.reply)
        client.refuseSet(AviaryError(.configInvalid, message: "mcp.servers.git.way was not saved."))
        let model = ContextPageModel(client: client)
        await model.refresh()
        await model.setWay(.off, for: model.groups[0].servers[1])
        #expect(model.errorText == "mcp.servers.git.way was not saved.")
        #expect(client.listRequests.count == 1)
    }

    @Test func aFailedListShowsItsReason() async {
        let client = FakeMcpClient()
        client.fail(AviaryError(.notFound, message: "No project is recorded for this folder."))
        let model = ContextPageModel(client: client)
        await model.refresh()
        #expect(model.errorText == "No project is recorded for this folder.")
        #expect(model.groups.isEmpty)
        #expect(model.hasLoaded)
    }

    @Test func noDaemonSaysSo() async {
        let model = ContextPageModel(client: nil)
        await model.refresh()
        #expect(model.errorText != nil)
        #expect(model.isEmpty)
    }

    @Test func anEmptyReplyIsEmpty() async {
        let client = FakeMcpClient()
        client.queue(McpServersReply(servers: [], sources: McpSourceInfo.shipped))
        let model = ContextPageModel(client: client)
        await model.refresh()
        #expect(model.isEmpty)
        #expect(model.groups.count == 3)
    }

    @Test func everyWayHasOneLine() {
        for way in McpWay.allCases {
            #expect(!ContextPageModel.meaning(of: way).contains("\n"))
        }
        #expect(ContextPageModel.meaning(of: .connect).contains("agent-mcp"))
    }
}
