import AviaryImages
import AviaryKit
import Foundation
import Synchronization
import Testing

@testable import AviaryRuns

/// Waits until `condition` holds. No time limit: the test run's own limit ends a hang.
private func until(_ condition: @Sendable () async -> Bool) async {
    while !(await condition()) { try? await Task.sleep(for: .milliseconds(5)) }
}

/// The access answers sent to the guest, in order.
private func answers(_ w: World) -> [GuestAccessAnswer] {
    (w.vms.firstChannels?.sent ?? []).compactMap {
        if case .accessAnswer(let answer) = $0 { return answer }
        return nil
    }
}

/// An answer the test gives by hand: `ask` waits until `give` is called.
private final class Gate: Sendable {
    private let state = Mutex<
        (asked: [GuestAccessRequest], waiter: CheckedContinuation<AccessAnswer, Never>?)
    >(
        ([], nil))

    var asked: [GuestAccessRequest] { state.withLock { $0.asked } }
    var waiting: Bool { state.withLock { $0.waiter != nil } }

    func ask(_ request: GuestAccessRequest) async -> AccessAnswer {
        await withCheckedContinuation { continuation in
            state.withLock {
                $0.asked.append(request)
                $0.waiter = continuation
            }
        }
    }

    func give(_ allowed: Bool) {
        state.withLock { s -> CheckedContinuation<AccessAnswer, Never>? in
            defer { s.waiter = nil }
            return s.waiter
        }?.resume(returning: allowed ? .session : .deny)
    }
}

/// Next version plan, C6: the guest's `accessRequest` frame through the coordinator. The
/// daemon's book sits behind `accessAsk`; here a fake stands in for it.
@Suite struct RunAccessFrameTests {
    private static let request = GuestAccessRequest(
        id: "req-1", kind: .host, target: "api.example.com", port: 0, reason: "docs")

    private func world(
        protocolNumber: Int = 9,
        ask: @escaping @Sendable (GuestAccessRequest) async -> AccessAnswer
    )
        -> World
    {
        let w = World(
            context: AgentDefinition.Context(managedSettings: "/etc/claude-code/managed.json"),
            mcpFolder: "/nonexistent-aviary-test",
            accessAsk: { _, request in await ask(request) })
        w.config.set(FrozenRunConfig(configHash: "h"))
        w.vms.onStart.withLock { slot in
            slot = { channels in channels.helloProtocol.withLock { $0 = protocolNumber } }
        }
        return w
    }

    @Test(arguments: [true, false])
    func theAnswerOfTheBookGoesBackWithTheGuestsId(_ allowed: Bool) async throws {
        let w = world { _ in allowed ? .session : .deny }
        let started = try await w.startRunning()
        w.vms.firstChannels?.post(.accessRequest(Self.request))
        await until { !answers(w).isEmpty }
        #expect(answers(w) == [GuestAccessAnswer(id: "req-1", allowed: allowed)])
        // The request is not one of the run's events: the run is still Running.
        #expect(await w.coordinator.activeRuns.contains(started.runId))
        w.agentExits()
        _ = await w.coordinator.end(of: started.runId)
    }

    /// The run's messages keep flowing while the person decides.
    @Test func theRunIsNotHeldWhileTheRequestWaits() async throws {
        let gate = Gate()
        let w = world { await gate.ask($0) }
        let started = try await w.startRunning()
        w.vms.firstChannels?.post(.accessRequest(Self.request))
        await until { gate.waiting }
        #expect(gate.asked == [Self.request])
        #expect(answers(w).isEmpty)
        gate.give(true)
        await until { !answers(w).isEmpty }
        #expect(answers(w) == [GuestAccessAnswer(id: "req-1", allowed: true)])
        w.agentExits()
        _ = await w.coordinator.end(of: started.runId)
    }

    // MARK: Root (stage R)

    private static let rootRequest = GuestAccessRequest(
        id: "req-root", kind: .root, target: "root", port: 0, reason: "apt-get install -y jq")

    /// An allowed root request tells the guest how long root holds; a host request never
    /// carries a grant.
    @Test(arguments: [
        (AccessAnswer.once, GuestAccessGrant?.some(.once)),
        (AccessAnswer.session, GuestAccessGrant?.some(.session)),
    ])
    func anAllowedRootAnswerCarriesItsGrant(_ answer: AccessAnswer, _ grant: GuestAccessGrant?)
        async throws
    {
        let w = world { _ in answer }
        let started = try await w.startRunning()
        w.vms.firstChannels?.post(.accessRequest(Self.rootRequest))
        await until { !answers(w).isEmpty }
        #expect(answers(w) == [GuestAccessAnswer(id: "req-root", allowed: true, grant: grant)])
        w.agentExits()
        _ = await w.coordinator.end(of: started.runId)
    }

