import AviaryKit
import AviaryStorage
import AviaryTestSupport
import Darwin
import Foundation
import Testing

@testable import AviaryChanges

/// Disk full on a real small volume, and the database side.
@Suite(.ownThreads) struct ApplyDiskTests {
    /// Runs `hdiutil` with `arguments`; returns its exit status.
    @discardableResult
    static func hdiutil(_ arguments: [String]) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return -1 }
        process.waitUntilExit()
        return process.terminationStatus
    }

    /// Disk full during Apply: a 20 MB APFS image fills during the write of a
    /// 30 MB file. The apply rolls back to the exact before-state. The image is detached and
    /// deleted in every case.
    @Test func diskFullDuringApplyRollsBack() throws {
        let holder = FileManager.default.temporaryDirectory.appendingPathComponent(
            "apply-image-\(UUID().uuidString)"
        ).path
        try FileManager.default.createDirectory(atPath: holder, withIntermediateDirectories: true)
        let image = holder + "/small.dmg"
        let mount = holder + "/mnt"
        defer {
            Self.hdiutil(["detach", mount, "-force", "-quiet"])
            try? FileManager.default.removeItem(atPath: holder)
        }
        guard
            Self.hdiutil([
                "create", "-size", "20m", "-fs", "APFS", "-volname", "AvApply",
                "-quiet", image,
            ]) == 0,
            Self.hdiutil([
                "attach", "-nobrowse", "-noautoopen", "-mountpoint", mount,
                "-quiet", image,
            ]) == 0
        else {
            Issue.record("hdiutil could not make or attach the image; disk-full test not run")
            return
        }
        let fx = try ApplyFixture(projectBase: mount)
        try withExtendedLifetime(fx) {
            fx.put("del.txt", String(repeating: "d", count: 1 << 20))
            fx.put("small.txt", "base")
            let before = fx.tree
            fx.deleted("del.txt", base: String(repeating: "d", count: 1 << 20))
            fx.modified("small.txt", base: "base", agent: "agent")
            fx.added("big.bin", String(repeating: "x", count: 30 << 20))
            let report = try ApplyEngine.apply(
                fx.request(), at: fx.location(),
                faults: ApplyFaults(freeBytes: { _ in Int64.max / 2 }), now: applyNow)
            guard case .rolledBack(let error) = report.status else {
                Issue.record("expected a rollback, got \(report.status)")
                return
            }
            #expect(error.code == .capacity)
            #expect(fx.tree == before)
            #expect(fx.temporaryLeftovers.isEmpty)
            #expect(report.kept.isEmpty)
        }
    }

    // MARK: Store

    @Test func recordApplyAndUndo() async throws {
        let fx = try ApplyFixture()
        _ = fx.mixed()
        let home = URL(fileURLWithPath: fx.base + "/home")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let database = try AviaryDatabase(folder: try DataFolder.open(home: home))
        let runId = fx.runId
        let paths = fx.changes.map(\.path)
        try await database.write { db in
            try db.insertRun(
                Run(
                    id: runId, projectId: "p-abc123", agentId: "claude-code", state: .completed,
                    cwd: "/work/p", profile: "default", filesystemMode: .isolated,
                    guestUser: .agent, networkMode: .allowlist, changeApply: .manual))
            try db.insertChangeSet(
                ChangeSet(id: "cs1", runId: runId, checkpointN: 1, state: .pending, createdAt: 1),
                changes: paths.map {
                    Change(
                        changesetId: "cs1", path: $0, kind: .modified, baseHash: "b",
                        agentHash: "a")
                })
        }
        let report = try ApplyEngine.apply(fx.request(), at: fx.location(), now: applyNow)
        let update = try #require(report.store)
        try await database.write { db in
            try db.recordApply(update)
            try db.recordApply(update)
            try db.checkUndoAllowed(applyId: "ap1", runId: runId)
        }
        let applied = try await database.read { db in try db.changeSet(id: "cs1") }
        #expect(applied?.state == .applied)

        let undo = try ApplyEngine.undo(at: fx.location(), now: applyNow + 5)
        let undoUpdate = try #require(undo.store)
        try await database.write { db in
            try db.recordApply(undoUpdate)
            try db.recordApply(undoUpdate)
        }
        let (set, row) = try await database.read { db in
            (try db.changeSet(id: "cs1"), try db.apply(id: "ap1"))
        }
        #expect(set?.state == .pending)
        #expect(row?.undoneAt == applyNow + 5)
        await #expect(throws: AviaryError.self) {
            try await database.write { db in
                try db.checkUndoAllowed(applyId: "ap1", runId: runId)
            }
        }
        try? await database.close()
    }
}
