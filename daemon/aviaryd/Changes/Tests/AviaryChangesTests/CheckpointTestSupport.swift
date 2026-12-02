import AviaryKit
import AviaryStorage
import Darwin
import Foundation
import Synchronization
import Testing

@testable import AviaryChanges

/// One run on disk for checkpoint tests: a temporary home with its own data folder and
/// database, a baseline, and a workspace in a VM share. Never the real `~/.aviary` or
/// `~/Library/Application Support/Aviary`. Removed on deinit.
final class CheckpointWorld: @unchecked Sendable {
    let root: URL
    let data: DataFolder
    let database: AviaryDatabase
    let run: RunID
    let vm = VMID(number: 7)!
    /// Every step in the order it happened: `send flush`, `pause`, `stop`.
    let steps = Mutex<[String]>([])
    let sent = Mutex<[HostControlMessage]>([])
    let logLines = Mutex<[String]>([])
    var free: UInt64 = 100 << 30
    var pauseError: AviaryError?
    var stopError: AviaryError?

    init(effectiveConfig: RecordJSON? = nil) async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(
            "checkpoint-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        root = tmp.resolvingSymlinksInPath()
        let home = root.appendingPathComponent("home", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        data = try DataFolder.open(home: home)
        precondition(data.root.path.hasPrefix(root.path))
        database = try AviaryDatabase(folder: data)
        run = RunID(generator: ULIDGenerator())
        let id = run
        let vmId = vm
        try await database.write { db in
            try db.insertRun(
                Run(
                    id: id, projectId: "p-abc123", agentId: "claude-code", vmId: vmId,
                    state: .running, cwd: "/work/p", profile: "default",
                    filesystemMode: .isolated, guestUser: .agent, networkMode: .allowlist,
                    changeApply: .manual, effectiveConfig: effectiveConfig))
        }
        try FileManager.default.createDirectory(
            at: data.baseline(run), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: try data.shareWorkspace(vm), withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }

    var workspace: URL { try! data.shareWorkspace(vm) }
    var checkpoint: URL { data.runFolder(run).appendingPathComponent("checkpoints/1") }
    var partial: URL { data.runFolder(run).appendingPathComponent("checkpoints/1.partial") }

    func write(_ relative: String, in folder: URL, _ text: String) throws {
        let url = folder.appendingPathComponent(relative)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: false, encoding: .utf8)
    }

    func fakeHelper(_ body: String) throws -> DiffHelper {
        let path = root.appendingPathComponent("fake-\(UUID().uuidString).sh").path
        try ("#!/bin/sh\n/bin/cat >/dev/null\n" + body + "\n").write(
            toFile: path, atomically: true, encoding: .utf8)
        chmod(path, 0o755)
        return DiffHelper(unsandboxed: path)
    }

    /// A helper that reports one added file.
    func addingHelper() throws -> DiffHelper {
        try fakeHelper(
            Wire.printf(Wire.added("new.txt")) + "\n" + Wire.printf(Wire.summary(added: 1)))
    }

    func checkpoints(
        helper: DiffHelper? = nil, flushLimit: Duration = .seconds(5),
        sleep: @escaping @Sendable (Duration) async throws -> Void = {
            try await Task.sleep(for: $0)
        }
    ) throws -> FinalCheckpoints {
        let pauseError = self.pauseError
        let stopError = self.stopError
        let free = self.free
        let checkpoint = self.checkpoint
        let world = self
        // A step notes whether the clone was already there, so the order shows clone last.
        let mark: @Sendable (String) -> Void = { step in
            let cloned = CheckpointWorld.exists(checkpoint)
            world.steps.withLock { $0.append(cloned ? step + " after clone" : step) }
        }
        return FinalCheckpoints(
            data: data, database: database, helper: try helper ?? addingHelper(),
            pauseVM: { (_: VMID) async throws(AviaryError) in
                mark("pause")
                if let pauseError { throw pauseError }
            },
            stopVM: { (_: VMID) async throws(AviaryError) in
                mark("stop")
                if let stopError { throw stopError }
            },
            freeBytes: { () throws(AviaryError) -> UInt64 in free },
            sleep: sleep,
            log: { line in world.logLines.withLock { $0.append(line) } },
            flushLimit: flushLimit, cloneMode: .copyOnly)
    }

    /// A guest that answers each flush with `answer(token)`, or not at all for nil.
    func guest(
        protocolNumber: Int? = 2, answer: @escaping @Sendable (String) -> [GuestControlMessage]
    ) -> (
        send: @Sendable (HostControlMessage) async throws(AviaryError) -> Void,
        messages: AsyncStream<GuestControlMessage>
    ) {
        let (messages, feed) = AsyncStream.makeStream(of: GuestControlMessage.self)
        let checkpoint = self.checkpoint
        let world = self
        let send: @Sendable (HostControlMessage) async throws(AviaryError) -> Void = { message in
            world.sent.withLock { $0.append(message) }
            if case .flush(let flush) = message {
                let cloned = CheckpointWorld.exists(checkpoint)
                world.steps.withLock { $0.append(cloned ? "send flush after clone" : "send flush") }
                for reply in answer(flush.token) { feed.yield(reply) }
            }
        }
        return (send, messages)
    }

    func capture(
        _ checkpoints: FinalCheckpoints, protocolNumber: Int? = 2, stopped: Bool = false,
        vmStopped: Bool = false, cause: String? = nil,
        answer: @escaping @Sendable (String) -> [GuestControlMessage] = { token in
            [.flushed(Flushed(token: token, frozen: 1, synced: true))]
        }
    ) async -> [String] {
        let guest = guest(protocolNumber: protocolNumber, answer: answer)
        return await checkpoints.capture(
            run: run, vm: vm, stopped: stopped, vmStopped: vmStopped, cause: cause,
            guestProtocol: protocolNumber, send: guest.send, messages: guest.messages)
    }

    func row() async throws -> Checkpoint? {
        let id = run
        return try await database.read { db in try db.checkpoint(runId: id, n: 1) }
    }

    func summary() async throws -> CheckpointSummary? {
        let id = run
        return try await database.read { db in try db.checkpointSummary(runId: id) }
    }

    func changeSets() async throws -> [ChangeSet] {
        let id = run
        return try await database.read { db in try db.changeSets(runId: id) }
    }

    func runRow() async throws -> Run? {
        let id = run
        return try await database.read { db in try db.run(id: id) }
    }

    static func exists(_ url: URL) -> Bool {
        var st = stat()
        return lstat(url.path, &st) == 0
    }
}

/// A sleep that never ends by itself, and a switch that ends it: the 5 second limit without
/// waiting 5 seconds.
final class ManualClock: Sendable {
    private let fired = Mutex(false)
    private let asked = Mutex<[Duration]>([])

    var requested: [Duration] { asked.withLock { $0 } }

    /// Waits until `fire()`, and ends early, throwing, when its task is cancelled.
    var sleep: @Sendable (Duration) async throws -> Void {
        { [self] duration in
            asked.withLock { $0.append(duration) }
            while !fired.withLock({ $0 }) {
                try await Task.sleep(for: .milliseconds(2))
            }
        }
    }

    /// Waits until a sleep was asked for, so a test fires only once the wait began.
    func waitForSleep() async throws {
        for _ in 0..<5000 where requested.isEmpty {
            try await Task.sleep(for: .milliseconds(1))
        }
    }

    func fire() { fired.withLock { $0 = true } }
}
