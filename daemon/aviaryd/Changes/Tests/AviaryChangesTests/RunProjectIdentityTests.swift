import AviaryKit
import AviaryStorage
import Darwin
import Foundation
import Testing

@testable import AviaryChanges

/// Plan M4 ruling H36 (review C finding C-1): a change set is written only into the folder its
/// run was started on.
@Suite struct RunProjectIdentityTests {
    private static func identity(of path: String) -> FolderIdentity {
        var st = stat()
        _ = stat(path, &st)
        return FolderIdentity(device: UInt64(st.st_dev), inode: UInt64(st.st_ino))
    }

    private static func makeRunFolder(_ f: ServiceFixture) throws {
        try FileManager.default.createDirectory(
            at: f.data.runFolder(f.run), withIntermediateDirectories: true)
    }

    @Test func aRunWithNoFileReadsAsNil() async throws {
        let f = try await ServiceFixture()
        #expect(try RunProjectIdentity.read(data: f.data, run: f.run) == nil)
    }

    @Test func writeThenReadGivesTheIdentityAndASecondWriteIsRefused() async throws {
        let f = try await ServiceFixture()
        try Self.makeRunFolder(f)
        let identity = FolderIdentity(device: 7, inode: UInt64.max)
        try RunProjectIdentity.write(identity, data: f.data, run: f.run)
        #expect(try RunProjectIdentity.read(data: f.data, run: f.run) == identity)
        #expect(throws: AviaryError.self) {
            try RunProjectIdentity.write(identity, data: f.data, run: f.run)
        }
        var st = stat()
        let path = f.data.runFolder(f.run).appendingPathComponent(RunProjectIdentity.fileName).path
        #expect(stat(path, &st) == 0 && st.st_mode & 0o777 == 0o600)
    }

    @Test func aDamagedFileIsAnErrorNotAGuess() async throws {
        let f = try await ServiceFixture()
        try Self.makeRunFolder(f)
        let url = f.data.runFolder(f.run).appendingPathComponent(RunProjectIdentity.fileName)
        for text in [
            "", "{", #"{"v":2,"device":"1","inode":"2"}"#, #"{"v":1,"device":"x","inode":"2"}"#,
        ] {
            try Data(text.utf8).write(to: url)
            await expectAviary(.invalidState) {
                try RunProjectIdentity.read(data: f.data, run: f.run)
            }
        }
        try FileManager.default.removeItem(at: url)
        try FileManager.default.createSymbolicLink(
            atPath: url.path, withDestinationPath: "/etc/hosts")
        await expectAviary(.invalidState) { try RunProjectIdentity.read(data: f.data, run: f.run) }
    }

    @Test func applyUsesTheRunsOwnFolderIdentity() async throws {
        let f = try await ServiceFixture()
        try Self.makeRunFolder(f)
        let set = try await f.changeSet([f.added("b.txt")])
        try RunProjectIdentity.write(Self.identity(of: f.project), data: f.data, run: f.run)
        let result = try await f.service.apply(
            ApplyChangesRequest(runId: f.run.rawValue, changeSetId: set, selections: ["b.txt"]))
        #expect(result.status == .applied)
        #expect(f.read("b.txt") == "new\n")
    }

    // The project record says the folder is the right one; the run was made from another
    // folder. An added row has no base to conflict with, so only this check stops it.
    @Test func applyIsRefusedWhenTheFolderIsNotTheOneOfTheRun() async throws {
        let f = try await ServiceFixture()
        try Self.makeRunFolder(f)
        let set = try await f.changeSet([f.added("b.txt")])
        let real = Self.identity(of: f.project)
        try RunProjectIdentity.write(
            FolderIdentity(device: real.device, inode: real.inode &+ 1), data: f.data, run: f.run)
        do {
            _ = try await f.service.apply(
                ApplyChangesRequest(
                    runId: f.run.rawValue, changeSetId: set, selections: ["b.txt"]))
            Issue.record("the apply was not refused")
        } catch let error as AviaryError {
            #expect(error.message.contains("moved or replaced"), "\(error.message)")
        }
        #expect(f.read("b.txt") == nil)
        #expect(try await f.decision(set, "b.txt") == .pending)
    }
}