    /// Security negative test: a denied root request carries no grant, and a host request
    /// never does.
    @Test func aDeniedRootAndAHostCarryNoGrant() {
        #expect(
            RunCoordinator.guestAnswer("a", kind: .root, .deny)
                == GuestAccessAnswer(id: "a", allowed: false, grant: nil))
        for answer in [AccessAnswer.once, .session, .project] {
            #expect(RunCoordinator.guestAnswer("a", kind: .host, answer).grant == nil)
        }
        #expect(RunCoordinator.guestAnswer("a", kind: .root, .once).grant == .once)
    }

    // MARK: Negative tests

    /// Security negative test: an id the guest sends again while it waits gets one answer only.
    @Test func anIdIsAnsweredAtMostOnce() async throws {
        let gate = Gate()
        let w = world { await gate.ask($0) }
        let started = try await w.startRunning()
        let channels = try #require(w.vms.firstChannels)
        channels.post(.accessRequest(Self.request))
        await until { gate.waiting }
        channels.post(.accessRequest(Self.request))
        await until { w.daemonLog.all.contains { $0.contains("came again") } }
        gate.give(true)
        await until { !answers(w).isEmpty }
        // The copy was dropped before the answer, so no second ask can answer it.
        #expect(answers(w) == [GuestAccessAnswer(id: "req-1", allowed: true)])
        #expect(gate.asked.count == 1)
        w.agentExits()
        _ = await w.coordinator.end(of: started.runId)
    }

    /// Security negative test: a request for a run that is not active is denied without asking.
    @Test func aRunThatIsNotActiveIsDenied() async throws {
        let asked = Mutex(0)
        let w = world { _ in
            asked.withLock { $0 += 1 }
            return .session
        }
        let started = try await w.startRunning()
        let channels = try #require(w.vms.firstChannels)
        w.agentExits()
        _ = await w.coordinator.end(of: started.runId)
        await w.coordinator.accessRequested(started.runId, Self.request, channels: channels)
        await until { !answers(w).isEmpty }
        #expect(answers(w) == [GuestAccessAnswer(id: "req-1", allowed: false)])
        #expect(asked.withLock { $0 } == 0)
    }

    /// Security negative test: the default `accessAsk` allows nothing.
    @Test func theDefaultAllowsNothing() async throws {
        let w = World(context: AgentDefinition.Context(), mcpFolder: "/nonexistent-aviary-test")
        w.config.set(FrozenRunConfig(configHash: "h"))
        w.vms.onStart.withLock { slot in
            slot = { channels in channels.helloProtocol.withLock { $0 = 9 } }
        }
        let started = try await w.startRunning()
        w.vms.firstChannels?.post(.accessRequest(Self.request))
        await until { !answers(w).isEmpty }
        #expect(answers(w) == [GuestAccessAnswer(id: "req-1", allowed: false)])
        w.agentExits()
        _ = await w.coordinator.end(of: started.runId)
    }

    // MARK: The guide (stage B, C6)

    private func guide(protocolNumber: Int) async throws -> String {
        let w = world(protocolNumber: protocolNumber) { _ in .deny }
        // The guide goes into the managed memory of a base image (design C72).
        w.images.decide(.boot(RunMemoryCopyTests.baseImage, warning: nil))
        let started = try await w.startRunning()
        let sent = try #require(w.vms.firstChannels).sent
        var run: ConfigureRun?
        for message in sent { if case .configureRun(let r) = message { run = r } }
        let configure = try #require(run)
        let file = try #require(
            configure.systemFiles.first { $0.path == RunMemoryCopy.claudeManagedMemoryPath })
        w.agentExits()
        _ = await w.coordinator.end(of: started.runId)
        return String(decoding: file.data, as: UTF8.self)
    }

    @Test func theGuideNamesAviaryRequestOnlyForAGuestOfProtocol9() async throws {
        #expect(try await guide(protocolNumber: 9).contains("aviary-request"))
        let older = try await guide(protocolNumber: 8)
        #expect(!older.contains("aviary-request"))
        #expect(older.contains("the person can allow it"))
    }
}
