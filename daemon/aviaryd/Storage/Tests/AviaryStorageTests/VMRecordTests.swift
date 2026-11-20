import AviaryKit
import Foundation
import GRDB
import Testing

@testable import AviaryStorage

@Suite struct VMRecordTests {
    private struct Fixture {
        let home: URL
        let database: AviaryDatabase

        init() throws {
            home = try makeTemporaryHome()
            database = try AviaryDatabase(folder: try DataFolder.open(home: home))
        }

        func remove() async {
            try? await database.close()
            try? FileManager.default.removeItem(at: home)
        }
    }

    private func vm(
        _ id: VMID, state: VMState = .running, kind: VMKind = .run, createdAt: Int64 = 100
    ) -> VM {
        VM(
            id: id, kind: kind, imageId: .base(BaseImageID(generator: ULIDGenerator())),
            guest: .linux, profile: .object(["cpus": .int(2), "memoryMiB": .int(4096)]),
            state: state, runId: RunID(generator: ULIDGenerator()), buildId: "build_x",
            createdAt: createdAt, startedAt: 110, stoppedAt: nil, deleteAfter: nil)
    }

    @Test func vmRoundTripsEveryColumn() async throws {
        let fixture = try Fixture()
        var full = vm("vm-018")
        full.stoppedAt = 130
        full.deleteAfter = 99_999
        let stored = full
        try await fixture.database.write { db in try stored.insert(db) }
        let read = try await fixture.database.read { try $0.vm(id: "vm-018") }
        #expect(read == full)
        await fixture.remove()
    }

    @Test func aVMWithoutProfileOrImageRoundTrips() async throws {
        let fixture = try Fixture()
        let bare = VM(id: "vm-001", kind: .build, guest: .linux, state: .booting, createdAt: 1)
        try await fixture.database.write { db in try bare.insert(db) }
        let read = try await fixture.database.read { try $0.vm(id: "vm-001") }
        #expect(read == bare)
        #expect(read?.profile == nil)
        await fixture.remove()
    }

    @Test func updateChangesStateAndKeepsTimesItWasNotGiven() async throws {
        let fixture = try Fixture()
        let start = vm("vm-002")
        try await fixture.database.write { db in
            try start.insert(db)
            try db.updateVM(id: "vm-002", state: .stopping)
            try db.updateVM(id: "vm-002", state: .stopped, stoppedAt: 500, deleteAfter: 900)
        }
        let read = try await fixture.database.read { try $0.vm(id: "vm-002") }
        #expect(read?.state == .stopped)
        #expect(read?.startedAt == 110, "kept")
        #expect(read?.stoppedAt == 500)
        #expect(read?.deleteAfter == 900)
        await fixture.remove()
    }

    @Test func updatingAMissingVMIsNotFound() async throws {
        let fixture = try Fixture()
        do {
            try await fixture.database.write { try $0.updateVM(id: "vm-404", state: .stopped) }
            Issue.record("no error for a missing VM")
        } catch let error as AviaryError {
            #expect(error.code == .notFound)
        }
        await fixture.remove()
    }

    @Test func queriesFindByStateLeftRunningAndDue() async throws {
        let fixture = try Fixture()
        var kept = vm("vm-003", state: .stopped, createdAt: 3)
        kept.deleteAfter = 1_000
        var notYet = vm("vm-004", state: .stopped, createdAt: 4)
        notYet.deleteAfter = 5_000
        let noDelete = vm("vm-005", state: .stopped, createdAt: 5)
        let stored = [
            vm("vm-001", state: .running, createdAt: 1),
            vm("vm-002", state: .booting, createdAt: 2),
            kept, notYet, noDelete,
        ]
        try await fixture.database.write { db in
            for item in stored { try item.insert(db) }
        }
        let (running, left, due, stopped) = try await fixture.database.read { db in
            (
                try db.vms(in: .running).map(\.id.rawValue),
                try db.vmsLeftRunning().map(\.id.rawValue),
                try db.vmsDue(forDeletionAt: 1_000).map(\.id.rawValue),
                try db.vms(in: .stopped).map(\.id.rawValue)
            )
        }
        #expect(running == ["vm-001"])
        #expect(left == ["vm-001", "vm-002"])
        #expect(due == ["vm-003"])
        #expect(stopped == ["vm-003", "vm-004", "vm-005"])
        await fixture.remove()
    }

    @Test func deleteRemovesTheRow() async throws {
        let fixture = try Fixture()
        try await fixture.database.write { db in
            try self.vm("vm-001").insert(db)
            try db.deleteVM(id: "vm-001")
        }
        #expect(try await fixture.database.read { try $0.vm(id: "vm-001") } == nil)
        await fixture.remove()
    }

    @Test func idsAllocateInOrderAndNeverRepeat() async throws {
        let fixture = try Fixture()
        let allocator = VMIDAllocator(database: fixture.database)
        var seen: [String] = []
        for _ in 0..<5 { seen.append(try await allocator.next().rawValue) }
        #expect(seen == ["vm-001", "vm-002", "vm-003", "vm-004", "vm-005"])

        // Rows come and go; the numbers do not come back.
        try await fixture.database.write { db in
            try self.vm(VMID(rawValue: "vm-005")).insert(db)
            try db.deleteVM(id: "vm-005")
        }
        #expect(try await allocator.next().rawValue == "vm-006")
        await fixture.remove()
    }

    @Test func idsSurviveAReopenedDatabase() async throws {
        let home = try makeTemporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let folder = try DataFolder.open(home: home)
        let first = try AviaryDatabase(folder: folder)
        _ = try await VMIDAllocator(database: first).next()
        _ = try await VMIDAllocator(database: first).next()
        try await first.close()
        let second = try AviaryDatabase(folder: folder)
        #expect(try await VMIDAllocator(database: second).next().rawValue == "vm-003")
        try await second.close()
    }

    @Test func concurrentCallersGetDistinctIds() async throws {
        let fixture = try Fixture()
        let allocator = VMIDAllocator(database: fixture.database)
        let ids = try await withThrowingTaskGroup(of: String.self) { group in
            for _ in 0..<20 { group.addTask { try await allocator.next().rawValue } }
            var all: [String] = []
            for try await id in group { all.append(id) }
            return all
        }
        #expect(Set(ids).count == 20)
        await fixture.remove()
    }

    @Test func aCounterBelowTheHighestRowIsRaised() async throws {
        let fixture = try Fixture()
        try await fixture.database.write { db in
            try self.vm(VMID(rawValue: "vm-041")).insert(db)
        }
        #expect(try await VMIDAllocator(database: fixture.database).next().rawValue == "vm-042")
        await fixture.remove()
    }

    @Test func aDamagedCounterIsAnError() async throws {
        let fixture = try Fixture()
        try await fixture.database.write { db in
            try db.execute(
                sql: "INSERT INTO app_state (key, value) VALUES (?, 'abc')",
                arguments: [VMIDAllocator.counterKey])
        }
        do {
            _ = try await VMIDAllocator(database: fixture.database).next()
            Issue.record("a damaged counter was accepted")
        } catch let error as AviaryError {
            #expect(error.code == .internal)
        }
        await fixture.remove()
    }

    @Test func allocationInsideTheCallersTransactionRollsBackWithIt() async throws {
        struct Cut: Error {}
        let fixture = try Fixture()
        do {
            try await fixture.database.write { db in
                _ = try db.allocateVMID()
                throw Cut()
            }
        } catch is Cut {}
        #expect(try await VMIDAllocator(database: fixture.database).next().rawValue == "vm-001")
        await fixture.remove()
    }
}
