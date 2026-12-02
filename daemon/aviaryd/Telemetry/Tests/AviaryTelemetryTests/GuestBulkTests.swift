import AviaryKit
import Foundation
import Synchronization
import Testing

@testable import AviaryTelemetry

/// The bulk channel (plan ruling T15, M2b task 17): open only for a transfer the host asked
/// for, every frame from the guest checked, and the first broken rule refused.
@Suite struct GuestBulkTests {
    static let persist = ["~/.claude"]

    private func makeRun(_ recorder: Recorder) async throws -> (
        GuestChannels, TestConnector, GuestEnd
    ) {
        let connector = TestConnector(listening: [.control, .events, .terminal, .bulk])
        let channels = GuestChannels(
            connector: connector, settings: Fixture.fastSettings(), handlers: recorder.handlers,
            kind: .run)
        await channels.start()
        let control = try #require(await connector.nextGuest(.control))
        try control.send(.hello(Fixture.hello()))
        _ = try await channels.waitForHello()
        return (channels, connector, control)
    }

    private static func bytes(_ frames: [BulkFrame]) throws -> [UInt8] {
        var out: [UInt8] = []
        for frame in frames { out += try frame.frame().encoded() }
        return out
    }

    private static let good: [BulkFrame] = [
        .file(path: ".claude/a", mode: 0o600, size: 3), .data([1, 2, 3]),
        .end(files: 1, bytes: 3, skipped: 0),
    ]

    private static func refused(_ recorder: Recorder) -> Bool {
        recorder.records.contains {
            if case .refused(.bulk, _) = $0 { return true }
            return false
        }
    }

    @Test func aSaveTheHostAskedForIsReadAndChecked() async throws {
        let recorder = Recorder()
        let (channels, connector, control) = try await makeRun(recorder)
        defer { Task { await channels.close() } }
        try await channels.openBulk(.fromGuest, persist: Self.persist)
        let guest = try #require(await connector.nextGuest(.bulk))
        try await channels.sendStateRequest(.collectState)
        let request = try #require(await offPool { control.readFrame() })
        #expect(try AgentStateRequest.decode(payload: request.payload) == .collectState)
        guest.send(bytes: try Self.bytes(Self.good))
        guest.shutDown()
        var frames: [BulkFrame] = []
        while let frame = try await channels.readBulk() { frames.append(frame) }
        #expect(frames == Self.good)
        await channels.closeBulk()
        #expect(!Self.refused(recorder))
        #expect(recorder.records.contains(.disconnected(.bulk)))
    }

