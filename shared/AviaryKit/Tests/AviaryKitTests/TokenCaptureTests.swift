import Foundation
import XCTest

@testable import AviaryKit

// First-test fixes F1 (C51, C62): the shared token reader and the capture run. No test waits on
// the clock: the quiet time goes through an injected sleeper.

private let prefix = "sk-ant-oat01-"
private let body = "AbCdEf0123456789_-ZyXwVu9876543210QrStUv"
private let sample = prefix + body

/// A command that prints what the test gives it and ends with the test's status.
private final class FakeProcess: SignInHostProcess, @unchecked Sendable {
    let output: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation
    private let lock = NSLock()
    private var code: Int32?
    private var waiters: [CheckedContinuation<Int32, Never>] = []
    private var ended = false
    var terminated: Bool { lock.withLock { ended } }

    init() { (output, continuation) = AsyncStream.makeStream(of: Data.self) }

    func emit(_ text: String) { continuation.yield(Data(text.utf8)) }
    func exit(_ status: Int32) {
        continuation.finish()
        let pending = lock.withLock { () -> [CheckedContinuation<Int32, Never>] in
            code = status
            defer { waiters = [] }
            return waiters
        }
        for waiter in pending { waiter.resume(returning: status) }
    }
    func send(_ bytes: Data) {}
    func resize(columns: Int, rows: Int) {}
    func terminate() {
        lock.withLock { ended = true }
        continuation.finish()
    }
    func waitForExit() async -> Int32 {
        await withCheckedContinuation { waiter in
            let ready = lock.withLock { () -> Int32? in
                if let code { return code }
                waiters.append(waiter)
                return nil
            }
            if let ready { waiter.resume(returning: ready) }
        }
    }
}

private final class FakeHost: SignInHostCommand, @unchecked Sendable {
    let process = FakeProcess()
    private let lock = NSLock()
    private var asked: [Int] = []
    /// Read under the lock: the capture starts the command from another thread.
    var columns: [Int] { lock.withLock { asked } }
    var failStart = false
    func start(argv: [String], columns: Int, rows: Int) throws -> any SignInHostProcess {
        lock.withLock { asked.append(columns) }
        if failStart {
            throw AviaryError(.internal, message: "Could not start the sign-in command.")
        }
        return process
    }
}

/// A sleeper the test releases by hand; it records each wait.
private final class GateSleeper: @unchecked Sendable {
    private let lock = NSLock()
    private var waits: [CheckedContinuation<Void, Error>] = []
    private var recorded: [Duration] = []
    /// Read under the lock: the capture appends from another thread.
    var durations: [Duration] { lock.withLock { recorded } }

    var sleeper: TokenCapture.Sleeper {
        { duration in
            try await withCheckedThrowingContinuation { continuation in
                self.lock.withLock {
                    self.recorded.append(duration)
                    self.waits.append(continuation)
                }
            }
        }
    }
    var count: Int { lock.withLock { waits.count } }
    /// Releases the newest wait.
    func fireLast() {
        let wait = lock.withLock { waits.popLast() }
        wait?.resume()
    }
}

private final class Collected: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    func add(_ chunk: Data) { lock.withLock { data.append(chunk) } }
    var all: Data { lock.withLock { data } }
}

/// Waits until `condition` is true, yielding to other tasks; bounded by steps, not by time.
private func until(_ condition: () -> Bool) async {
    for _ in 0..<100_000 where !condition() { await Task.yield() }
}

final class TokenCaptureTests: XCTestCase {
    // MARK: Reader

    func testReadsTokenFromSplitChunks() {
        let reader = SignInTokenReader(tokenPrefix: prefix)
        let bytes = Array("Your token: \u{1B}[1m\(sample)\u{1B}[0m\r\n".utf8)
        for byte in bytes { reader.feed(Data([byte])) }
        XCTAssertEqual(reader.token, Data(sample.utf8))
    }

    func testTokenWrappedAt80ColumnsIsNotReadWhole() {
        let reader = SignInTokenReader(tokenPrefix: prefix)
        let wrapped = String(sample.prefix(20)) + "\r\n" + String(sample.dropFirst(20))
        reader.feed(Data(wrapped.utf8))
        reader.finish()
        XCTAssertNotEqual(reader.token, Data(sample.utf8))
    }

    func testReaderDescriptionAndMirrorHoldNoToken() {
        let reader = SignInTokenReader(tokenPrefix: prefix)
        reader.feed(Data((sample + " ").utf8))
        XCTAssertTrue(reader.hasToken)
        var dumped = ""
        dump(reader, to: &dumped)
        for text in ["\(reader)", String(reflecting: reader), dumped] {
            XCTAssertFalse(text.contains(body), "token text leaked: \(text.count) chars")
        }
    }

