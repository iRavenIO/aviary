import CryptoKit
import XCTest

@testable import AviaryKit

// `resealLog`: the reply's form on the fake daemon.

extension FakeDaemon {
    func resealLog(reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let made = XPCEnvelope.reply(
            Result<ResealLogReply, AviaryError>.success(ResealLogReply(sealed: 3)))
        reply(made.payload, made.error)
    }

    func logKeys(reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let made = XPCEnvelope.reply(
            Result<LogKeysReply, AviaryError>.success(LogKeysReply(keys: [])))
        reply(made.payload, made.error)
    }

    func logMarks(reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let made = XPCEnvelope.reply(
            Result<LogMarksReply, AviaryError>.success(LogMarksReply(state: .held)))
        reply(made.payload, made.error)
    }

    func acceptRestore(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let made = XPCEnvelope.reply(
            Result<LogMarksReply, AviaryError>.failure(
                AviaryError(.invalidState, message: "Not in this test.")))
        reply(made.payload, made.error)
    }

    func sshKey(
        request: Data, passphrase: Data, reply: @escaping @Sendable (Data?, Data?) -> Void
    ) {
        actionLock(request: request, reply: reply)
    }

    func places(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        actionLock(request: request, reply: reply)
    }

    func runFolder(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        actionLock(request: request, reply: reply)
    }

    func actionLock(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let made = XPCEnvelope.reply(
            Result<LogMarksReply, AviaryError>.failure(
                AviaryError(.invalidState, message: "Not in this test.")))
        reply(made.payload, made.error)
    }

    func takeServerPolicy(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        serverPolicy(reply: reply)
    }

    func reportFetchFailure(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        forgetServerPolicy(reply: reply)
    }

    func forgetServerPolicy(reply: @escaping @Sendable (Data?, Data?) -> Void) {
        serverPolicy(reply: reply)
    }

    func serverPolicy(reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let made = XPCEnvelope.reply(
            Result<ServerPolicyReply, AviaryError>.success(ServerPolicyReply()))
        reply(made.payload, made.error)
    }

    func configKeys(reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let made = XPCEnvelope.reply(
            Result<ConfigKeysReply, AviaryError>.success(ConfigKeysReply(rows: [])))
        reply(made.payload, made.error)
    }
}

final class ResealLogTypesTests: XCTestCase {
    func testTheReplyRoundTrips() throws {
        let data = try XPCEnvelope.encode(ResealLogReply(sealed: 4))
        XCTAssertEqual(try XPCEnvelope.decode(ResealLogReply.self, from: data).sealed, 4)
    }

    func testSkippedRunsRoundTrip() throws {
        let reply = ResealLogReply(
            sealed: 1, skipped: [ResealSkip(runId: "r", reason: "x")], installSkipped: "y")
        let data = try XPCEnvelope.encode(reply)
        XCTAssertEqual(try XPCEnvelope.decode(ResealLogReply.self, from: data), reply)
    }

    func testTrustedKeysKeepGoodKeys() throws {
        let key = SealVerifyingKey(p384: P384.Signing.PrivateKey().publicKey)
        let trusted = LogKeysReply([key]).trustedKeys()
        XCTAssertEqual(trusted.map(\.keyId), [key.keyId])
    }

    // Security negative: a reply entry that names another key's id, an unknown alg or
    // bytes that are no key is never trusted, so a key cannot be added under a borrowed id.
    func testTrustedKeysDropForgedEntries() throws {
        let real = SealVerifyingKey(p384: P384.Signing.PrivateKey().publicKey)
        let other = SealVerifyingKey(p384: P384.Signing.PrivateKey().publicKey)
        var borrowed = LogKeysReply([other]).keys[0]
        borrowed.keyId = real.keyId
        var unknown = LogKeysReply([real]).keys[0]
        unknown.alg = "rsa-1024"
        var junk = LogKeysReply([real]).keys[0]
        junk.publicKey = Data([1, 2, 3]).base64EncodedString()
        XCTAssertTrue(LogKeysReply(keys: [borrowed, unknown, junk]).trustedKeys().isEmpty)
    }
}

extension FakeDaemon {
    func exportRun(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let made = XPCEnvelope.reply(
            Result<ExportRunReply, AviaryError>.success(
                ExportRunReply(
                    runId: "r", deviceId: "d", live: false, now: 1, records: [], seals: [],
                    installLog: [], existingRuns: [], keys: LogKeysReply(keys: []))))
        reply(made.payload, made.error)
    }

    func noteExport(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let made = XPCEnvelope.reply(
            Result<NoteExportReply, AviaryError>.success(NoteExportReply(entryId: 1)))
        reply(made.payload, made.error)
    }
}

final class ExportRunTypesTests: XCTestCase {
    func testTheReplyAndRequestsRoundTrip() throws {
        let event = Event(
            runId: RunID(rawValue: "run_01HZ0000000000000000000000")!, id: 1, ts: 5,
            kind: .lifecycle, source: .hostVM, trust: .host, summary: "s", status: .ok)
        let reply = ExportRunReply(
            runId: "r", deviceId: "d", live: true, now: 9,
            records: [ExportRecord(bytes: Data([1]), hash: "h", columns: event)],
            seals: [Data([2])],
            installLog: [
                ExportInstallEntry(
                    id: 1, kind: "export", runId: "r", ts: 3, body: Data([3]), hash: "h",
                    prevHash: "p")
            ],
            existingRuns: ["r"], keys: LogKeysReply(keys: []), untrustedKeys: ["k"],
            keysNote: "n")
        let data = try XPCEnvelope.encode(reply)
        XCTAssertEqual(try XPCEnvelope.decode(ExportRunReply.self, from: data), reply)
        let ask = try XPCEnvelope.encode(ExportRunRequest(runId: nil))
        XCTAssertNil(try XPCEnvelope.decode(ExportRunRequest.self, from: ask).runId)
        let note = NoteExportRequest(runId: "r", fileSha384: "sha384:00")
        XCTAssertEqual(
            try XPCEnvelope.decode(NoteExportRequest.self, from: try XPCEnvelope.encode(note)),
            note)
    }
}
