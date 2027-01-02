import AviaryKit
import AviaryStorage
import Foundation
import Testing

@testable import aviaryd

// The Changes methods of the daemon API. The service is a fake: these tests check
// the XPC boundary only. Nothing reads or changes the real `~/.aviary` or data folder.

/// A fake Changes service. It records every request that reaches it.
final class FakeChanges: ChangeManaging {
    let calls = Shared<[String]>([])

    private func record(_ name: String) { calls.withLock { $0.append(name) } }

    static let summary = ChangeSetSummary(
        changeSet: ChangeSet(
            id: "cs-1", runId: RunID(generator: ULIDGenerator()), checkpointN: 1,
            state: .pending, createdAt: 1),
        total: 1)

    func changeSets(run: RunID) async throws(AviaryError) -> [ChangeSetSummary] {
        record("changeSets")
        return [Self.summary]
    }
    func changeSet(_ request: ChangeSetRequest) async throws(AviaryError) -> ChangeSetPage {
        record("changeSet")
        return ChangeSetPage(summary: Self.summary, rows: [])
    }
    func apply(_ request: ApplyChangesRequest) async throws(AviaryError) -> ApplyResult {
        record("apply")
        return ApplyResult(applyId: "ap-1", status: .applied)
    }
    func discard(_ request: ChangeSetRef) async throws(AviaryError) -> ChangeSetSummary {
        record("discard")
        return Self.summary
    }
    func undo(_ request: ApplyRef) async throws(AviaryError) -> ApplyResult {
        record("undo")
        return ApplyResult(applyId: request.applyId, status: .undone)
    }
    func fileDiff(_ request: FileDiffRequest) async throws(AviaryError) -> FileDiffReply {
        record("fileDiff")
        return FileDiffReply(path: request.path, hunks: [])
    }
    func resumeApply(_ request: ResumeApplyRequest) async throws(AviaryError) -> ApplyResult {
        record("resumeApply")
        return ApplyResult(applyId: request.applyId, status: .applied)
    }
    func fileHistory(_ request: FileHistoryRequest) async throws(AviaryError) -> FileHistoryReply {
        record("fileHistory")
        return FileHistoryReply(versions: [])
    }
    func deleteRun(_ request: DeleteRunRequest) async throws(AviaryError) -> DeleteRunReply {
        record("deleteRun")
        return DeleteRunReply(runId: request.runId)
    }
    func runDiskUse(_ run: RunID) async throws(AviaryError) -> RunDiskUseReply {
        record("runDiskUse")
        return RunDiskUseReply(
            runId: run.rawValue, diskBytes: 12, diskApparentBytes: 4400, measuredAt: 1)
    }
    func fileVersionDiff(_ request: FileVersionDiffRequest) async throws(AviaryError)
        -> FileDiffReply
    {
        record("fileVersionDiff")
        return FileDiffReply(path: request.path, hunks: [])
    }
}

private func ask<T: Decodable & Sendable>(
    _ type: T.Type, _ call: (@escaping @Sendable (Data?, Data?) -> Void) -> Void
) async -> Result<T, AviaryError> {
    let data: (Data?, Data?) = await withCheckedContinuation { continuation in
        call { payload, error in continuation.resume(returning: (payload, error)) }
    }
    do {
        return .success(try XPCEnvelope.decodeReply(T.self, payload: data.0, error: data.1))
    } catch {
        return .failure(error)
    }
}

private func code<T>(_ result: Result<T, AviaryError>) -> AviaryError.Code? {
    if case .failure(let error) = result { return error.code }
    return nil
}

@Suite struct ChangeAPITests {
    private func api(
        _ changes: FakeChanges, _ fixture: ServeFixture, state: ServeState = ServeState()
    )
        -> DaemonAPI
    {
        var services = fixture.services
        services.changes = changes
        return DaemonAPI(services: services, state: state)
    }

    private func encode<T: Encodable>(_ value: T) -> Data { try! XPCEnvelope.encode(value) }

    private let run = RunID(generator: ULIDGenerator()).rawValue
    private let set = "0b5c1d3e-0000-4000-8000-000000000001"

