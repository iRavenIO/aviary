import AviaryKit
import Foundation

/// What the fake daemon keeps for the MCP methods (point 19, task J10).
struct McpFake {
    /// What `mcpServers` answers.
    var reply = McpServersReply(servers: [])
    /// Project folders `mcpServers` and `setMcpServerWay` answer with `notFound`.
    var unknownProjects: Set<String> = []
    /// When set, `setMcpServerWay` answers with this error.
    var setError: AviaryError?
    var listed: [McpServersRequest] = []
    var sets: [SetMcpServerWayRequest] = []
}

extension FakeDaemon {
    private static let noProject = AviaryError(
        .notFound, message: "No project is recorded for this folder.")

    func answerMcpServers(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let decoded = try! XPCEnvelope.decode(McpServersRequest.self, from: request)
        let (answer, unknown) = mcp.withLock { fake in
            fake.listed.append(decoded)
            return (fake.reply, fake.unknownProjects)
        }
        if let root = decoded.projectRoot, unknown.contains(root) {
            reply(nil, try! XPCEnvelope.encode(Self.noProject))
            return
        }
        reply(try! XPCEnvelope.encode(answer), nil)
    }

    func answerSetMcpServerWay(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let decoded = try! XPCEnvelope.decode(SetMcpServerWayRequest.self, from: request)
        let failure = mcp.withLock { fake -> AviaryError? in
            fake.sets.append(decoded)
            if let root = decoded.projectRoot, fake.unknownProjects.contains(root) {
                return Self.noProject
            }
            return fake.setError
        }
        if let failure {
            reply(nil, try! XPCEnvelope.encode(failure))
        } else {
            reply(try! XPCEnvelope.encode(McpServerWayDone()), nil)
        }
    }
}
