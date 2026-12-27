import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

private final class FakeMemory: RunMemoryClient, @unchecked Sendable {
    var reply = RunMemoryReply.empty
    var fail = false
    private(set) var asked: [String] = []

    func runMemory(_ runId: String) async throws -> RunMemoryReply {
        asked.append(runId)
        if fail { throw AviaryError(.internal, message: "no") }
        return reply
    }
}

@MainActor @Suite struct RunMemoryModelTests {
    @Test func theSourceLineNamesThisRunOrTheSavingRun() {
        #expect(
            RunMemoryText.sourceLine(RunMemorySource(kind: .thisRun, runNumber: 5, runCount: 5))
                == "Written in this run")
        #expect(
            RunMemoryText.sourceLine(RunMemorySource(kind: .earlierRun, runNumber: 4, runCount: 5))
                == "Saved by run 4 of 5")
    }

    @Test func loadReadsOnceAndKeepsTheFiles() async {
        let client = FakeMemory()
        client.reply = RunMemoryReply(
            files: [RunMemoryFile(path: "a.md", text: "x", sizeBytes: 1, truncated: false)],
            source: RunMemorySource(kind: .earlierRun, runNumber: 2, runCount: 3))
        let model = RunMemoryModel(runId: "run_1", client: client)
        await model.load()
        await model.load()
        #expect(client.asked == ["run_1"])
        #expect(model.phase == .loaded)
        #expect(model.files.map(\.path) == ["a.md"])
        #expect(model.sourceLine == "Saved by run 2 of 3")
    }

    @Test func aFailureLeavesNoFilesAndIsMarked() async {
        let client = FakeMemory()
        client.fail = true
        let model = RunMemoryModel(runId: "run_1", client: client)
        await model.load()
        #expect(model.phase == .failed)
        #expect(model.files.isEmpty)
        #expect(model.sourceLine == nil)
    }

    @Test func noClientStaysIdle() async {
        let model = RunMemoryModel(runId: "run_1", client: nil)
        await model.load()
        #expect(model.phase == .idle)
    }

    @Test func aLiveReplyShowsTheLiveLineAndRefreshReadsAgain() async {
        let client = FakeMemory()
        client.reply = RunMemoryReply(
            files: [RunMemoryFile(path: "a.md", text: "x", sizeBytes: 1, truncated: false)],
            source: nil, live: true)
        let model = RunMemoryModel(runId: "run_1", client: client)
        await model.load()
        #expect(model.isLive)
        #expect(
            model.sourceLine
                == "Read from the running VM. Saved on your Mac when the run ends.")
        client.reply = .empty
        await model.refresh()
        #expect(client.asked.count == 2)
        #expect(model.files.isEmpty)
        #expect(!model.isLive)
    }

    @Test func aFailedRefreshKeepsTheFilesShown() async {
        let client = FakeMemory()
        client.reply = RunMemoryReply(
            files: [RunMemoryFile(path: "a.md", text: "x", sizeBytes: 1, truncated: false)],
            source: nil, live: true)
        let model = RunMemoryModel(runId: "run_1", client: client)
        await model.load()
        client.fail = true
        await model.refresh()
        #expect(model.phase == .loaded)
        #expect(model.files.count == 1)
    }

    /// An older refresh that answers last does not overwrite the newer answer.
    @Test func anOlderRefreshAnsweringLastIsDropped() async {
        let client = GatedMemory()
        let model = RunMemoryModel(runId: "run_1", client: client)
        await model.load()
        let slow = Task { await model.refresh() }
        while client.asked < 2 { await Task.yield() }
        await model.refresh()
        client.release()
        await slow.value
        #expect(model.files.map(\.path) == ["new.md"])
    }
}

/// Call 1 and 3 answer at once; call 2 waits until `release`.
private final class GatedMemory: RunMemoryClient, @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    private var waiter: CheckedContinuation<Void, Never>?
    private var released = false

    var asked: Int { lock.withLock { calls } }

    func release() {
        let w = lock.withLock {
            released = true
            return waiter.take()
        }
        w?.resume()
    }

    func runMemory(_ runId: String) async throws -> RunMemoryReply {
        let n = lock.withLock {
            calls += 1
            return calls
        }
        func reply(_ path: String) -> RunMemoryReply {
            RunMemoryReply(
                files: [RunMemoryFile(path: path, text: "x", sizeBytes: 1, truncated: false)],
                source: nil)
        }
        if n == 2 {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                let now = lock.withLock { () -> Bool in
                    if released { return true }
                    waiter = c
                    return false
                }
                if now { c.resume() }
            }
            return reply("old.md")
        }
        return reply(n == 1 ? "first.md" : "new.md")
    }
}
