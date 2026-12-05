import AviaryKit
import Foundation
import Synchronization
import Testing

@testable import AviaryRuns

/// A fake final checkpoint: it sends `flush` through the coordinator, waits for the first
/// guest message the coordinator passes on (unless told not to), and records the order.
final class FakeCheckpoints: RunCheckpointing {
    struct Capture: Sendable {
        var stopped: Bool
        var vmStopped: Bool
        var cause: String?
        var guestProtocol: Int?
        var received: [GuestControlMessage]
        var streamEnded: Bool
    }
    let waitForAnswer: Bool
    private let captures = Mutex<[Capture]>([])
    private let callLog = Mutex<CallLog?>(nil)

    init(waitForAnswer: Bool = true) {
        self.waitForAnswer = waitForAnswer
    }

    /// Writes into the world's call log, which exists only once the world does.
    func attach(_ log: CallLog) { callLog.withLock { $0 = log } }

    private func add(_ line: String) { callLog.withLock { $0 }?.add(line) }

    var all: [Capture] { captures.withLock { $0 } }

    func capture(
        run: RunID, vm: VMID, stopped: Bool, vmStopped: Bool, cause: String?,
        guestProtocol: Int?,
        send: @escaping @Sendable (HostControlMessage) async throws(AviaryError) -> Void,
        messages: AsyncStream<GuestControlMessage>
    ) async -> [String] {
        add("checkpoint.capture")
        try? await send(.flush(Flush(token: "t-1")))
        var received: [GuestControlMessage] = []
        var ended = true
        if waitForAnswer {
            // W13-FLAKE-1: like the real wait (`FlushExchange.take`), only `flushed` ends it; any
            // other message is dropped. The guest's own `agentExited` may come before or after
            // the relay's `exit` ended the run, so it may reach the checkpoint or not.
            for await message in messages {
                guard case .flushed = message else { continue }
                received.append(message)
                ended = false
                break
            }
        }
        add("checkpoint.cloned")
        captures.withLock {
            $0.append(
                Capture(
                    stopped: stopped, vmStopped: vmStopped, cause: cause,
                    guestProtocol: guestProtocol, received: received,
                    streamEnded: waitForAnswer && ended))
        }
        return ["checkpoint note"]
    }

    func makeChangeSet(run: RunID) async -> [String] {
        add("checkpoint.diff")
        return ["diff note"]
    }

    func recover(run: RunID) async -> [String] {
        add("checkpoint.recover")
        return ["recover note"]
    }
}

/// The run coordinator's side of the final checkpoint (rulings H2, H3, H4). No VM: the
/// coordinator's fakes stand in for it.
@Suite struct RunCheckpointTests {
    static func world(_ fake: FakeCheckpoints) -> World {
        let world = World(checkpoints: fake)
        fake.attach(world.log)
        return world
    }

