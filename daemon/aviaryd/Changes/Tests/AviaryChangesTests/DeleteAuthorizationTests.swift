import AviaryKit
import AviaryStorage
import Foundation
import GRDB
import Security
import Testing

@testable import AviaryChanges

/// A checker for tests: accepts only `granted`, and records what it was asked.
struct FakeDeleteAuthorization: DeleteAuthorizationChecking {
    /// The form a test sends when the person went through the dialog.
    static let granted = Data(repeating: 0xA5, count: 32)

    /// The calls a checker received, as (right, form).
    final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [(String, Data)] = []
        func add(_ call: (String, Data)) { lock.withLock { list.append(call) } }
        var all: [(String, Data)] { lock.withLock { list } }
    }

    let accept: Bool
    let asked: Calls?

    init(accept: Bool = true, asked: Calls? = nil) {
        self.accept = accept
        self.asked = asked
    }

    func holdsRight(_ right: String, form: Data) -> Bool {
        asked?.add((right, form))
        return accept && form == Self.granted
    }
}

extension DeleteRunRequest {
    /// A request that carries the fake checker's granted form.
    static func authorised(_ runId: String) -> DeleteRunRequest {
        DeleteRunRequest(runId: runId, authorization: FakeDeleteAuthorization.granted)
    }
}

/// A delete needs an administrator's authorisation, checked by the daemon
/// before anything changes, and leaves a tombstone in the same transaction as the rows.
@Suite struct DeleteAuthorizationTests {
    private func service(_ f: ServiceFixture, _ checker: FakeDeleteAuthorization) -> ChangeService {
        ChangeService(
            data: f.data, database: f.database, helper: nil, forbidden: [],
            clock: { Date().epochMicroseconds }, faults: ApplyFaults(),
            lock: ActionLock(checker: checker))
    }

    private func state(_ f: ServiceFixture) async throws -> (runs: Int, stones: Int) {
        let run = f.run.rawValue
        return try await f.database.read { db in
            let runs =
                try Int.fetchOne(
                    db, sql: "SELECT COUNT(*) FROM runs WHERE id = ?", arguments: [run]) ?? 0
            let stones = try InstallLog.entries(in: db).filter { $0.kind == .tombstone }.count
            return (runs, stones)
        }
    }

    /// Security negative test: no authorisation, one of the wrong length, and a forged one
    /// the checker refuses are each refused; the run, its folder and the install log stay.
    @Test func aMissingShortOrRefusedAuthorisationDeletesNothing() async throws {
        let f = try await ServiceFixture()
        try await f.changeSet([f.added("x")])
        let run = f.run.rawValue
        let service = service(f, FakeDeleteAuthorization())
        let requests = [
            DeleteRunRequest(runId: run),
            DeleteRunRequest(runId: run, authorization: Data()),
            DeleteRunRequest(runId: run, authorization: Data(repeating: 0xA5, count: 31)),
            DeleteRunRequest(runId: run, authorization: Data(repeating: 0xA5, count: 33)),
            DeleteRunRequest(runId: run, authorization: Data(repeating: 0, count: 32)),
        ]
        for request in requests {
            await expectAviary(.invalidState) { try await service.deleteRun(request) }
        }
        let after = try await state(f)
        #expect(after.runs == 1)
        #expect(after.stones == 0)
        #expect(FileManager.default.fileExists(atPath: f.data.runFolder(f.run).path))
        // A refused delete does not mark the run: it stays usable.
        try await service.refuseDeleting(f.run)
    }

    /// Security negative test: a checker that refuses (the person did not go through the
    /// dialog) refuses even the form a granted reference would have.
    @Test func aRefusingCheckerDeletesNothing() async throws {
        let f = try await ServiceFixture()
        let asked = FakeDeleteAuthorization.Calls()
        let service = service(f, FakeDeleteAuthorization(accept: false, asked: asked))
        await expectAviary(.invalidState) {
            try await service.deleteRun(.authorised(f.run.rawValue))
        }
        #expect(try await state(f) == (1, 0))
        let calls = asked.all
        #expect(calls.count == 1)
        #expect(calls.first?.0 == "system.privilege.admin")
        #expect(calls.first?.1 == FakeDeleteAuthorization.granted)
    }

    /// An accepted authorisation deletes the rows and leaves one tombstone naming the right.
    @Test func anAcceptedAuthorisationDeletesAndLeavesATombstone() async throws {
        let f = try await ServiceFixture()
        try await f.changeSet([f.added("x")])
        let service = service(f, FakeDeleteAuthorization())
        _ = try await service.deleteRun(.authorised(f.run.rawValue))
        #expect(try await state(f) == (0, 1))
        let stone = try await f.database.read { db in
            try InstallLog.entries(in: db).first { $0.kind == .tombstone }
        }
        #expect(stone?.runId == f.run.rawValue)
        let body = try JSONSerialization.jsonObject(with: try #require(stone?.body))
        #expect((body as? [String: Any])?["authorisedBy"] as? String == "system.privilege.admin")
        #expect(try await f.database.read { try InstallLog.verify(in: $0) } == nil)
    }

    /// Security negative test of the real checker: a forged form of 32 zero
    /// bytes, a form of the wrong length, and a reference that never went through the dialog
    /// do not hold the right. No dialog is shown: the check never allows interaction.
    @Test func theSystemCheckerRefusesForgedAndUngrantedForms() throws {
        let checker = SystemDeleteAuthorization()
        let right = DeleteRunRequest.adminRight
        #expect(!checker.holdsRight(right, form: Data(repeating: 0, count: 32)))
        #expect(!checker.holdsRight(right, form: Data(repeating: 0, count: 16)))
        #expect(!checker.holdsRight(right, form: Data()))
        var reference: AuthorizationRef?
        #expect(AuthorizationCreate(nil, nil, [], &reference) == errAuthorizationSuccess)
        let made = try #require(reference)
        defer { AuthorizationFree(made, [.destroyRights]) }
        var external = AuthorizationExternalForm()
        #expect(AuthorizationMakeExternalForm(made, &external) == errAuthorizationSuccess)
        let form = withUnsafeBytes(of: external.bytes) { Data($0) }
        #expect(form.count == 32)
        #expect(!checker.holdsRight(right, form: form))
    }
}
