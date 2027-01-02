import AviaryKit
import CryptoKit
import Foundation
import Synchronization

extension FakeDaemon {
    /// The fake daemon wrote three seals and skipped one run.
    func resealLog(reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let made = XPCEnvelope.reply(
            Result<ResealLogReply, AviaryError>.success(
                ResealLogReply(
                    sealed: 3,
                    skipped: [ResealSkip(runId: "run-bad", reason: "history changed: missing")])))
        reply(made.payload, made.error)
    }

    /// One real P-384 key, and one entry whose `keyId` is not its key's.
    func logKeys(reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let good = SealVerifyingKey(p384: FakeSealKeys.p384.publicKey)
        let other = SealVerifyingKey(p384: P384.Signing.PrivateKey().publicKey)
        var forged = LogKeysReply([other]).keys[0]
        forged.keyId = "sha384:" + String(repeating: "0", count: 96)
        let made = XPCEnvelope.reply(
            Result<LogKeysReply, AviaryError>.success(
                LogKeysReply(
                    keys: LogKeysReply([good, FakeLogRun.mlDsa.verifyingKey]).keys + [forged])))
        reply(made.payload, made.error)
    }
}

/// The fixed key of the fake daemon.
enum FakeSealKeys {
    static let p384 = P384.Signing.PrivateKey()
    static var keyId: String { SealVerifyingKey(p384: p384.publicKey).keyId }
}

/// What the fake daemon says about the local log (L5-B).
struct LogFake {
    /// Change one stored record, so its hash no longer matches.
    var tamper = false
    /// The run is live.
    var live = false
    /// The second record lost its stored bytes.
    var dropBytes = false
    /// There are no runs, and the installation log has an entry that does not give its hash.
    var brokenInstallNoRuns = false
    /// The reply for a run, in place of the fake's own.
    var custom: ExportRunReply?
    /// The requests `exportRun` was given.
    var exportRequests: [ExportRunRequest] = []
    var noted: [NoteExportRequest] = []
}

/// A clean ended run with real seals, for `exportRun` (L5-B).
enum FakeLogRun {
    static let device = "0192f0c4-7b3a-7c1e-8a52-3f1d9e4b6a10"
    static let runId = "run_01HZ0000000000000000000000"
    static let t0: Int64 = 1_766_000_000_000_000
    static let mlDsa = MLDSA87SealSigner(try! MLDSA87.PrivateKey())
    static let p384 = P384SealSigner(FakeSealKeys.p384)

    static func event(
        _ seq: Int, at seconds: Int64, _ marker: String?, summary: String = "e"
    ) -> Event {
        var attrs: [String: RecordJSON]?
        if let marker {
            var made: [String: RecordJSON] = ["marker": .string(marker)]
            if marker == "start" { made["state"] = .string("running") }
            if marker == "end" { made["state"] = .string("completed") }
            attrs = made
        }
        return Event(
            runId: RunID(rawValue: runId)!, id: seq, ts: t0 + seconds * 1_000_000,
            kind: .lifecycle, source: .hostVM, trust: .host, summary: summary, status: .ok,
            attrs: attrs.map { .object($0) })
    }

    static func reply(
        tamper: Bool, live: Bool = false, only: String? = nil, secondSummary: String = "e"
    ) throws -> ExportRunReply {
        var previous: String?
        var records: [ExportRecord] = []
        let marks: [String?] = ["start", nil, "heartbeat", "end"]
        for (index, mark) in marks.enumerated() {
            var made = event(
                index + 1, at: Int64(index) * 50, mark, summary: index == 1 ? secondSummary : "e")
            let bytes = try CanonicalEvent.bytes(
                of: made, deviceId: device, eventId: UUID().uuidString.lowercased(),
                prevHash: previous, blobDigests: [:])
            made.prevHash = previous
            made.hash = CanonicalEvent.hash(bytes)
            previous = made.hash
            var stored = bytes
            if tamper, index == 1 {
                stored = Data(
                    String(decoding: bytes, as: UTF8.self).replacingOccurrences(
                        of: "\"e\"", with: "\"x\""
                    ).utf8)
            }
            records.append(ExportRecord(bytes: stored, hash: made.hash, columns: made))
        }
        let seal = try Seal.make(
            SealBody(
                deviceId: device, scope: .run, runId: runId, head: previous ?? "",
                seq: Int64(records.count), ts: t0),
            signers: [mlDsa, p384])
        let key = [mlDsa.verifyingKey, p384.verifyingKey]
        return ExportRunReply(
            runId: only == nil ? runId : "", deviceId: device, live: live, now: t0 + 1_000_000_000,
            records: only == nil ? records : [], seals: [seal], installLog: [],
            existingRuns: [runId], keys: LogKeysReply(key))
    }
}

extension FakeDaemon {
    func exportRun(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let (tamper, live, drop, broken) = logFake.withLock {
            ($0.tamper, $0.live, $0.dropBytes, $0.brokenInstallNoRuns)
        }
        let asked = try? XPCEnvelope.decode(ExportRunRequest.self, from: request)
        logFake.withLock { state in if let asked { state.exportRequests.append(asked) } }
        var built =
            (try? FakeLogRun.reply(
                tamper: tamper, live: live, only: asked?.runId == nil ? "ids" : nil))
            ?? ExportRunReply(
                runId: "", deviceId: "", live: false, now: 0, records: [], seals: [],
                installLog: [], existingRuns: [], keys: LogKeysReply(keys: []))
        if asked?.runId != nil, let custom = logFake.withLock({ $0.custom }) { built = custom }
        if drop, built.records.count > 1 { built.records[1].bytes = nil }
        if broken {
            built.existingRuns = []
            built.installLog = [
                ExportInstallEntry(
                    id: 1, kind: "loss", runId: nil, ts: 1, body: Data("{}".utf8),
                    hash: "sha384:" + String(repeating: "1", count: 96),
                    prevHash: "sha384:" + String(repeating: "0", count: 96))
            ]
        }
        let made = XPCEnvelope.reply(Result<ExportRunReply, AviaryError>.success(built))
        reply(made.payload, made.error)
    }

    func noteExport(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let asked = try? XPCEnvelope.decode(NoteExportRequest.self, from: request)
        logFake.withLock { state in if let asked { state.noted.append(asked) } }
        let made = XPCEnvelope.reply(
            Result<NoteExportReply, AviaryError>.success(NoteExportReply(entryId: 7)))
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