    func testReaderClearZeroesBuffers() {
        let reader = SignInTokenReader(tokenPrefix: prefix)
        reader.feed(Data((sample + " " + prefix + "partial").utf8))
        reader.clear()
        XCTAssertTrue(reader.storageForTests().allSatisfy { $0 == 0 })
    }

    // MARK: Capture run

    func testRunAsksForAtLeast200Columns() async throws {
        let host = FakeHost()
        let capture = TokenCapture(host: host, sleep: GateSleeper().sleeper)
        let task = Task {
            try await capture.run(
                argv: ["claude", "setup-token"], tokenPrefix: prefix,
                columns: 80, onOutput: { _ in })
        }
        await until { !host.columns.isEmpty }
        host.process.exit(1)
        let outcome = try await task.value
        XCTAssertEqual(host.columns, [200])
        XCTAssertEqual(outcome, .ended(exitCode: 1))
    }

    func testEndsWithTokenOnStatusZeroAndCopiesOutput() async throws {
        let host = FakeHost()
        let gate = GateSleeper()
        let shown = Collected()
        let capture = TokenCapture(host: host, sleep: gate.sleeper)
        let task = Task {
            try await capture.run(argv: ["claude"], tokenPrefix: prefix, onOutput: shown.add)
        }
        await until { !host.columns.isEmpty }
        host.process.emit("Token: ")
        host.process.emit(String(sample.prefix(15)))
        host.process.emit(String(sample.dropFirst(15)) + "\r\n")
        host.process.exit(0)
        let outcome = try await task.value
        XCTAssertEqual(outcome, .token(Data(sample.utf8)))
        XCTAssertEqual(String(decoding: shown.all, as: UTF8.self), "Token: \(sample)\r\n")
        XCTAssertTrue(host.process.terminated)
        XCTAssertEqual(capture.readerStorageForTests()?.allSatisfy { $0 == 0 }, true)
    }

    func testTokenWithNonZeroStatusKeepsNothing() async throws {
        let host = FakeHost()
        let capture = TokenCapture(host: host, sleep: GateSleeper().sleeper)
        let task = Task {
            try await capture.run(argv: ["claude"], tokenPrefix: prefix, onOutput: { _ in })
        }
        await until { !host.columns.isEmpty }
        host.process.emit(sample + "\n")
        host.process.exit(2)
        let outcome = try await task.value
        XCTAssertEqual(outcome, .endedWithoutToken(exitCode: 2))
        XCTAssertEqual(capture.readerStorageForTests()?.allSatisfy { $0 == 0 }, true)
    }

    func testEndsWithTokenAfterQuietTimeWithInjectedClock() async throws {
        let host = FakeHost()
        let gate = GateSleeper()
        let capture = TokenCapture(host: host, sleep: gate.sleeper)
        let task = Task {
            try await capture.run(argv: ["claude"], tokenPrefix: prefix, onOutput: { _ in })
        }
        await until { !host.columns.isEmpty }
        host.process.emit("Before: no token here\n")
        await Task.yield()
        XCTAssertEqual(gate.count, 0, "no quiet time without a token")
        host.process.emit(sample + "\n")
        await until { gate.count == 1 }
        XCTAssertEqual(gate.durations.last, .milliseconds(1500))
        // More output restarts the quiet time; the old wait no longer ends the run.
        host.process.emit("Store this token safely.\n")
        await until { gate.durations.count == 2 }
        gate.fireLast()
        let outcome = try await task.value
        XCTAssertEqual(outcome, .token(Data(sample.utf8)))
        XCTAssertTrue(host.process.terminated, "the command is ended after the quiet time")
    }

    func testStartFailureHoldsNoOutput() async {
        let host = FakeHost()
        host.failStart = true
        let capture = TokenCapture(host: host, sleep: GateSleeper().sleeper)
        do {
            _ = try await capture.run(argv: ["claude"], tokenPrefix: prefix, onOutput: { _ in })
            XCTFail("expected a failure")
        } catch {
            XCTAssertFalse("\(error)".contains(prefix))
        }
    }

    // MARK: Negative: no token text anywhere but the token case

    func testDescriptionsHoldNoToken() {
        let outcome = TokenCaptureOutcome.token(Data(sample.utf8))
        var dumped = ""
        dump(outcome, to: &dumped)
        let capture = TokenCapture(host: FakeHost())
        for text in [
            "\(outcome)", String(reflecting: outcome), dumped, "\(capture)",
            String(reflecting: capture),
        ] {
            XCTAssertFalse(text.contains(body), "token text leaked")
            XCTAssertFalse(text.contains(prefix), "token prefix leaked")
        }
    }

    func testLiveCommandRefusesPathsAndOptions() {
        let host = LiveSignInHostCommand(environment: ["PATH": "/usr/bin"], home: "/tmp/none")
        for argv in [["/bin/sh", "-c", "x"], ["-x"], ["A=b", "c"], ["claude", "a\0b"], []] {
            XCTAssertThrowsError(try host.start(argv: argv, columns: 200, rows: 24))
        }
    }
}
