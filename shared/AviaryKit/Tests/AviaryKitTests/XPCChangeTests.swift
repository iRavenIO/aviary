import Foundation
import XCTest

@testable import AviaryKit

// The Changes methods of M4 task 11 on the wire: each one reaches the daemon with its
// arguments and brings back its typed reply, an error comes back as an `AviaryError`, and a
// peer the policy refuses gets none of them.

extension FakeDaemon {
    static let changeSetSummary = ChangeSetSummary(
        changeSet: ChangeSet(
            id: "0b5c1d3e-0000-4000-8000-000000000001", runId: RunID(generator: ULIDGenerator()),
            checkpointN: 1, state: .pending, incomplete: true, createdAt: 7),
        total: 2, warning: ChangeSetWarning.incomplete,
        interrupted: [InterruptedApply(applyId: "ap-1")], undoableApplyId: nil)

    /// The reply for a request that names `runId` "unknown": `notFound`.
    private static func reply<T: Encodable & Sendable>(
        _ runId: String?, _ value: T, _ reply: @escaping @Sendable (Data?, Data?) -> Void
    ) {
        let result: Result<T, AviaryError> =
            runId == nil || runId == "unknown"
            ? .failure(AviaryError(.notFound, message: "This run has no such change set."))
            : .success(value)
        let made = XPCEnvelope.reply(result)
        reply(made.payload, made.error)
    }

    func changeSets(runId: String, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        Self.reply(runId, [Self.changeSetSummary], reply)
    }

    func changeSet(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let decoded = try? XPCEnvelope.decode(ChangeSetRequest.self, from: request)
        let row = Change(
            changesetId: decoded?.changeSetId ?? "", path: "a\u{202E}b", kind: .renamed,
            flags: [.hiddenChars], oldPath: "old\u{200B}")
        Self.reply(
            decoded?.runId,
            ChangeSetPage(
                summary: Self.changeSetSummary, rows: [ChangeRow(change: row)],
                nextAfter: decoded?.after), reply)
    }

    func apply(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let decoded = try? XPCEnvelope.decode(ApplyChangesRequest.self, from: request)
        let rows = (decoded?.selections ?? []).map { path in
            ApplyRowResult(
                path: path, outcome: decoded?.resolutions[path] == .keepMine ? .skipped : .applied,
                decision: .applied)
        }
        Self.reply(
            decoded?.runId,
            ApplyResult(
                applyId: "ap-2", status: .applied, rows: rows,
                kept: [KeptFile(path: "k", reason: "changed since")],
                changeSet: Self.changeSetSummary), reply)
    }

    func discard(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let decoded = try? XPCEnvelope.decode(ChangeSetRef.self, from: request)
        var summary = Self.changeSetSummary
        summary.changeSet.state = ChangeSetState.discarded
        Self.reply(decoded?.runId, summary, reply)
    }

    func undo(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let decoded = try? XPCEnvelope.decode(ApplyRef.self, from: request)
        Self.reply(
            decoded?.runId,
            ApplyResult(applyId: decoded?.applyId ?? "", status: .undone, undoPending: true),
            reply)
    }

    func fileDiff(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let decoded = try? XPCEnvelope.decode(FileDiffRequest.self, from: request)
        let hunk = DiffHunk(
            baseStart: 1, baseLines: 1, headStart: 1, headLines: 1,
            lines: [DiffLine(op: .removed, text: "x"), DiffLine(op: .added, text: "y")])
        Self.reply(
            decoded?.runId,
            FileDiffReply(
                path: decoded?.path ?? "", hunks: [hunk], baseHash: "b", headHash: "h",
                baseSize: 2, headSize: 2), reply)
    }

    func fileHistory(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let decoded = try? XPCEnvelope.decode(FileHistoryRequest.self, from: request)
        Self.reply(
            decoded?.runId,
            FileHistoryReply(
                versions: [
                    FileVersion(
                        path: decoded?.path ?? "all", seq: 1, ts: 5, op: "create", size: 3,
                        stored: true)
                ], truncated: true), reply)
    }

    func deleteRun(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let decoded = try? XPCEnvelope.decode(DeleteRunRequest.self, from: request)
        Self.reply(decoded?.runId, DeleteRunReply(runId: decoded?.runId ?? ""), reply)
    }

    func fileVersionDiff(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let decoded = try? XPCEnvelope.decode(FileVersionDiffRequest.self, from: request)
        Self.reply(
            decoded?.runId,
            FileDiffReply(path: decoded?.path ?? "", hunks: [], baseHash: "b", headHash: "h"),
            reply)
    }

    func resumeApply(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let decoded = try? XPCEnvelope.decode(ResumeApplyRequest.self, from: request)
        Self.reply(
            decoded?.runId,
            ApplyResult(
                applyId: decoded?.applyId ?? "",
                status: decoded?.choice == .finish ? .applied : .undone,
                error: AviaryError(.capacity, message: "full")), reply)
    }
}

