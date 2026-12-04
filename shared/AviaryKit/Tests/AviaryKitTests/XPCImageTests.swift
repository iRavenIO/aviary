import Foundation
import XCTest

@testable import AviaryKit

// The image methods of M2b ruling T14 on the wire: each one reaches the daemon with its
// arguments and brings back its typed reply, and a peer the policy refuses gets none of them.

/// The last image request each fake daemon got. An extension cannot hold a stored property.
private let imageRequests = LockedBox<[ObjectIdentifier: ImageRequest]>([:])

/// The last image request of one fake daemon.
struct ImageRequestRecord {
    let owner: ObjectIdentifier
    func set(_ request: ImageRequest?) {
        imageRequests.set(
            imageRequests.get().merging([owner: request].compactMapValues { $0 }) { $1 })
    }
    func get() -> ImageRequest? { imageRequests.get()[owner] }
    /// Forgets a request a daemon at the same address left behind.
    func clear() { imageRequests.set(imageRequests.get().filter { $0.key != owner }) }
}

extension FakeDaemon {
    var imageRequest: ImageRequestRecord { ImageRequestRecord(owner: ObjectIdentifier(self)) }

    static let build = BuildSummary(
        id: "build_01JDQ0000000000000000000AB", kind: .project, projectId: "p-abc123",
        agentId: "claude-code", trigger: .manual, state: .running, startedAt: 7)

    static let status = ImageStatusReply(
        projectId: "p-abc123", agentId: "claude-code", status: .building,
        current: ImageSummary(kind: .project, agentId: "claude-code", version: 2, status: .ready),
        currentImageId: "img_01JDQ0000000000000000000AB", inUse: 1,
        outdatedReasons: ["the configuration changed"], activeBuild: build,
        runAction: "use version 2")

    func imageStatus(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let decoded = try? XPCEnvelope.decode(ImageRequest.self, from: request)
        imageRequest.set(decoded)
        let r = XPCEnvelope.reply(Result<ImageStatusReply, AviaryError>.success(Self.status))
        reply(r.payload, r.error)
    }

    func buildImage(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let decoded = try? XPCEnvelope.decode(ImageRequest.self, from: request)
        imageRequest.set(decoded)
        let r = XPCEnvelope.reply(
            Result<BuildStartReply, AviaryError>.success(
                BuildStartReply(build: Self.build, joined: true)))
        reply(r.payload, r.error)
    }

    func buildBase(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        var base = Self.build
        base.kind = .base
        base.projectId = nil
        if let decoded = try? XPCEnvelope.decode(BuildBaseRequest.self, from: request) {
            base.baseDefinition = decoded.baseDefinition
        }
        let r = XPCEnvelope.reply(
            Result<BuildStartReply, AviaryError>.success(
                BuildStartReply(build: base, joined: false)))
        reply(r.payload, r.error)
    }

    func cancelBuild(buildId: String, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let result: Result<BuildSummary, AviaryError>
        if buildId == Self.build.id {
            var cancelled = Self.build
            cancelled.state = .cancelled
            result = .success(cancelled)
        } else {
            result = .failure(AviaryError(.notFound, message: "No build with this id exists."))
        }
        let r = XPCEnvelope.reply(result)
        reply(r.payload, r.error)
    }

    func listBuilds(filter: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let r = XPCEnvelope.reply(Result<[BuildSummary], AviaryError>.success([Self.build]))
        reply(r.payload, r.error)
    }

    func readBuildLog(
        buildId: String, offset: Int, reply: @escaping @Sendable (Data?, Data?) -> Void
    ) {
        let bytes = Data("line one\n".utf8)
        let r = XPCEnvelope.reply(
            Result<BuildLogChunk, AviaryError>.success(
                BuildLogChunk(
                    buildId: buildId, bytes: bytes, nextOffset: offset + bytes.count, ended: true)))
        reply(r.payload, r.error)
    }
}

final class XPCImageTests: XCTestCase {
    private func make(
        _ daemon: FakeDaemon, policy: PeerPolicy = .debug()
    ) throws -> (DaemonListener, DaemonConnection) {
        let listener = try DaemonListener(target: .anonymous, policy: policy) { daemon }
        listener.resume()
        return (listener, DaemonConnection(endpoint: listener.endpoint, policy: .debug()))
    }

    func testRoundTripOfEveryImageMethod() async throws {
        let daemon = FakeDaemon()
        daemon.imageRequest.clear()
        let (listener, connection) = try make(daemon)
        defer {
            connection.close()
            listener.invalidate()
        }
        let request = ImageRequest(projectRoot: "/tmp/p", agentId: "claude-code")

        let status = try await connection.imageStatus(request)
        XCTAssertEqual(status, FakeDaemon.status)
        XCTAssertEqual(daemon.imageRequest.get(), request)

        let started = try await connection.buildImage(request)
        XCTAssertEqual(started, BuildStartReply(build: FakeDaemon.build, joined: true))

        let base = try await connection.buildBase(
            BuildBaseRequest(agentId: "claude-code", baseDefinition: "ubuntu-24.04"))
        XCTAssertEqual(base.build?.kind, .base)
        XCTAssertEqual(base.build?.baseDefinition, "ubuntu-24.04")
        XCTAssertFalse(base.joined)

        let cancelled = try await connection.cancelBuild(FakeDaemon.build.id)
        XCTAssertEqual(cancelled.state, .cancelled)
        XCTAssertTrue(cancelled.hasEnded)
        XCTAssertFalse(FakeDaemon.build.hasEnded)

        let builds = try await connection.listBuilds(BuildListRequest(activeOnly: true))
        XCTAssertEqual(builds, [FakeDaemon.build])

        let chunk = try await connection.readBuildLog(FakeDaemon.build.id, offset: 5)
        XCTAssertEqual(chunk.bytes, Data("line one\n".utf8))
        XCTAssertEqual(chunk.nextOffset, 14)
        XCTAssertTrue(chunk.ended)

        do {
            _ = try await connection.cancelBuild("build_01JDQ0000000000000000000ZZ")
            XCTFail("expected notFound")
        } catch {
            XCTAssertEqual((error as? AviaryError)?.code, .notFound)
        }
    }

