import AviaryKit
import AviaryTestSupport
import Foundation
import Testing

@testable import aviaryd

// The listener opens before the recovery; `hello` answers at once, every other call waits at
// one gate. No test here reads a clock: the gate counts its waiters, and a test polls for that.

@Suite(.ownThreads) struct StartGateTests {
    @Test func aWaiterResumesWhenTheGateOpens() async throws {
        let gate = StartGate(starting: true)
        #expect(gate.isStarting)
        let done = Shared(false)
        let task = Task {
            try await gate.wait()
            done.withLock { $0 = true }
        }
        #expect(await waitUntil { gate.waiting == 1 })
        #expect(!done.withLock { $0 })
        gate.open()
        try await task.value
        #expect(done.withLock { $0 })
        #expect(!gate.isStarting)
        // An open gate lets a later call straight through.
        try await gate.wait()
    }

    @Test func aFailureOpensTheGateAndEveryWaiterGetsTheError() async throws {
        let gate = StartGate(starting: true)
        let task = Task { () async -> String? in
            do {
                try await gate.wait()
                return nil
            } catch { return (error as? AviaryError)?.message }
        }
        #expect(await waitUntil { gate.waiting == 1 })
        gate.open(failure: AviaryError(.internal, message: "disk"))
        #expect(await task.value == "disk")
        do {
            try await gate.wait()
            Issue.record("a later call should get the error too")
        } catch { #expect(error.message == "disk") }
    }

    @Test func aCancelledWaiterLeaves() async throws {
        let gate = StartGate(starting: true)
        // A cancelled waiter throws; it never passes the closed gate.
        let task = Task { () -> Bool in
            do {
                try await gate.wait()
                return true
            } catch {
                return false
            }
        }
        #expect(await waitUntil { gate.waiting == 1 })
        task.cancel()
        #expect(await task.value == false)
        #expect(gate.waiting == 0)
        #expect(gate.isStarting)
    }
}

/// A call and its reply, through `DaemonAPI` directly.
private final class Answer: @unchecked Sendable {
    let data = Shared<Data?>(nil)
    let error = Shared<Data?>(nil)
    let replied = Shared(false)

    var reply: @Sendable (Data?, Data?) -> Void {
        { [self] payload, failure in
            data.withLock { $0 = payload }
            error.withLock { $0 = failure }
            replied.withLock { $0 = true }
        }
    }

    var info: DaemonInfo? {
        data.withLock { $0 }.flatMap { try? XPCEnvelope.decode(DaemonInfo.self, from: $0) }
    }

    var failure: AviaryError? {
        error.withLock { $0 }.flatMap { try? XPCEnvelope.decode(AviaryError.self, from: $0) }
    }
}

@Suite(.ownThreads) struct StartGateAPITests {
    private func api(_ fixture: ServeFixture, _ gate: StartGate) -> DaemonAPI {
        DaemonAPI(services: fixture.services, state: ServeState(gate: gate))
    }

    @Test func helloAnswersAtOnceWhileStartingAndOtherCallsWait() async throws {
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let gate = StartGate(starting: true)
        let api = api(fixture, gate)

        let list = Answer()
        api.listRuns(
            filter: (try? XPCEnvelope.encode(RunListRequest())) ?? Data(), reply: list.reply)
        let hello = Answer()
        api.hello(clientVersion: ProtocolVersion.current, reply: hello.reply)
        #expect(await waitUntil { hello.replied.withLock { $0 } })
        #expect(hello.info?.isStarting == true)
        #expect(gate.waiting == 1)
        #expect(!list.replied.withLock { $0 })

        gate.open()
        #expect(await waitUntil { list.replied.withLock { $0 } })
        #expect(list.failure == nil)
        let later = Answer()
        api.hello(clientVersion: ProtocolVersion.current, reply: later.reply)
        #expect(await waitUntil { later.replied.withLock { $0 } })
        #expect(later.info?.isStarting != true)
    }

    @Test func aRecoveryFailureAnswersTheWaitingCallWithTheError() async throws {
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let gate = StartGate(starting: true)
        let api = api(fixture, gate)
        let call = Answer()
        api.listImages(reply: call.reply)
        #expect(await waitUntil { gate.waiting == 1 })
        gate.open(failure: AviaryError(.internal, message: "disk"))
        #expect(await waitUntil { call.replied.withLock { $0 } })
        #expect(call.failure?.message == "disk")
    }

    @Test func severalKindsOfHandlerWaitAtTheGate() async throws {
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let gate = StartGate(starting: true)
        let api = api(fixture, gate)
        let answers = (0..<5).map { _ in Answer() }
        api.getRun(runId: "x", reply: answers[0].reply)
        api.stopRun(runId: "x", reply: answers[1].reply)
        api.sshKeyPath(reply: answers[2].reply)
        api.readConfigFile(path: "a", reply: answers[3].reply)
        api.effectiveConfig(
            projectId: "p", agentId: "a", overrides: Data(), reply: answers[4].reply)
        let terminal = Shared(false)
        api.attachRun(runId: "x") { handle, _ in
            try? handle?.close()
            terminal.withLock { $0 = true }
        }
        #expect(await waitUntil { gate.waiting == 6 })
        #expect(answers.allSatisfy { !$0.replied.withLock { $0 } })
        #expect(!terminal.withLock { $0 })
        gate.open()
        #expect(await waitUntil { answers.allSatisfy { $0.replied.withLock { $0 } } })
        #expect(await waitUntil { terminal.withLock { $0 } })
    }

    /// No handler may skip the gate: each one but `hello` goes through `respond` (which waits)
    /// or waits itself. The source is read, so a new handler that does neither fails here.
    @Test func everyHandlerButHelloWaitsAtTheGate() throws {
        let path = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Service/DaemonAPI.swift")
        let lines = try String(contentsOf: path, encoding: .utf8).components(separatedBy: "\n")
        let starts = lines.indices.filter {
            lines[$0].hasPrefix("    func ") || lines[$0].hasPrefix("    private func ")
        }
        var checked = 0
        for (index, start) in starts.enumerated() {
            let end = index + 1 < starts.count ? starts[index + 1] : lines.count
            let header = lines[start..<min(start + 4, end)].joined(separator: " ")
            guard !lines[start].contains("private"), header.contains("reply:") else { continue }
            let name = lines[start].dropFirst(9).prefix { $0 != "(" }
            let body = lines[start..<end].joined(separator: "\n")
            if name == "hello" {
                #expect(body.contains("gated: false"))
                continue
            }
            checked += 1
            let waits =
                (body.contains("respond(") && !body.contains("gated: false"))
                || body.contains("gate.wait()")
            #expect(waits, "\(name) does not wait at the start gate")
        }
        #expect(checked > 60)
    }
}

@Suite(.ownThreads) struct SlowRecoveryServeTests {
    @Test func helloSaysStartingDuringASlowRecoveryAndAnotherCallThenSucceeds() async throws {
        let hold = StartGate(starting: true)
        let fixture = try ServeFixture(runs: FakeRuns(recoverHold: hold))
        defer { fixture.remove() }
        let serving = try await startServe(fixture, waitForRecovery: false)
        let connection = serving.connection()
        defer { connection.close() }

        let info = try await connection.hello()
        #expect(info.isStarting)
        let list = Task { try await connection.listRuns() }
        #expect(await waitUntil { hold.waiting == 1 })
        // The recovery ends; the waiting call goes through.
        hold.open()
        _ = try await list.value
        #expect(try await connection.hello().isStarting == false)
        #expect(await serving.stop() == DaemonExit.success)
    }
}