    @Test func nothingIsReadOrSentWithoutATransferTheHostOpened() async throws {
        let recorder = Recorder()
        let (channels, connector, control) = try await makeRun(recorder)
        defer { withExtendedLifetime(control) { Task { await channels.close() } } }
        await #expect(throws: AviaryError.self) { _ = try await channels.readBulk() }
        await #expect(throws: AviaryError.self) { try await channels.writeBulk(.abort) }
        await #expect(throws: AviaryError.self) {
            try await channels.sendStateRequest(.collectState)
        }
        // A request must match the open transfer's direction.
        try await channels.openBulk(.toGuest, persist: Self.persist)
        await #expect(throws: AviaryError.self) {
            try await channels.sendStateRequest(.collectState)
        }
        await #expect(throws: AviaryError.self) { _ = try await channels.readBulk() }
        await channels.closeBulk()
        // The bulk port is never opened by the channels on their own.
        #expect(connector.connections(.bulk) == 1)
    }

    @Test func aGuestThatSendsDuringARestoreIsRefused() async throws {
        let recorder = Recorder()
        let (channels, connector, control) = try await makeRun(recorder)
        defer { withExtendedLifetime(control) { Task { await channels.close() } } }
        try await channels.openBulk(.toGuest, persist: Self.persist)
        let guest = try #require(await connector.nextGuest(.bulk))
        guest.send(bytes: try Self.bytes(Self.good))
        for _ in 0..<500 where !Self.refused(recorder) {
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(Self.refused(recorder))
        await #expect(throws: AviaryError.self) {
            try await channels.writeBulk(.end(files: 0, bytes: 0, skipped: 0))
        }
        #expect(await offPool { guest.waitForEndOfStream() })
        await channels.closeBulk()
        // A guest that broke the rules gets no second transfer on this boot.
        await #expect(throws: AviaryError.self) {
            try await channels.openBulk(.fromGuest, persist: Self.persist)
        }
    }

    @Test func bytesAfterTheEndFrameAreRefused() async throws {
        let recorder = Recorder()
        let (channels, connector, control) = try await makeRun(recorder)
        defer { withExtendedLifetime(control) { Task { await channels.close() } } }
        try await channels.openBulk(.fromGuest, persist: Self.persist)
        let guest = try #require(await connector.nextGuest(.bulk))
        try await channels.sendStateRequest(.collectState)
        guest.send(bytes: try Self.bytes(Self.good + [.data([9])]))
        guest.shutDown()
        await #expect(throws: AviaryError.self) {
            while try await channels.readBulk() != nil {}
        }
        #expect(Self.refused(recorder))
    }

    @Test func aRecordOutsideThePersistEntriesIsRefused() async throws {
        let recorder = Recorder()
        let (channels, connector, control) = try await makeRun(recorder)
        defer { withExtendedLifetime(control) { Task { await channels.close() } } }
        try await channels.openBulk(.fromGuest, persist: Self.persist)
        let guest = try #require(await connector.nextGuest(.bulk))
        try await channels.sendStateRequest(.collectState)
        guest.send(
            bytes: try Self.bytes([.file(path: ".ssh/id_ed25519", mode: 0o600, size: 1)]))
        await #expect(throws: AviaryError.self) { _ = try await channels.readBulk() }
        #expect(Self.refused(recorder))
        #expect(await offPool { guest.waitForEndOfStream() })
    }

    @Test func aSaveThatEndsBeforeItsEndFrameFails() async throws {
        let recorder = Recorder()
        let (channels, connector, control) = try await makeRun(recorder)
        defer { withExtendedLifetime(control) { Task { await channels.close() } } }
        try await channels.openBulk(.fromGuest, persist: Self.persist)
        let guest = try #require(await connector.nextGuest(.bulk))
        try await channels.sendStateRequest(.collectState)
        guest.send(bytes: try Self.bytes(Array(Self.good.prefix(2))))
        guest.shutDown()
        _ = try await channels.readBulk()
        _ = try await channels.readBulk()
        await #expect(throws: AviaryError.self) { _ = try await channels.readBulk() }
    }

    @Test func closeBulkEndsAReadThatWaits() async throws {
        let recorder = Recorder()
        let (channels, connector, control) = try await makeRun(recorder)
        defer { withExtendedLifetime(control) { Task { await channels.close() } } }
        try await channels.openBulk(.fromGuest, persist: Self.persist)
        _ = try #require(await connector.nextGuest(.bulk))
        let reading = Task { try await channels.readBulk() }
        try await Task.sleep(for: .milliseconds(50))
        await channels.closeBulk()
        await #expect(throws: AviaryError.self) { _ = try await reading.value }
    }

    /// Plan ruling T16, C-5: 256 MiB, the largest state, moves well inside the transfer's limit
    /// of 60 seconds. At the VM's rate limit (8 MiB/s after a 16 MiB burst) it needed 30.
    @Test func aStateOf256MiBIsNotHeldBackByTheRateLimit() async throws {
        let recorder = Recorder()
        let (channels, connector, control) = try await makeRun(recorder)
        defer { withExtendedLifetime(control) { Task { await channels.close() } } }
        try await channels.openBulk(.fromGuest, persist: Self.persist)
        let guest = try #require(await connector.nextGuest(.bulk))
        try await channels.sendStateRequest(.collectState)
        let chunk = 128 * 1024
        let fileBytes = BulkLimits.fileBytes
        let files = BulkLimits.totalBytes / fileBytes
        let data = try BulkFrame.data([UInt8](repeating: 7, count: chunk)).frame().encoded()
        var headers: [[UInt8]] = []
        for index in 0..<files {
            headers.append(
                try BulkFrame.file(path: ".claude/f\(index)", mode: 0o600, size: fileBytes)
                    .frame().encoded())
        }
        let end = try BulkFrame.end(files: files, bytes: files * fileBytes, skipped: 0)
            .frame().encoded()
        let clock = ContinuousClock()
        let begin = clock.now
        DispatchQueue.global().async {
            for header in headers {
                guard guest.send(bytes: header) else { return }
                for _ in 0..<(fileBytes / chunk) {
                    guard guest.send(bytes: data) else { return }
                }
            }
            _ = guest.send(bytes: end)
            guest.shutDown()
        }
        var bytes = 0
        while let frame = try await channels.readBulk() {
            if case .data(let payload) = frame { bytes += payload.count }
        }
        let took = clock.now - begin
        #expect(bytes == BulkLimits.totalBytes)
        #expect(took < .seconds(20), "took \(took)")
        #expect(!recorder.records.contains(.rateLimited(.bulk)))
        await channels.closeBulk()
    }

    @Test func aBuildVMHasNoBulkChannel() async throws {
        let connector = TestConnector(listening: [.control, .events, .bulk])
        let channels = GuestChannels(
            connector: connector, settings: Fixture.fastSettings(), handlers: Recorder().handlers)
        await channels.start()
        defer { Task { await channels.close() } }
        await #expect(throws: AviaryError.self) {
            try await channels.openBulk(.fromGuest, persist: Self.persist)
        }
        #expect(connector.attempts(.bulk) == 0)
    }
}

