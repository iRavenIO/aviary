import AviaryKit
import Darwin
import Foundation
import GRDB
import Testing

@testable import AviaryStorage

/// Ruling E85: a run's real size is the sum of its files' private bytes, so a clone of a
/// project file costs nothing and a fresh copy costs its full size. Every folder here is a
/// temporary one on the same APFS volume as the system's temporary folder.
@Suite struct RunDiskUseTests {
    private static let size = 20 * 1024 * 1024

    private struct Fixture {
        let home: URL
        let data: DataFolder
        let database: AviaryDatabase
        let run: RunID

        init(state: RunState = .completed) async throws {
            home = try makeTemporaryHome()
            data = try DataFolder.open(home: home)
            database = try AviaryDatabase(folder: data)
            run = RunID(generator: ULIDGenerator())
            let row = Run(
                id: run, projectId: "p-abc123", agentId: "claude-code", state: state,
                cwd: "/work/p", profile: "default", filesystemMode: .isolated,
                guestUser: .agent, networkMode: .allowlist, changeApply: .manual)
            try await database.write { db in
                try db.insertProject(
                    Project(
                        id: "p-abc123", path: "/work/p", name: "p", configValid: true,
                        createdAt: 5))
                try db.insertRun(row)
            }
            try FileManager.default.createDirectory(
                at: workspace, withIntermediateDirectories: true)
        }

        var folder: URL { data.runFolder(run) }
        var workspace: URL { data.workspace(run) }
        var meter: RunDiskMeter { RunDiskMeter(database: database, data: data) }

        func remove() async {
            try? await database.close()
            try? FileManager.default.removeItem(at: home)
        }
    }

    /// Writes `count` bytes that do not compress and are not sparse.
    private static func writeFresh(_ url: URL, count: Int = size) throws {
        var bytes = [UInt8](repeating: 0, count: count)
        var state: UInt32 = 0x1234_5678
        for index in bytes.indices {
            state = state &* 1_664_525 &+ 1_013_904_223
            bytes[index] = UInt8(truncatingIfNeeded: state >> 24)
        }
        try Data(bytes).write(to: url)
    }

