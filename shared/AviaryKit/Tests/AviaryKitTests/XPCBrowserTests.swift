import Foundation
import XCTest

@testable import AviaryKit

/// The browser calls of protocol 46 on the fake daemon: each echoes its run id, and the
/// frames call gives one picture after sequence 0 and none after it.
extension FakeDaemon {
    private static func answer<T: Encodable>(
        _ value: T?, _ reply: @escaping @Sendable (Data?, Data?) -> Void
    ) {
        let result: Result<T, AviaryError> =
            value.map { .success($0) }
            ?? .failure(AviaryError(.invalidState, message: "The request is not valid."))
        let made = XPCEnvelope.reply(result)
        reply(made.payload, made.error)
    }

    private static func done<R: Decodable & Sendable>(
        _ type: R.Type, _ request: Data, _ runId: (R) -> String,
        _ reply: @escaping @Sendable (Data?, Data?) -> Void
    ) {
        let decoded = try? XPCEnvelope.decode(type, from: request)
        answer(decoded.map { BrowserDoneReply(runId: runId($0)) }, reply)
    }

    func browserState(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let decoded = try? XPCEnvelope.decode(BrowserStateRequest.self, from: request)
        Self.answer(
            decoded.map {
                BrowserStateReply(
                    runId: $0.runId, supported: true, connected: true,
                    tabs: [
                        BrowserTabRow(
                            id: "T1", title: "iRaven", url: "https://iraven.io/", loading: false,
                            openerId: "")
                    ], agentTarget: "T1", viewed: "T1",
                    downloads: [
                        BrowserDownloadRow(
                            id: "d1", name: "a.zip", bytes: 3, total: 3, state: .completed)
                    ], locked: true, frameSeq: 4)
            }, reply)
    }

    func browserWatch(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        Self.done(BrowserWatchRequest.self, request, \.runId, reply)
    }

    func browserFrames(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let decoded = try? XPCEnvelope.decode(BrowserFramesRequest.self, from: request)
        Self.answer(
            decoded.map {
                BrowserFramesReply(
                    runId: $0.runId,
                    frame: $0.afterSeq < 4
                        ? BrowserFrameRow(
                            seq: 4, target: "T1", width: 2, height: 1, jpeg: Data([0xFF, 0xD8]))
                        : nil)
            }, reply)
    }

    func browserInput(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        Self.done(BrowserInputRequest.self, request, \.runId, reply)
    }

    func browserAction(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        Self.done(BrowserActionRequest.self, request, \.runId, reply)
    }

    func browserDialogAnswer(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        Self.done(BrowserDialogAnswerRequest.self, request, \.runId, reply)
    }

    func browserLock(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        Self.done(BrowserLockRequest.self, request, \.runId, reply)
    }

    func browserSecret(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        Self.done(BrowserSecretRequest.self, request, \.runId, reply)
    }

    func browserSignIns(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let decoded = try? XPCEnvelope.decode(BrowserSignInsRequest.self, from: request)
        Self.answer(
            decoded.map {
                BrowserSignInsReply(
                    entries: [
                        BrowserSignInEntry(
                            scope: "all", site: "example.com", cookies: 2, passwords: 1)
                    ], keep: $0.keep ?? BrowserKeepTimes())
            }, reply)
    }

    func browserSignInsRemove(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let decoded = try? XPCEnvelope.decode(BrowserSignInsRemoveRequest.self, from: request)
        Self.answer(
            decoded.map { BrowserSignInsRemoveReply(removed: $0.site == nil ? 9 : 1) }, reply)
    }

    func browserFileChooserAnswer(
        request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void
    ) {
        Self.done(BrowserFileChooserAnswerRequest.self, request, \.runId, reply)
    }

    func browserAuthAnswer(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        Self.done(BrowserAuthAnswerRequest.self, request, \.runId, reply)
    }
}

