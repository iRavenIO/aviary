import AviaryKit
import Darwin
import Foundation
import Testing

@testable import AviaryRuns
@testable import aviaryd

/// The XPC call `openShell` (ruling J2, protocol 14, amendment C35).
@Suite struct ShellAPITests {
    /// The error of an `openShell` sent straight over XPC, past the client's own size check;
    /// nil when it gave a handle or failed on the wire.
    private func rawOpenShell(
        _ endpoint: NSXPCListenerEndpoint, runId: String, rows: Int, columns: Int
    ) async -> AviaryError? {
        let connection = NSXPCConnection(listenerEndpoint: endpoint)
        connection.remoteObjectInterface = XPCInterface.daemon()
        connection.resume()
        defer { connection.invalidate() }
        let once = Shared(false)
        return await withCheckedContinuation {
            (continuation: CheckedContinuation<AviaryError?, Never>) in
            let claim = { @Sendable () -> Bool in
                once.withLock { done in
                    defer { done = true }
                    return !done
                }
            }
            let proxy = connection.remoteObjectProxyWithErrorHandler { _ in
                if claim() { continuation.resume(returning: nil) }
            }
            guard let daemon = proxy as? AviaryDaemonProtocol else {
                if claim() { continuation.resume(returning: nil) }
                return
            }
            daemon.openShell(runId: runId, rows: rows, columns: columns) { handle, error in
                try? handle?.close()
                let decoded = error.flatMap { try? XPCEnvelope.decode(AviaryError.self, from: $0) }
                if claim() { continuation.resume(returning: decoded) }
            }
        }
    }

    @Test func openShellGivesASocketAndDropsTheDaemonsCopy() async throws {
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let serving = try await startServe(fixture)
        let client = serving.connection()
        let started = try await client.startRun(validRequest())
        let runId = try #require(RunID(rawValue: started.reply.runId))
        let shell = try await client.openShell(runId.rawValue, rows: 40, columns: 120)
        #expect(fixture.runs.shellsAsked.withLock { $0 } == ["\(runId.rawValue) 40x120"])
        let relay = try #require(fixture.runs.relays.withLock { $0.count == 2 ? $0[1] : nil })
        try shell.write(contentsOf: Data("ping".utf8))
        #expect(await waitUntil { !relay.received.withLock { $0 }.isEmpty })
        try await Task.sleep(for: .milliseconds(200))
        #expect(!relay.sawEOF.withLock { $0 })
        try shell.close()
        // The daemon kept no copy: the app's close reaches the relay.
        #expect(await waitUntil { relay.sawEOF.withLock { $0 } })
        try started.terminal?.close()
        client.close()
        #expect(await serving.stop() == DaemonExit.success)
    }

    /// Negative: not Running, ended, unknown and malformed ids are refused.
    @Test func openShellRefusesARunThatIsNotRunning() async throws {
        let ended = FakeRuns.newID()
        let fixture = try ServeFixture(stored: [FakeReader.run(ended)])
        defer { fixture.remove() }
        let starting = FakeRuns.newID()
        fixture.runs.active.withLock { $0.append(starting) }
        fixture.runs.notRunning.withLock { $0 = [starting] }
        let serving = try await startServe(fixture)
        let client = serving.connection()
        for id in [starting, ended] {
            do {
                _ = try await client.openShell(id.rawValue, rows: 24, columns: 80)
                Issue.record("a run that is not Running got a shell")
            } catch let error as AviaryError {
                #expect(error.code == .invalidState)
            }
        }
        for text in [FakeRuns.newID().rawValue, "not-an-id", String(repeating: "x", count: 5000)] {
            do {
                _ = try await client.openShell(text, rows: 24, columns: 80)
                Issue.record("an unknown run got a shell")
            } catch let error as AviaryError {
                #expect(error.code == .notFound)
                #expect(error.message.count < 200)
            }
        }
        #expect(fixture.runs.relays.withLock { $0.isEmpty })
        client.close()
        #expect(await serving.stop() == DaemonExit.success)
    }

    /// Negative: a size outside 1 to 1000, sent past the client's check, never reaches the runs.
    @Test func openShellRefusesABadSizeInTheDaemon() async throws {
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let serving = try await startServe(fixture)
        let client = serving.connection()
        let started = try await client.startRun(validRequest())
        for (rows, columns) in [(0, 80), (24, 0), (1001, 80), (24, 1001), (Int.min, Int.max)] {
            let error = await rawOpenShell(
                serving.listener.endpoint, runId: started.reply.runId, rows: rows, columns: columns)
            #expect(error?.message == ShellLimits.sizeMessage)
        }
        #expect(fixture.runs.shellsAsked.withLock { $0.isEmpty })
        try started.terminal?.close()
        client.close()
        #expect(await serving.stop() == DaemonExit.success)
    }

    /// Negative: the existing caller check applies to openShell.
    @Test func aPeerThePolicyRefusesGetsNoShell() async throws {
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let serving = try await startServe(fixture, policy: .sameUser(uid: geteuid() &+ 1))
        let client = serving.connection()
        await #expect(throws: (any Error).self) {
            _ = try await client.openShell(FakeRuns.newID().rawValue, rows: 24, columns: 80)
        }
        #expect(fixture.runs.shellsAsked.withLock { $0.isEmpty })
        client.close()
        #expect(await serving.stop() == DaemonExit.success)
    }
}