    static func waitFor(_ w: World, _ line: String) async {
        // The bound only ends a test that hangs; a loaded machine must not fail the wait.
        for _ in 0..<12_000 where !w.log.has(line) {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    /// Flush, then the guest's answer, then the clone, then the VM stop, then the move of the
    /// workspace, then the diff.
    @Test func theCheckpointComesBeforeTheVMStopAndTheDiffAfter() async throws {
        let fake = FakeCheckpoints()
        let world = Self.world(fake)
        let started = try await world.startRunning()
        world.agentExits()
        await Self.waitFor(world, "send.flush")
        let answer = GuestControlMessage.flushed(Flushed(token: "t-1", frozen: 1, synced: true))
        world.vms.firstChannels?.post(answer)
        let end = await world.coordinator.end(of: started.runId)
        #expect(end == .completed(code: 0, signal: 0))

        let order = [
            "checkpoint.capture", "send.flush", "checkpoint.cloned", "vms.stop",
            "workspaces.finish", "checkpoint.diff",
        ].map { world.log.index(of: $0) }
        #expect(!order.contains(nil), "\(world.log.all)")
        let indexes = order.compactMap { $0 }
        #expect(indexes == indexes.sorted(), "\(world.log.all)")
        #expect(fake.all.count == 1)
        #expect(fake.all.first?.received == [answer])
        #expect(fake.all.first?.stopped == false)
        #expect(fake.all.first?.guestProtocol == FakeChannels.hello.protocolNumber)
        let notes = await world.coordinator.notes(for: started.runId)
        #expect(notes.contains("checkpoint note"))
        #expect(notes.contains("diff note"))
    }

    /// H2: a Stop during the checkpoint starts no second one, and the run still ends.
    @Test func aStopDuringTheCheckpointStartsNoSecondOne() async throws {
        let world = Self.world(FakeCheckpoints())
        let started = try await world.startRunning()
        world.agentExits()
        await Self.waitFor(world, "send.flush")
        // `stop` returns when the run has ended, so it runs beside the answer.
        let coordinator = world.coordinator
        let stop = Task { try? await coordinator.stop(started.runId) }
        try await Task.sleep(for: .milliseconds(50))
        world.vms.firstChannels?.post(
            .flushed(Flushed(token: "t-1", frozen: 0, synced: true)))
        await stop.value
        _ = await world.coordinator.end(of: started.runId)
        #expect(world.log.all.filter { $0 == "checkpoint.capture" }.count == 1)
        #expect(world.log.all.filter { $0 == "checkpoint.diff" }.count == 1)
    }

    /// A Stop gives a checkpoint with the `stop` trigger.
    @Test func aStopMarksTheCheckpointStopped() async throws {
        let fake = FakeCheckpoints(waitForAnswer: false)
        let world = Self.world(fake)
        let started = try await world.startRunning()
        try await world.coordinator.stop(started.runId)
        _ = await world.coordinator.end(of: started.runId)
        let capture = try #require(fake.all.first)
        #expect(capture.stopped)
    }

    /// Review B-12: a closed terminal ends the run as Interrupted, but the checkpoint does not
    /// get the `stop` trigger, which belongs to a real Stop.
    @Test func aClosedClientDoesNotMarkTheCheckpointStopped() async throws {
        let fake = FakeCheckpoints(waitForAnswer: false)
        let world = Self.world(fake)
        let started = try await world.startRunning()
        world.relays.handlers.withLock { $0 }?.clientClosed()
        let end = await world.coordinator.end(of: started.runId)
        #expect(end == .interrupted(.clientClosed))
        let capture = try #require(fake.all.first)
        #expect(!capture.stopped)
    }

    /// Negative test: the late answers of the run's other exchanges and the coordinator's own
    /// events never reach the checkpoint; the stream ends when the VM stops (H4), so the run
    /// does not hang.
    @Test func aVMThatStopsDuringTheCheckpointEndsItsStream() async throws {
        let fake = FakeCheckpoints()
        let world = Self.world(fake)
        let started = try await world.startRunning()
        world.agentExits()
        await Self.waitFor(world, "send.flush")
        let vm = try #require(world.vms.firstVM)
        world.vms.halt(vm)
        _ = await world.coordinator.end(of: started.runId)
        let capture = try #require(fake.all.first)
        #expect(capture.streamEnded)
        #expect(capture.received.isEmpty)
    }

    @Test func aRunThatNeverReachedRunningGetsNoCheckpoint() async {
        let fake = FakeCheckpoints()
        let world = Self.world(fake)
        world.images.decide(.fail("No base image is built."))
        _ = try? await world.startRunning()
        #expect(!world.log.has("checkpoint.capture"))
        #expect(!world.log.has("checkpoint.diff"))
    }

    @Test func withoutCheckpointsNothingIsSent() async throws {
        let world = World()
        let started = try await world.startRunning()
        world.agentExits()
        _ = await world.coordinator.end(of: started.runId)
        #expect(!world.log.has("send.flush"))
    }

    /// H4, H24: a restart hands a kept run to the checkpoint's recovery, after the workspace
    /// left the VM and before the run is marked Interrupted.
    @Test func recoveryResolvesTheCheckpoint() async throws {
        let fake = FakeCheckpoints()
        let world = Self.world(fake)
        let vm = VMID(number: 7) ?? "vm-7"
        let run = Run(
            id: RunID(generator: ULIDGenerator()), projectId: "p-1", agentId: "claude-code",
            vmId: vm, state: .running, cwd: World.projectPath, profile: "strict",
            filesystemMode: .isolated, guestUser: .agent, networkMode: .allowlist)
        world.records.seed(run)
        let share = world.root.appendingPathComponent("vms/\(vm.rawValue)/share/workspace")
        try FileManager.default.createDirectory(at: share, withIntermediateDirectories: true)
        _ = try await world.coordinator.recover()
        let recover = try #require(world.log.index(of: "checkpoint.recover"))
        let interrupted = try #require(world.log.index(of: "records.interrupted"))
        #expect(recover < interrupted)
        #expect(world.daemonLogLines.contains { $0.contains("recover note") })
    }
}