final class XPCChangeTests: XCTestCase {
    private func make(
        _ daemon: FakeDaemon, policy: PeerPolicy = .debug()
    ) throws -> (DaemonListener, DaemonConnection) {
        let listener = try DaemonListener(target: .anonymous, policy: policy) { daemon }
        listener.resume()
        return (listener, DaemonConnection(endpoint: listener.endpoint, policy: .debug()))
    }

    private let run = "run_01JDQ0000000000000000000AB"
    private let set = "0b5c1d3e-0000-4000-8000-000000000001"

    func testRoundTripOfEveryChangeMethod() async throws {
        let (listener, connection) = try make(FakeDaemon())
        defer {
            connection.close()
            listener.invalidate()
        }

        let sets = try await connection.changeSets(runId: run)
        XCTAssertEqual(sets, [FakeDaemon.changeSetSummary])

        let page = try await connection.changeSet(
            ChangeSetRequest(runId: run, changeSetId: set, after: "m", limit: 2))
        XCTAssertEqual(page.summary.warning, "The agent's last writes may be missing.")
        XCTAssertEqual(page.nextAfter, "m")
        XCTAssertEqual(page.rows.first?.change.path, "a\u{202E}b")
        XCTAssertEqual(page.rows.first?.displayPath, "a\\u{202E}b")
        XCTAssertEqual(page.rows.first?.displayOldPath, "old\\u{200B}")
        XCTAssertEqual(page.rows.first?.change.changesetId, set)

        let applied = try await connection.apply(
            ApplyChangesRequest(
                runId: run, changeSetId: set, selections: ["a", "b"],
                resolutions: ["b": .keepMine]))
        XCTAssertEqual(applied.status, .applied)
        XCTAssertEqual(applied.rows.map(\.outcome), [.applied, .skipped])
        XCTAssertEqual(applied.kept, [KeptFile(path: "k", reason: "changed since")])

        let discarded = try await connection.discard(ChangeSetRef(runId: run, changeSetId: set))
        XCTAssertEqual(discarded.changeSet.state, .discarded)

        let undone = try await connection.undo(ApplyRef(runId: run, applyId: "ap-2"))
        XCTAssertEqual(undone.applyId, "ap-2")
        XCTAssertEqual(undone.status, .undone)
        XCTAssertTrue(undone.undoPending)

        let diff = try await connection.fileDiff(FileDiffRequest(runId: run, path: "a\u{2066}"))
        XCTAssertEqual(diff.displayPath, "a\\u{2066}")
        XCTAssertEqual(diff.hunks.first?.lines.map(\.op), [.removed, .added])

        let resumed = try await connection.resumeApply(
            ResumeApplyRequest(runId: run, applyId: "ap-1", choice: .finish))
        XCTAssertEqual(resumed.status, .applied)
        XCTAssertEqual(resumed.error?.code, .capacity)
    }

    func testAnErrorComesBackTyped() async throws {
        let (listener, connection) = try make(FakeDaemon())
        defer {
            connection.close()
            listener.invalidate()
        }
        do {
            _ = try await connection.undo(ApplyRef(runId: "unknown", applyId: "ap-1"))
            XCTFail("an unknown run must fail")
        } catch let error as AviaryError {
            XCTAssertEqual(error.code, .notFound)
        }
    }

