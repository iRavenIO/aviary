import AviaryKit
import Foundation
import Testing

@testable import AviaryRuns
@testable import aviaryd

/// The XPC calls `desktopRoots` and `setDesktopRoots` (desktop SSH plan, D8, protocol 45).
@Suite struct DesktopRootsAPITests {
    private func api(_ edit: (inout ServeServices) -> Void = { _ in }) throws -> (
        DaemonAPI, ServeFixture
    ) {
        let fixture = try ServeFixture(runs: FakeRuns(order: Shared([])), stored: [])
        var services = fixture.services
        edit(&services)
        return (DaemonAPI(services: services, state: ServeState()), fixture)
    }

    private func read(_ api: DaemonAPI) async -> (Data?, Data?) {
        await withCheckedContinuation { continuation in
            api.desktopRoots { payload, error in continuation.resume(returning: (payload, error)) }
        }
    }

    private func write(_ api: DaemonAPI, _ body: Data) async -> (Data?, Data?) {
        await withCheckedContinuation { continuation in
            api.setDesktopRoots(roots: body) { payload, error in
                continuation.resume(returning: (payload, error))
            }
        }
    }

    @Test func theListIsAnswered() async throws {
        let (api, fixture) = try api {
            $0.desktopRoots = { () throws(AviaryError) -> DesktopRootsReply in
                DesktopRootsReply(roots: ["/a", "/b"], custom: true)
            }
        }
        defer { fixture.remove() }
        let reply = await read(api)
        #expect(reply.1 == nil)
        let decoded = try XPCEnvelope.decode(DesktopRootsReply.self, from: try #require(reply.0))
        #expect(decoded == DesktopRootsReply(roots: ["/a", "/b"], custom: true))
    }

    @Test func theSkippedFoldersAreAnswered() async throws {
        let (api, fixture) = try api {
            $0.desktopRoots = { () throws(AviaryError) -> DesktopRootsReply in
                DesktopRootsReply(
                    roots: ["/a"], custom: false,
                    skipped: [DesktopSkippedFolder(path: "/b", reason: "held")], running: true)
            }
        }
        defer { fixture.remove() }
        let reply = await read(api)
        let decoded = try XPCEnvelope.decode(DesktopRootsReply.self, from: try #require(reply.0))
        #expect(decoded.skipped == [DesktopSkippedFolder(path: "/b", reason: "held")])
        #expect(decoded.running)
    }

    @Test func aSavePassesTheDecodedListOn() async throws {
        let seen = Shared<[String]>([])
        let (api, fixture) = try api {
            $0.setDesktopRoots = { (list: [String]) throws(AviaryError) -> DesktopRootsReply in
                seen.withLock { $0 = list }
                return DesktopRootsReply(roots: list, custom: !list.isEmpty)
            }
        }
        defer { fixture.remove() }
        let reply = await write(api, try XPCEnvelope.encode(["/a", "/c"]))
        #expect(reply.1 == nil)
        #expect(seen.withLock { $0 } == ["/a", "/c"])
        let decoded = try XPCEnvelope.decode(DesktopRootsReply.self, from: try #require(reply.0))
        #expect(decoded.roots == ["/a", "/c"])
    }

    /// Negative: the daemon's refusal reaches the caller with its message and no payload; a body
    /// that is not a list of strings is an error too.
    @Test func aRefusalAndABadBodyGiveErrors() async throws {
        let (api, fixture) = try api {
            $0.setDesktopRoots = { (_: [String]) throws(AviaryError) -> DesktopRootsReply in
                throw AviaryError(.shareRefused, message: "/etc cannot be shared.")
            }
        }
        defer { fixture.remove() }
        let refused = await write(api, try XPCEnvelope.encode(["/etc"]))
        #expect(refused.0 == nil)
        let error = try XPCEnvelope.decode(AviaryError.self, from: try #require(refused.1))
        #expect(error.code == .shareRefused)
        #expect(error.message == "/etc cannot be shared.")
        let bad = await write(api, Data("{\"x\":1}".utf8))
        #expect(bad.0 == nil)
        #expect(bad.1 != nil)
    }

    @Test func withNoDesktopRunTheDefaultsRefuse() async throws {
        let (api, fixture) = try api()
        defer { fixture.remove() }
        let reply = await read(api)
        #expect(reply.0 == nil)
        let error = try XPCEnvelope.decode(AviaryError.self, from: try #require(reply.1))
        #expect(error.code == .invalidState)
    }

    // MARK: The always-writable folders (desktop SSH plan, 9.4)

    @Test func theWritableFoldersAreAnsweredAndOneIsRemoved() async throws {
        let removed = Shared<[String]>([])
        let (api, fixture) = try api {
            $0.desktopRoots = { () throws(AviaryError) -> DesktopRootsReply in
                DesktopRootsReply(roots: ["/a"], custom: true, writable: ["/a/x", "/a/y"])
            }
            $0.removeDesktopWritable = { (path: String) throws(AviaryError) -> DesktopRootsReply in
                removed.withLock { $0.append(path) }
                return DesktopRootsReply(roots: ["/a"], custom: true, writable: ["/a/y"])
            }
        }
        defer { fixture.remove() }
        let listed = await read(api)
        let first = try XPCEnvelope.decode(DesktopRootsReply.self, from: try #require(listed.0))
        #expect(first.writable == ["/a/x", "/a/y"])
        let reply: (Data?, Data?) = await withCheckedContinuation { continuation in
            api.removeDesktopWritable(path: "/a/x") { payload, error in
                continuation.resume(returning: (payload, error))
            }
        }
        #expect(reply.1 == nil)
        let after = try XPCEnvelope.decode(DesktopRootsReply.self, from: try #require(reply.0))
        #expect(after.writable == ["/a/y"])
        #expect(removed.withLock { $0 } == ["/a/x"])
    }

    @Test func aBuildWithNoDesktopRunRefusesTheRemoval() async throws {
        let (api, fixture) = try api()
        defer { fixture.remove() }
        let reply: (Data?, Data?) = await withCheckedContinuation { continuation in
            api.removeDesktopWritable(path: "/a/x") { payload, error in
                continuation.resume(returning: (payload, error))
            }
        }
        #expect(reply.0 == nil)
        #expect(reply.1 != nil)
    }

    @Test func anOlderReplyWithoutWritableDecodes() throws {
        let old = Data(#"{"roots":["/a"],"custom":false}"#.utf8)
        let decoded = try JSONDecoder().decode(DesktopRootsReply.self, from: old)
        #expect(decoded.writable.isEmpty)
    }
}