    func testTheNewTypesKeepTheirNamesOnTheWire() throws {
        let text = String(
            decoding: try XPCEnvelope.encode(
                BuildLogChunk(buildId: "build_x", bytes: Data([0x41]), nextOffset: 1, ended: false)),
            as: UTF8.self)
        for key in ["buildId", "bytes", "nextOffset", "ended"] {
            XCTAssertTrue(text.contains("\"\(key)\""), key)
        }
        XCTAssertEqual(BuildLogChunk.maxBytes, 65_536)
        let filter = try XPCEnvelope.decode(
            BuildListRequest.self, from: XPCEnvelope.encode(BuildListRequest()))
        XCTAssertEqual(filter, BuildListRequest(limit: 50, offset: 0))
    }

    /// Security negative test: the peer check of the listener covers the new methods too. A
    /// client the policy refuses reaches none of them.
    func testAPeerThePolicyRefusesReachesNoImageMethod() async throws {
        let daemon = FakeDaemon()
        daemon.imageRequest.clear()
        let (listener, connection) = try make(daemon, policy: .debug(uid: geteuid() &+ 1))
        defer {
            connection.close()
            listener.invalidate()
        }
        let request = ImageRequest(projectRoot: "/tmp/p", agentId: "claude-code")
        let calls: [(String, () async throws -> Void)] = [
            ("imageStatus", { _ = try await connection.imageStatus(request) }),
            ("buildImage", { _ = try await connection.buildImage(request) }),
            ("buildBase", { _ = try await connection.buildBase(BuildBaseRequest(agentId: "a")) }),
            ("cancelBuild", { _ = try await connection.cancelBuild(FakeDaemon.build.id) }),
            ("listBuilds", { _ = try await connection.listBuilds() }),
            (
                "readBuildLog",
                { _ = try await connection.readBuildLog(FakeDaemon.build.id, offset: 0) }
            ),
        ]
        for (name, call) in calls {
            do {
                try await call()
                XCTFail("\(name) was answered for a refused peer")
            } catch {
                XCTAssertEqual((error as? AviaryError)?.code, .internal, name)
            }
        }
        XCTAssertNil(daemon.imageRequest.get())
    }

    /// Ruling T16, point 1: a reply with no build carries the sentence, and a reply with a build
    /// has none. Both survive the envelope.
    func testNothingBuiltReplyRoundTrips() throws {
        let nothing = BuildStartReply(nothingBuilt: "Version 3 is current. Nothing was built.")
        let back = try XPCEnvelope.decode(
            BuildStartReply.self, from: try XPCEnvelope.encode(nothing))
        XCTAssertEqual(back, nothing)
        XCTAssertNil(back.build)
        XCTAssertFalse(back.joined)
        let started = BuildStartReply(build: FakeDaemon.build, joined: false)
        let again = try XPCEnvelope.decode(
            BuildStartReply.self, from: try XPCEnvelope.encode(started))
        XCTAssertEqual(again.build, FakeDaemon.build)
        XCTAssertNil(again.nothingBuilt)
    }

    /// C-1: `keptForRun` survives the envelope, and a summary without the key (a list, or an
    /// older daemon) decodes with it nil, which a client reads as "not kept".
    func testKeptForRunIsAdditive() throws {
        var kept = FakeDaemon.build
        kept.keptForRun = true
        let back = try XPCEnvelope.decode(BuildSummary.self, from: try XPCEnvelope.encode(kept))
        XCTAssertEqual(back.keptForRun, true)
        let plain = try XPCEnvelope.encode(FakeDaemon.build)
        XCTAssertFalse(String(decoding: plain, as: UTF8.self).contains("keptForRun"))
        XCTAssertNil(try XPCEnvelope.decode(BuildSummary.self, from: plain).keptForRun)
    }

    /// Protocol 15 (ruling K2): the base state rides on an image row and is left out when nil.
    func testBaseStateIsAdditive() throws {
        for state in BaseImageState.allCases {
            let row = ImageSummary(
                kind: .base, agentId: "claude-code", version: 1, status: .ready, baseState: state)
            let read = try XPCEnvelope.decode(
                ImageSummary.self, from: try XPCEnvelope.encode(row))
            XCTAssertEqual(read.baseState, state)
        }
        let plain = try XPCEnvelope.encode(
            ImageSummary(kind: .project, agentId: "claude-code", version: 1, status: .ready))
        XCTAssertFalse(String(decoding: plain, as: UTF8.self).contains("baseState"))
        XCTAssertNil(try XPCEnvelope.decode(ImageSummary.self, from: plain).baseState)
        XCTAssertEqual(ProtocolVersion.current, 16)
    }
}