    /// Security negative test: the listener's peer check covers the Changes methods. The fake
    /// answers every one of them with success, so a failure means the call never reached it.
    func testAPeerThePolicyRefusesReachesNoChangeMethod() async throws {
        let (listener, connection) = try make(FakeDaemon(), policy: .debug(uid: geteuid() &+ 1))
        defer {
            connection.close()
            listener.invalidate()
        }
        let run = run
        let set = set
        let calls: [(String, () async throws -> Void)] = [
            ("changeSets", { _ = try await connection.changeSets(runId: run) }),
            (
                "changeSet",
                {
                    _ = try await connection.changeSet(
                        ChangeSetRequest(runId: run, changeSetId: set))
                }
            ),
            (
                "apply",
                {
                    _ = try await connection.apply(
                        ApplyChangesRequest(runId: run, changeSetId: set, selections: ["a"]))
                }
            ),
            (
                "discard",
                { _ = try await connection.discard(ChangeSetRef(runId: run, changeSetId: set)) }
            ),
            ("undo", { _ = try await connection.undo(ApplyRef(runId: run, applyId: "a")) }),
            (
                "fileDiff",
                { _ = try await connection.fileDiff(FileDiffRequest(runId: run, path: "a")) }
            ),
            (
                "resumeApply",
                {
                    _ = try await connection.resumeApply(
                        ResumeApplyRequest(runId: run, applyId: "a", choice: .undo))
                }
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
    }

    func testTheDisplayFormMarksEveryHiddenCharacter() {
        XCTAssertEqual(ChangePathDisplay.display("a\u{0}b\u{7F}\u{9F}"), "a\\u{0}b\\u{7F}\\u{9F}")
        XCTAssertEqual(
            ChangePathDisplay.display("\u{061C}\u{200F}\u{2060}\u{2069}\u{FEFF}é"),
            "\\u{61C}\\u{200F}\\u{2060}\\u{2069}\\u{FEFF}é")
        XCTAssertEqual(ChangePathDisplay.display("plain/path.txt"), "plain/path.txt")
        XCTAssertEqual(ChangePathDisplay.display("a\\u{202E}b"), "a\\\\u{202E}b")
        XCTAssertNotEqual(
            ChangePathDisplay.display("a\\u{202E}b"), ChangePathDisplay.display("a\u{202E}b"))
    }

    func testFileHistoryMethodsRoundTripAndAnUnknownRunIsNotFound() async throws {
        let (listener, connection) = try make(FakeDaemon())
        defer {
            connection.close()
            listener.invalidate()
        }
        let history = try await connection.fileHistory(FileHistoryRequest(runId: run, path: "a/b"))
        XCTAssertEqual(history.versions.map(\.path), ["a/b"])
        XCTAssertTrue(history.truncated)
        let diff = try await connection.fileVersionDiff(
            FileVersionDiffRequest(runId: run, path: "a/b", seq: 1))
        XCTAssertEqual(diff.path, "a/b")
        do {
            _ = try await connection.fileHistory(FileHistoryRequest(runId: "unknown"))
            XCTFail("an unknown run must be refused")
        } catch let error as AviaryError {
            XCTAssertEqual(error.code, .notFound)
        }
    }

    func testDeleteRunTravelsAndAnUnknownRunIsRefused() async throws {
        let (listener, connection) = try make(FakeDaemon())
        defer {
            connection.close()
            listener.invalidate()
        }
        let reply = try await connection.deleteRun(DeleteRunRequest(runId: run))
        XCTAssertEqual(reply.runId, run)
        do {
            _ = try await connection.deleteRun(DeleteRunRequest(runId: "unknown"))
            XCTFail("an unknown run must be refused")
        } catch let error as AviaryError {
            XCTAssertEqual(error.code, .notFound)
        }
    }

    /// M5 wave 5: the first-seen fields are optional, so a record or reply without them decodes.
    func testFirstSeenIsOptionalOnStatsAndRows() throws {
        let oldStats = Data(
            #"{"added":1,"modified":0,"modeChanged":0,"deleted":0,"renamed":0,"typeChanged":0,"flagged":0,"ignored":0}"#
                .utf8)
        XCTAssertNil(try JSONDecoder().decode(ChangeSetStats.self, from: oldStats).firstSeen)
        let change = Change(changesetId: "c", path: "a.txt", kind: .added)
        let plain = ChangeRow(change: change)
        XCTAssertNil(plain.firstSeenAt)
        let withTime = ChangeRow(change: change, firstSeen: ChangeFirstSeen(ts: 5, turn: 2))
        let back = try JSONDecoder().decode(
            ChangeRow.self, from: try JSONEncoder().encode(withTime))
        XCTAssertEqual(back, withTime)
        XCTAssertEqual(back.firstSeenTurn, 2)
        // A row from an older daemon has no such keys.
        var object =
            try JSONSerialization.jsonObject(with: try JSONEncoder().encode(plain))
            as! [String: Any]
        object["firstSeenAt"] = nil
        object["firstSeenTurn"] = nil
        let old = try JSONDecoder().decode(
            ChangeRow.self, from: try JSONSerialization.data(withJSONObject: object))
        XCTAssertNil(old.firstSeenAt)
        XCTAssertTrue(
            ChangeSet(
                id: "l", runId: RunID(generator: ULIDGenerator()), checkpointN: 0,
                state: .pending, createdAt: 1
            ).isLive)
    }

    /// Amendment C68 (XPC 31): the live apply fields are optional. A request and a summary of
    /// XPC 30, without them, still decode, and the fields travel when set.
    func testLiveApplyFieldsAreOptional() throws {
        let oldRequest = Data(
            #"{"runId":"r","changeSetId":"c","selections":["a.txt"],"resolutions":{}}"#.utf8)
        let request = try JSONDecoder().decode(ApplyChangesRequest.self, from: oldRequest)
        XCTAssertNil(request.liveTurn)
        XCTAssertEqual(request.selections, ["a.txt"])
        let withTurn = ApplyChangesRequest(
            runId: "r", changeSetId: "c", selections: ["a.txt"], liveTurn: 4)
        let encoded = try JSONEncoder().encode(withTurn)
        XCTAssertEqual(
            try JSONDecoder().decode(ApplyChangesRequest.self, from: encoded).liveTurn, 4)

        let set = ChangeSet(
            id: "l", runId: RunID(generator: ULIDGenerator()), checkpointN: 0, state: .pending,
            createdAt: 1)
        let summary = ChangeSetSummary(
            changeSet: set, total: 1, applicableLive: true, liveTurn: 3)
        let back = try JSONDecoder().decode(
            ChangeSetSummary.self, from: try JSONEncoder().encode(summary))
        XCTAssertEqual(back, summary)
        var object =
            try JSONSerialization.jsonObject(with: try JSONEncoder().encode(summary))
            as! [String: Any]
        object["applicableLive"] = nil
        object["liveTurn"] = nil
        let old = try JSONDecoder().decode(
            ChangeSetSummary.self, from: try JSONSerialization.data(withJSONObject: object))
        XCTAssertNil(old.applicableLive)
        XCTAssertNil(old.liveTurn)
    }
}