final class XPCBrowserTests: XCTestCase {
    func testBrowserCallsRoundTrip() async throws {
        let daemon = FakeDaemon()
        let listener = try DaemonListener(target: .anonymous, policy: .debug()) { daemon }
        listener.resume()
        let connection = DaemonConnection(endpoint: listener.endpoint, policy: .debug())
        defer {
            connection.close()
            listener.invalidate()
        }
        let state = try await connection.browserState(BrowserStateRequest(runId: "run-9"))
        XCTAssertEqual(state.runId, "run-9")
        XCTAssertEqual(state.tabs.map(\.id), ["T1"])
        XCTAssertEqual(state.downloads.map(\.state), [.completed])
        XCTAssertTrue(state.locked)
        let frame = try await connection.browserFrames(
            BrowserFramesRequest(runId: "run-9", afterSeq: 0))
        XCTAssertEqual(frame.frame?.seq, 4)
        let none = try await connection.browserFrames(
            BrowserFramesRequest(runId: "run-9", afterSeq: 4))
        XCTAssertNil(none.frame)
        var input = BrowserInputRow(target: "T1", kind: .mouse)
        input.event = "mousePressed"
        let sent = try await connection.browserInput(
            BrowserInputRequest(runId: "run-9", input: input))
        XCTAssertEqual(sent.runId, "run-9")
        _ = try await connection.browserWatch(
            BrowserWatchRequest(runId: "run-9", target: "T1", maxWidth: 800, maxHeight: 600))
        _ = try await connection.browserAction(
            BrowserActionRequest(runId: "run-9", kind: .navigate, target: "T1", url: "https://a/"))
        _ = try await connection.browserDialogAnswer(
            BrowserDialogAnswerRequest(runId: "run-9", id: "D1", accept: true))
        let lock = try await connection.browserLock(BrowserLockRequest(runId: "run-9", held: false))
        XCTAssertEqual(lock.runId, "run-9")
        let chosen = try await connection.browserFileChooserAnswer(
            BrowserFileChooserAnswerRequest(
                runId: "run-9", id: "f1", cancel: false, paths: ["/work/a.txt"]))
        XCTAssertEqual(chosen.runId, "run-9")
        let signedIn = try await connection.browserAuthAnswer(
            BrowserAuthAnswerRequest(runId: "run-9", id: "a1", cancel: true))
        XCTAssertEqual(signedIn.runId, "run-9")
        let kept = try await connection.browserSignIns(
            BrowserSignInsRequest(keep: BrowserKeepTimes(projectDays: 7, allDays: nil)))
        XCTAssertEqual(kept.keep.projectDays, 7)
        XCTAssertEqual(kept.entries.first?.kind, "all")
        let wiped = try await connection.browserSignInsRemove(
            BrowserSignInsRemoveRequest(scope: "all", site: "example.com"))
        XCTAssertEqual(wiped.removed, 1)
    }

    /// A start request of an older client has no `browserScope`; the entry's kind
    /// follows its scope id.
    func testBrowserScopeFieldAndEntryKind() throws {
        var request = StartRunRequest(agentId: "a", projectRoot: "/p", workingFolder: "/p")
        XCTAssertNil(request.browserScope)
        request.browserScope = "project"
        let back = try JSONDecoder().decode(
            StartRunRequest.self, from: JSONEncoder().encode(request))
        XCTAssertEqual(back.browserScope, "project")
        XCTAssertEqual(
            BrowserSignInEntry(scope: "run-x1", site: "a", cookies: 1, passwords: 0).kind, "run")
        XCTAssertEqual(
            BrowserSignInEntry(
                scope: "project-0123456789abcdef", site: "a", cookies: 1, passwords: 0
            )
            .kind, "project")
    }

    /// Security: an auth answer request never prints its user or password, so a log line
    /// that interpolates it holds neither.
    func testAuthAnswerRequestHidesCredentials() {
        let request = BrowserAuthAnswerRequest(
            runId: "r", id: "a1", cancel: false, user: "raven-user", password: "pW-9fake")
        var dumped = ""
        dump(request, to: &dumped)
        for text in ["\(request)", String(reflecting: request), dumped] {
            XCTAssertFalse(text.contains("pW-9fake"), text)
            XCTAssertFalse(text.contains("raven-user"), text)
        }
    }

    /// A state reply from an older daemon, without the newer members, still decodes.
    func testStateReplyWithoutPromptsDecodes() throws {
        let json = Data(
            #"{"runId":"r","supported":true,"connected":false,"tabs":[],"agentTarget":"","viewed":"","downloads":[],"locked":false,"frameSeq":0}"#
                .utf8)
        let reply = try JSONDecoder().decode(BrowserStateReply.self, from: json)
        XCTAssertNil(reply.fileChooser)
        XCTAssertNil(reply.auth)
        XCTAssertNil(reply.selection)
    }

    /// An action kind the protocol does not know is refused when decoded, so the daemon never
    /// sends it on.
    func testUnknownActionKindIsRefused() throws {
        let json = Data(#"{"runId":"r","kind":"eval","target":"","url":"","downloadId":""}"#.utf8)
        XCTAssertThrowsError(try JSONDecoder().decode(BrowserActionRequest.self, from: json))
    }
}