    private static func clone(_ from: URL, _ to: URL) throws {
        guard clonefile(from.path, to.path, 0) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    @Test func aFreshCopyMeasuresItsFullSize() async throws {
        let fixture = try await Fixture()
        defer { Task { await fixture.remove() } }
        try Self.writeFresh(fixture.workspace.appendingPathComponent("big.bin"))
        let use = try await fixture.meter.measure(fixture.run)
        #expect(use.bytes >= Int64(Self.size))
        #expect(use.bytes < Int64(Self.size) + 1024 * 1024)
        #expect(use.apparentBytes >= Int64(Self.size))
    }

    @Test func aFileAndItsCloneEachMeasureNoPrivateBytes() async throws {
        let fixture = try await Fixture()
        defer { Task { await fixture.remove() } }
        let original = fixture.workspace.appendingPathComponent("a.bin")
        try Self.writeFresh(original)
        try Self.clone(original, fixture.workspace.appendingPathComponent("b.bin"))
        let use = try await fixture.meter.measure(fixture.run)
        #expect(use.bytes < 1024 * 1024)
        // The allocated sum counts both, which is what Finder shows.
        #expect(use.apparentBytes >= 2 * Int64(Self.size))
    }

    @Test func aLinkToALargeFileOutsideIsNotCounted() async throws {
        let fixture = try await Fixture()
        defer { Task { await fixture.remove() } }
        let outside = fixture.home.appendingPathComponent("outside.bin")
        try Self.writeFresh(outside)
        try FileManager.default.createSymbolicLink(
            at: fixture.workspace.appendingPathComponent("link.bin"),
            withDestinationURL: outside)
        let use = try await fixture.meter.measure(fixture.run)
        #expect(use.bytes < 1024 * 1024)
        #expect(use.apparentBytes < 1024 * 1024)
    }

    @Test func aRunFolderThatIsALinkIsNotFollowed() async throws {
        let fixture = try await Fixture()
        defer { Task { await fixture.remove() } }
        let outside = fixture.home.appendingPathComponent("elsewhere", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try Self.writeFresh(outside.appendingPathComponent("big.bin"))
        try FileManager.default.removeItem(at: fixture.folder)
        try FileManager.default.createSymbolicLink(at: fixture.folder, withDestinationURL: outside)
        let use = try await fixture.meter.measure(fixture.run)
        #expect(use.bytes < 1024 * 1024)
    }

    @Test func aFolderOnAnotherDeviceIsNotEntered() async throws {
        let fixture = try await Fixture()
        defer { Task { await fixture.remove() } }
        try Self.writeFresh(fixture.workspace.appendingPathComponent("big.bin"))
        var info = stat()
        #expect(lstat(fixture.folder.path, &info) == 0)
        // The walk is told the run is on another device, so every folder below differs.
        let use = try RunDiskMeter.measureTree(
            at: fixture.folder.path, device: info.st_dev &+ 1)
        #expect(use.bytes == 0)
        #expect(use.apparentBytes == 0)
        // The same tree on its own device is counted.
        let same = try RunDiskMeter.measureTree(at: fixture.folder.path, device: info.st_dev)
        #expect(same.bytes >= Int64(Self.size))
    }

    @Test func aTreeDeeperThan256StopsWithAnError() async throws {
        let fixture = try await Fixture()
        defer { Task { await fixture.remove() } }
        var deep = fixture.workspace
        for _ in 0..<(RunDiskMeter.maxDepth + 2) {
            deep = deep.appendingPathComponent("d", isDirectory: true)
        }
        try FileManager.default.createDirectory(at: deep, withIntermediateDirectories: true)
        await #expect(throws: AviaryError.self) {
            _ = try await fixture.meter.measure(fixture.run)
        }
    }

    @Test func aTreeOfAllowedDepthIsMeasured() async throws {
        let fixture = try await Fixture()
        defer { Task { await fixture.remove() } }
        var deep = fixture.workspace
        for _ in 0..<200 { deep = deep.appendingPathComponent("d", isDirectory: true) }
        try FileManager.default.createDirectory(at: deep, withIntermediateDirectories: true)
        try Self.writeFresh(deep.appendingPathComponent("f.bin"), count: 1024 * 1024)
        let use = try await fixture.meter.measure(fixture.run)
        #expect(use.bytes >= 1024 * 1024)
    }

    @Test func aHardLinkIsCountedOnce() async throws {
        let fixture = try await Fixture()
        defer { Task { await fixture.remove() } }
        let file = fixture.workspace.appendingPathComponent("a.bin")
        try Self.writeFresh(file)
        try FileManager.default.linkItem(
            at: file, to: fixture.workspace.appendingPathComponent("b.bin"))
        let use = try await fixture.meter.measure(fixture.run)
        #expect(use.apparentBytes < 2 * Int64(Self.size))
        #expect(use.bytes < 2 * Int64(Self.size))
    }

    @Test func blobsOnlyThisRunUsesAreAddedAndSharedOnesAreNot() async throws {
        let fixture = try await Fixture()
        defer { Task { await fixture.remove() } }
        let refs = BlobRefs(database: fixture.database, store: BlobStore(folder: fixture.data))
        let before = try await fixture.meter.measure(fixture.run)
        var bytes = [UInt8](repeating: 0, count: 256 * 1024)
        var state: UInt32 = 7
        for index in bytes.indices {
            state = state &* 1_664_525 &+ 1_013_904_223
            bytes[index] = UInt8(truncatingIfNeeded: state >> 24)
        }
        let own = try await refs.store(Data(bytes), for: fixture.run)
        let ownPath = try BlobStore(folder: fixture.data).path(forHash: own)
        var info = stat()
        #expect(lstat(ownPath.path, &info) == 0)
        let ownSize = Int64(info.st_blocks) * 512
        let after = try await fixture.meter.measure(fixture.run)
        #expect(after.bytes == before.bytes + ownSize)
        #expect(after.apparentBytes == before.apparentBytes + ownSize)

        // A second run uses the same blob: it is freed only when both go, so it is not counted.
        let other = RunID(generator: ULIDGenerator())
        try await fixture.database.write { db in
            try db.insertRun(
                Run(
                    id: other, projectId: "p-abc123", agentId: "claude-code", state: .completed,
                    cwd: "/work/p", profile: "default", filesystemMode: .isolated,
                    guestUser: .agent, networkMode: .allowlist, changeApply: .manual))
        }
        try await refs.add(own, for: other)
        let shared = try await fixture.meter.measure(fixture.run)
        #expect(shared.bytes == before.bytes)
    }

    @Test func anUnknownRunIsNotFound() async throws {
        let fixture = try await Fixture()
        defer { Task { await fixture.remove() } }
        let missing = RunID(generator: ULIDGenerator())
        do {
            _ = try await fixture.meter.measure(missing)
            Issue.record("an unknown run must be refused")
        } catch let error as AviaryError {
            #expect(error.code == .notFound)
        }
    }

    @Test func anActiveRunIsRefused() async throws {
        let fixture = try await Fixture(state: .running)
        defer { Task { await fixture.remove() } }
        do {
            _ = try await fixture.meter.measure(fixture.run)
            Issue.record("an active run must be refused")
        } catch let error as AviaryError {
            #expect(error.code == .invalidState)
        }
    }

    @Test func aRunWithoutAFolderMeasuresZero() async throws {
        let fixture = try await Fixture()
        defer { Task { await fixture.remove() } }
        try FileManager.default.removeItem(at: fixture.folder)
        let use = try await fixture.meter.measure(fixture.run)
        #expect(use == RunDiskUse(bytes: 0, apparentBytes: 0))
    }

    // MARK: Review L2: a stale size is not stored

    /// The measure returns the `cleanedAt` and `diskMeasuredAt` it saw before the walk.
    @Test func theMeasureReturnsTheStampItSaw() async throws {
        let fixture = try await Fixture()
        defer { Task { await fixture.remove() } }
        let run = fixture.run
        try await fixture.database.write { db in
            try db.setRunCleanedAt(id: run, at: 7)
        }
        let (_, seen) = try await fixture.meter.measureStamped(run)
        #expect(seen == RunDiskStamp(cleanedAt: 7, diskMeasuredAt: nil))
    }

    /// Security negative test: a size measured before a clean-up or another measure stored its
    /// own value is not written over that newer value.
    @Test func aStaleSizeIsNotStored() async throws {
        let fixture = try await Fixture()
        defer { Task { await fixture.remove() } }
        let run = fixture.run
        let stale = RunDiskUse(bytes: 9_000, apparentBytes: 9_000)
        let before = RunDiskStamp(cleanedAt: nil, diskMeasuredAt: nil)
        // A clean-up ended and stored its smaller size during the walk.
        try await fixture.database.write { db in
            try db.setRunCleanedAt(id: run, at: 20)
            try db.setRunDiskUse(
                id: run, use: RunDiskUse(bytes: 10, apparentBytes: 10), measuredAt: 21)
        }
        let stored = try await fixture.database.write { db in
            try db.setRunDiskUse(id: run, use: stale, measuredAt: 30, ifUnchangedSince: before)
        }
        #expect(!stored)
        let row = try await fixture.database.read { try $0.run(id: run) }
        #expect(row?.diskBytes == 10)
        #expect(row?.diskMeasuredAt == 21)
        // A measure that saw the newest stamp is stored.
        let fresh = try await fixture.database.write { db in
            try db.setRunDiskUse(
                id: run, use: stale, measuredAt: 31,
                ifUnchangedSince: RunDiskStamp(cleanedAt: 20, diskMeasuredAt: 21))
        }
        #expect(fresh)
        #expect(try await fixture.database.read { try $0.run(id: run) }?.diskBytes == 9_000)
    }

    /// A stamped write to a run that does not exist is `notFound`.
    @Test func aStampedWriteToAnUnknownRunIsNotFound() async throws {
        let fixture = try await Fixture()
        defer { Task { await fixture.remove() } }
        let missing = RunID(generator: ULIDGenerator())
        do {
            _ = try await fixture.database.write { db in
                try db.setRunDiskUse(
                    id: missing, use: RunDiskUse(bytes: 1, apparentBytes: 1), measuredAt: 1,
                    ifUnchangedSince: RunDiskStamp(cleanedAt: nil, diskMeasuredAt: nil))
            }
            Issue.record("an unknown run must be refused")
        } catch let error as AviaryError {
            #expect(error.code == .notFound)
        }
    }
}