    @Test func everyGoodRequestReachesTheService() async throws {
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let changes = FakeChanges()
        let api = api(changes, fixture)
        _ = try await ask([ChangeSetSummary].self) { api.changeSets(runId: run, reply: $0) }.get()
        _ = try await ask(ChangeSetPage.self) {
            api.changeSet(
                request: encode(ChangeSetRequest(runId: run, changeSetId: set, after: "a/b")),
                reply: $0)
        }.get()
        _ = try await ask(ApplyResult.self) {
            api.apply(
                request: encode(
                    ApplyChangesRequest(
                        runId: run, changeSetId: set, selections: ["a/b", "/base64:AAEC"],
                        resolutions: ["a/b": .keepBoth])), reply: $0)
        }.get()
        _ = try await ask(ChangeSetSummary.self) {
            api.discard(request: encode(ChangeSetRef(runId: run, changeSetId: set)), reply: $0)
        }.get()
        _ = try await ask(ApplyResult.self) {
            api.undo(request: encode(ApplyRef(runId: run, applyId: set)), reply: $0)
        }.get()
        _ = try await ask(FileDiffReply.self) {
            api.fileDiff(request: encode(FileDiffRequest(runId: run, path: "a/b")), reply: $0)
        }.get()
        _ = try await ask(ApplyResult.self) {
            api.resumeApply(
                request: encode(ResumeApplyRequest(runId: run, applyId: set, choice: .undo)),
                reply: $0)
        }.get()
        _ = try await ask(FileHistoryReply.self) {
            api.fileHistory(request: encode(FileHistoryRequest(runId: run, path: "a/b")), reply: $0)
        }.get()
        _ = try await ask(FileDiffReply.self) {
            api.fileVersionDiff(
                request: encode(FileVersionDiffRequest(runId: run, path: "a/b", seq: 1)),
                reply: $0)
        }.get()
        _ = try await ask(DeleteRunReply.self) {
            api.deleteRun(
                request: encode(DeleteRunRequest(runId: run, authorization: form)), reply: $0)
        }.get()
        #expect(
            changes.calls.withLock { $0 }
                == [
                    "changeSets", "changeSet", "apply", "discard", "undo", "fileDiff",
                    "resumeApply", "fileHistory", "fileVersionDiff", "deleteRun",
                ])
    }

    /// Security negative test: an id that is not of the daemon's form is answered as unknown
    /// and never reaches the service, and the error does not echo it.
    @Test func aMalformedIdNeverReachesTheService() async throws {
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let changes = FakeChanges()
        let api = api(changes, fixture)
        let hostile = "../../etc\u{0}" + String(repeating: "A", count: 300)
        let r1 = await ask([ChangeSetSummary].self) { api.changeSets(runId: hostile, reply: $0) }
        #expect(code(r1) == .notFound)
        if case .failure(let error) = r1 {
            #expect(!error.message.contains(String(repeating: "A", count: 50)))
        }
        for bad in ["", "CS-UPPER", "a/b", "x\u{202E}", String(repeating: "a", count: 129)] {
            let page = await ask(ChangeSetPage.self) {
                api.changeSet(
                    request: encode(ChangeSetRequest(runId: run, changeSetId: bad)), reply: $0)
            }
            #expect(code(page) == .notFound, "\(bad)")
            let undo = await ask(ApplyResult.self) {
                api.undo(request: encode(ApplyRef(runId: run, applyId: bad)), reply: $0)
            }
            #expect(code(undo) == .notFound, "\(bad)")
            let resume = await ask(ApplyResult.self) {
                api.resumeApply(
                    request: encode(ResumeApplyRequest(runId: run, applyId: bad, choice: .finish)),
                    reply: $0)
            }
            #expect(code(resume) == .notFound, "\(bad)")
        }
        let badRun = await ask(ChangeSetSummary.self) {
            api.discard(
                request: encode(ChangeSetRef(runId: "run_nope", changeSetId: set)), reply: $0)
        }
        #expect(code(badRun) == .notFound)
        #expect(changes.calls.withLock { $0 }.isEmpty)
    }

    /// The live change set id `live-<run id>` that the daemon makes
    /// during a run reaches the service for `changeSet`, `apply` and `discard`.
    @Test func theLiveChangeSetIdReachesTheService() async throws {
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let changes = FakeChanges()
        let api = api(changes, fixture)
        let live = "live-" + run
        _ = try await ask(ChangeSetPage.self) {
            api.changeSet(
                request: encode(ChangeSetRequest(runId: run, changeSetId: live)), reply: $0)
        }.get()
        _ = try await ask(ApplyResult.self) {
            api.apply(
                request: encode(
                    ApplyChangesRequest(runId: run, changeSetId: live, selections: ["a"])),
                reply: $0)
        }.get()
        _ = try await ask(ChangeSetSummary.self) {
            api.discard(request: encode(ChangeSetRef(runId: run, changeSetId: live)), reply: $0)
        }.get()
        #expect(changes.calls.withLock { $0 } == ["changeSet", "apply", "discard"])
    }

    /// Security negative test: only `live-` followed by the request's own run id in the
    /// daemon's canonical form is accepted. Every other shape near it is answered as unknown,
    /// is not echoed and never reaches the service.
    @Test func aHostileLiveIdNeverReachesTheService() async throws {
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let changes = FakeChanges()
        let api = api(changes, fixture)
        let other = RunID(generator: ULIDGenerator()).rawValue
        let hostile = [
            "live-", "live-../x", "live-run_", "live-run_nope",
            "live-run_" + String(repeating: "A", count: 300),
            "live-" + run + "\u{0}", "live-" + run + "/x", "live-" + run + "-",
            "live-" + run.lowercased(),
            "live-" + run.replacingOccurrences(of: "run_", with: "img_"),
            "live-" + other, "live--" + run, "live" + run, "LIVE-" + run, "lives-" + run,
            "x-live-" + run, " live-" + run, "live-" + run + " ", run,
        ]
        for bad in hostile {
            let page = await ask(ChangeSetPage.self) {
                api.changeSet(
                    request: encode(ChangeSetRequest(runId: run, changeSetId: bad)), reply: $0)
            }
            #expect(code(page) == .notFound, "\(bad)")
            if case .failure(let error) = page { #expect(!error.message.contains(run), "\(bad)") }
            let apply = await ask(ApplyResult.self) {
                api.apply(
                    request: encode(
                        ApplyChangesRequest(runId: run, changeSetId: bad, selections: ["a"])),
                    reply: $0)
            }
            #expect(code(apply) == .notFound, "\(bad)")
            let discard = await ask(ChangeSetSummary.self) {
                api.discard(request: encode(ChangeSetRef(runId: run, changeSetId: bad)), reply: $0)
            }
            #expect(code(discard) == .notFound, "\(bad)")
            // A live form is never an apply id.
            let undo = await ask(ApplyResult.self) {
                api.undo(request: encode(ApplyRef(runId: run, applyId: "live-" + run)), reply: $0)
            }
            #expect(code(undo) == .notFound)
        }
        // The Kelvin sign is canonically equal to `K`; it must not pass for the run's own id.
        let kRun = "run_01" + String(repeating: "K", count: 24)
        #expect(RunID(rawValue: kRun) != nil)
        let kelvin = "live-" + kRun.replacingOccurrences(of: "K", with: "\u{212A}")
        let page = await ask(ChangeSetPage.self) {
            api.changeSet(
                request: encode(ChangeSetRequest(runId: kRun, changeSetId: kelvin)), reply: $0)
        }
        #expect(code(page) == .notFound)
        #expect(changes.calls.withLock { $0 }.isEmpty)
    }

    /// Security negative test: an absolute path, a path with NUL, an empty or an over-long
    /// path never reaches the service, as a selection, a choice or a diff path.
    @Test func aClientPathThatIsNotARowPathNeverReachesTheService() async throws {
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let changes = FakeChanges()
        let api = api(changes, fixture)
        let bad = [
            "/etc/passwd", "/Users/x/.ssh/id_rsa", "a\u{0}b", "",
            String(repeating: "a", count: 4097),
        ]
        for path in bad {
            let apply = await ask(ApplyResult.self) {
                api.apply(
                    request: encode(
                        ApplyChangesRequest(runId: run, changeSetId: set, selections: [path])),
                    reply: $0)
            }
            #expect(code(apply) == .invalidState)
            let choice = await ask(ApplyResult.self) {
                api.apply(
                    request: encode(
                        ApplyChangesRequest(
                            runId: run, changeSetId: set, selections: ["a"],
                            resolutions: [path: .keepMine])),
                    reply: $0)
            }
            #expect(code(choice) == .invalidState)
            let diff = await ask(FileDiffReply.self) {
                api.fileDiff(request: encode(FileDiffRequest(runId: run, path: path)), reply: $0)
            }
            #expect(code(diff) == .invalidState)
            let page = await ask(ChangeSetPage.self) {
                api.changeSet(
                    request: encode(ChangeSetRequest(runId: run, changeSetId: set, after: path)),
                    reply: $0)
            }
            #expect(code(page) == .invalidState)
        }
        #expect(changes.calls.withLock { $0 }.isEmpty)
    }

    /// Security negative test: the history methods refuse a bad run id, a hostile path, a
    /// version number out of range and an oversized request before the service sees them.
    @Test func historyRequestsThatAreNotWellFormedNeverReachTheService() async throws {
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let changes = FakeChanges()
        let api = api(changes, fixture)
        let bad = [
            "/etc/passwd", "a\u{0}b", "", String(repeating: "a", count: 4097),
            "/base64:AAEC", "a/../b", "a\u{600}/../b", "a//b",
        ]
        for path in bad {
            let history = await ask(FileHistoryReply.self) {
                api.fileHistory(
                    request: encode(FileHistoryRequest(runId: run, path: path)), reply: $0)
            }
            #expect(code(history) == .invalidState)
            let diff = await ask(FileDiffReply.self) {
                api.fileVersionDiff(
                    request: encode(FileVersionDiffRequest(runId: run, path: path, seq: 1)),
                    reply: $0)
            }
            #expect(code(diff) == .invalidState)
        }
        for seq in [0, -1, FileVersionStore.maxVersions + 1, Int.max] {
            let diff = await ask(FileDiffReply.self) {
                api.fileVersionDiff(
                    request: encode(FileVersionDiffRequest(runId: run, path: "a", seq: seq)),
                    reply: $0)
            }
            #expect(code(diff) == .notFound, "\(seq)")
        }
        let hostile = "../../etc\u{0}" + String(repeating: "A", count: 300)
        let h1 = await ask(FileHistoryReply.self) {
            api.fileHistory(request: encode(FileHistoryRequest(runId: hostile)), reply: $0)
        }
        #expect(code(h1) == .notFound)
        let h2 = await ask(FileDiffReply.self) {
            api.fileVersionDiff(
                request: encode(FileVersionDiffRequest(runId: hostile, path: "a", seq: 1)),
                reply: $0)
        }
        #expect(code(h2) == .notFound)
        let big = Data(count: DaemonAPI.Limit.requestBytes + 1)
        let h3 = await ask(FileHistoryReply.self) { api.fileHistory(request: big, reply: $0) }
        #expect(code(h3) == .invalidState)
        let h4 = await ask(FileDiffReply.self) { api.fileVersionDiff(request: big, reply: $0) }
        #expect(code(h4) == .invalidState)
        #expect(changes.calls.withLock { $0 }.isEmpty)
    }

    /// A run whose end still cannot be stored loses nothing.
    @Test func aDeleteFirstStoresTheEndOfTheRun() async throws {
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let changes = FakeChanges()
        let runs = FakeRuns()
        var services = fixture.services
        services.changes = changes
        services.runs = runs
        let api = DaemonAPI(services: services, state: ServeState())
        let form = Data(count: 32)
        for error in [AviaryError(.internal, message: "The disk is full."), nil] {
            runs.settleError.withLock { $0 = error }
            let reply = await ask(DeleteRunReply.self) {
                api.deleteRun(
                    request: encode(DeleteRunRequest(runId: run, authorization: form)), reply: $0)
            }
            #expect(code(reply) == error?.code)
            #expect(changes.calls.withLock { $0 } == (error == nil ? ["deleteRun"] : []))
            #expect(runs.deletes.withLock { $0.count } == (error == nil ? 1 : 0))
        }
    }

    /// Security negative test: a run id that is not of the daemon's form, a path,
    /// a lower-case form of a real id and an oversized request never reach the service.
    @Test func deleteRunRefusesHostileIdsBeforeTheService() async throws {
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let changes = FakeChanges()
        let api = api(changes, fixture)
        let hostile = [
            "", "../../etc", "run_../../x", "/etc/passwd", run + "/../..", run.lowercased(),
            run + "\u{0}", "run_" + String(repeating: "A", count: 300), "unknown", ".",
            "runs/" + run,
        ]
        for id in hostile {
            let reply = await ask(DeleteRunReply.self) {
                api.deleteRun(request: encode(DeleteRunRequest(runId: id)), reply: $0)
            }
            #expect(code(reply) == .notFound, "\(id.prefix(20))")
        }
        let big = Data(count: DaemonAPI.Limit.requestBytes + 1)
        let tooBig = await ask(DeleteRunReply.self) { api.deleteRun(request: big, reply: $0) }
        #expect(code(tooBig) == .invalidState)
        #expect(changes.calls.withLock { $0 }.isEmpty)
    }

    /// While the lock is open a delete carries no form; the service asks the lock.
    @Test func aDeleteWithoutAFormReachesTheService() async throws {
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let changes = FakeChanges()
        let api = api(changes, fixture)
        _ = try await ask(DeleteRunReply.self) {
            api.deleteRun(request: encode(DeleteRunRequest(runId: run)), reply: $0)
        }.get()
        #expect(changes.calls.withLock { $0 } == ["deleteRun"])
    }

    /// Security negative test: a delete with an external form that is not 32 bytes long never
    /// reaches the service.
    @Test func deleteRunRefusesAFormOfAnotherLengthBeforeTheService() async throws {
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let changes = FakeChanges()
        let api = api(changes, fixture)
        for authorization in [Data(), Data(count: 31), Data(count: 33), Data(count: 64)] {
            let reply = await ask(DeleteRunReply.self) {
                api.deleteRun(
                    request: encode(DeleteRunRequest(runId: run, authorization: authorization)),
                    reply: $0)
            }
            #expect(code(reply) == .invalidState)
        }
        #expect(changes.calls.withLock { $0 }.isEmpty)
    }

    /// Security negative test: `runDiskUse` refuses an id the daemon never made
    /// as an unknown run before the service; a well-formed id reaches it.
    @Test func runDiskUseRefusesHostileIdsBeforeTheService() async throws {
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let changes = FakeChanges()
        let api = api(changes, fixture)
        let hostile = [
            "", "../../etc", "run_../../x", "/etc/passwd", run + "/../..", run.lowercased(),
            run + "\u{0}", "run_" + String(repeating: "A", count: 300), "unknown", ".",
            "runs/" + run,
        ]
        for id in hostile {
            let reply = await ask(RunDiskUseReply.self) { api.runDiskUse(runId: id, reply: $0) }
            #expect(code(reply) == .notFound, "\(id.prefix(20))")
        }
        #expect(changes.calls.withLock { $0 }.isEmpty)
        let good = await ask(RunDiskUseReply.self) { api.runDiskUse(runId: run, reply: $0) }
        #expect((try? good.get())?.diskBytes == 12)
        #expect(changes.calls.withLock { $0 } == ["runDiskUse"])
    }

    /// Security negative test: requests over the limits are refused before they are decoded
    /// in full or reach the service.
    @Test func oversizedRequestsAreRefused() async throws {
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let changes = FakeChanges()
        let api = api(changes, fixture)
        let big = Data(count: DaemonAPI.Limit.requestBytes + 1)
        let page = await ask(ChangeSetPage.self) { api.changeSet(request: big, reply: $0) }
        #expect(code(page) == .invalidState)
        let many = ApplyChangesRequest(
            runId: run, changeSetId: set,
            selections: (0...ChangeRequests.maxSelections).map { "f\($0)" })
        let apply = await ask(ApplyResult.self) { api.apply(request: encode(many), reply: $0) }
        #expect(code(apply) == .invalidState)
        let limit = await ask(ChangeSetPage.self) {
            api.changeSet(
                request: encode(ChangeSetRequest(runId: run, changeSetId: set, limit: 5001)),
                reply: $0)
        }
        #expect(code(limit) == .invalidState)
        #expect(changes.calls.withLock { $0 }.isEmpty)
    }

    @Test func writesAreRefusedWhileTheDaemonStops() async throws {
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let changes = FakeChanges()
        let state = ServeState()
        state.beginStop()
        let api = api(changes, fixture, state: state)
        let apply = await ask(ApplyResult.self) {
            api.apply(
                request: encode(
                    ApplyChangesRequest(runId: run, changeSetId: set, selections: ["a"])),
                reply: $0)
        }
        #expect(code(apply) != nil)
        #expect(changes.calls.withLock { $0 }.isEmpty)
    }

    /// A delete is refused while the daemon stops, so a shutdown can't cut it
    /// between the commit and the removal of the run folder.
    @Test func aDeleteIsRefusedWhileTheDaemonStops() async throws {
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let changes = FakeChanges()
        let state = ServeState()
        state.beginStop()
        let api = api(changes, fixture, state: state)
        let delete = await ask(DeleteRunReply.self) {
            api.deleteRun(
                request: encode(DeleteRunRequest(runId: run, authorization: form)), reply: $0)
        }
        #expect(code(delete) == AviaryError.daemonStopping.code)
        #expect(changes.calls.withLock { $0 }.isEmpty)
    }

    @Test func theDefaultServiceAnswersNotAvailable() async throws {
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let api = DaemonAPI(services: fixture.services, state: ServeState())
        let result = await ask([ChangeSetSummary].self) { api.changeSets(runId: run, reply: $0) }
        #expect(code(result) == .invalidState)
    }
}

/// A 32-byte external form; the fake service does not check it.
private let form = Data(repeating: 0x5A, count: 32)