/// Runs a blocking wait of the fake guest on a dispatch thread, so it never holds a thread of
/// the shared pool that the channels need to answer.
private func offPool<T: Sendable>(_ body: @escaping @Sendable () -> T) async -> T {
    await withCheckedContinuation { waiter in
        DispatchQueue.global().async { waiter.resume(returning: body()) }
    }
}

/// Plan ruling T16, point 6: the virtio connect has a time limit, and a late answer is dropped.
@Suite struct ConnectRaceTests {
    private final class Probe: GuestConnection {
        let closed = Mutex(0)
        func read(maxLength: Int) async throws(AviaryError) -> [UInt8] { [] }
        func write(_ bytes: [UInt8]) async throws(AviaryError) {}
        func close() { closed.withLock { $0 += 1 } }
    }

    private static let queue = DispatchQueue(label: "connect-race-test")

    private static func timedOut() -> AviaryError {
        AviaryError(.invalidState, message: "timed out")
    }

    @Test func aConnectThatNeverAnswersEndsAtTheLimit() async {
        let clock = ContinuousClock()
        let begin = clock.now
        let result = await ConnectRace.run(
            limit: .milliseconds(100), queue: Self.queue, start: { _ in },
            late: { _ in }, timedOut: Self.timedOut)
        guard case .failure(let error) = result else {
            Issue.record("a connect that never answered succeeded")
            return
        }
        #expect(error.message == "timed out")
        #expect(clock.now - begin < .seconds(5))
    }

    @Test func aConnectionThatComesAfterTheLimitIsClosed() async throws {
        let probe = Probe()
        let answer = Mutex<(@Sendable (Result<any GuestConnection, AviaryError>) -> Void)?>(nil)
        let result = await ConnectRace.run(
            limit: .milliseconds(50), queue: Self.queue,
            start: { callback in answer.withLock { $0 = callback } },
            late: { $0.close() }, timedOut: Self.timedOut)
        guard case .failure = result else {
            Issue.record("expected the limit")
            return
        }
        // The framework calls back late, with a connection and then once more with a failure.
        let callback = try #require(answer.withLock { $0 })
        callback(.success(probe))
        callback(.failure(Self.timedOut()))
        #expect(probe.closed.withLock { $0 } == 1)
    }

    @Test func aConnectionInTimeIsKeptOpen() async throws {
        let probe = Probe()
        let result = await ConnectRace.run(
            limit: .seconds(30), queue: Self.queue, start: { $0(.success(probe)) },
            late: { $0.close() }, timedOut: Self.timedOut)
        let connection = try result.get()
        #expect(connection as? Probe === probe)
        #expect(probe.closed.withLock { $0 } == 0)
    }
}
