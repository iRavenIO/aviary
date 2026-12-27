import Foundation

/// The result of a program that ran to its end.
public struct ProcessResult: Sendable, Equatable {
    /// The exit status.
    public var status: Int32
    /// Standard output and standard error, joined.
    public var output: String

    /// Makes a result.
    public init(status: Int32, output: String) {
        self.status = status
        self.output = output
    }
}

/// A child process the caller started and may follow or cancel.
public protocol RunningChild: Sendable {
    /// The output lines (standard output and standard error). The stream ends when the child
    /// closed its output.
    var lines: AsyncStream<String> { get }
    /// Waits for the child to exit and returns its exit status.
    func wait() async -> Int32
    /// Sends SIGTERM to this child. It never signals any other process.
    func cancel()
    /// Sends SIGKILL to this child, for one that did not end after `cancel()`.
    func kill()
}

extension RunningChild {
    /// By default the same as `cancel()`.
    public func kill() { cancel() }
}

/// Every process the app core starts goes through this protocol, so tests start none.
public protocol ProcessRunning: Sendable {
    /// Runs `executable` to its end and returns its status and output.
    func run(_ executable: String, _ arguments: [String]) async throws -> ProcessResult
    /// Starts `executable` and returns at once with a handle to the child.
    func start(_ executable: String, _ arguments: [String]) throws -> RunningChild
}

/// The live version, over `Process`.
public struct LiveProcessRunner: ProcessRunning {
    /// Makes a runner.
    public init() {}

    /// Runs the program and collects its output.
    public func run(_ executable: String, _ arguments: [String]) async throws -> ProcessResult {
        try await Task.detached {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            try process.run()
            let data = (try? pipe.fileHandleForReading.readToEnd()) ?? Data()
            process.waitUntilExit()
            return ProcessResult(
                status: process.terminationStatus,
                output: String(decoding: data, as: UTF8.self))
        }.value
    }

    /// Starts the program with its output as a line stream.
    public func start(_ executable: String, _ arguments: [String]) throws -> RunningChild {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        let (stream, continuation) = AsyncStream<String>.makeStream()
        let splitter = LineSplitter()
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                for line in splitter.finish() { continuation.yield(line) }
                continuation.finish()
            } else {
                for line in splitter.add(data) { continuation.yield(line) }
            }
        }
        // A helper of the child can keep the pipe open after the child ended. Give the last
        // lines a moment, then end the stream so the caller does not wait for ever.
        let reading = pipe.fileHandleForReading
        process.terminationHandler = { _ in
            DispatchQueue.global().asyncAfter(deadline: .now() + 1) {
                reading.readabilityHandler = nil
                for line in splitter.finish() { continuation.yield(line) }
                continuation.finish()
            }
        }
        do {
            try process.run()
        } catch {
            reading.readabilityHandler = nil
            continuation.finish()
            throw error
        }
        return LiveChild(process: process, lines: stream)
    }
}

/// Cuts a byte stream into lines.
final class LineSplitter: @unchecked Sendable {
    private let lock = NSLock()
    private var pending = Data()

    /// Adds bytes and returns the lines they completed.
    func add(_ data: Data) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        pending.append(data)
        var out: [String] = []
        while let index = pending.firstIndex(of: 0x0A) {
            out.append(String(decoding: pending[pending.startIndex..<index], as: UTF8.self))
            pending = Data(pending[pending.index(after: index)...])
        }
        return out
    }

    /// Returns the last partial line, if any.
    func finish() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        defer { pending = Data() }
        return pending.isEmpty ? [] : [String(decoding: pending, as: UTF8.self)]
    }
}

/// A child started by `LiveProcessRunner`.
final class LiveChild: RunningChild, @unchecked Sendable {
    private let process: Process
    let lines: AsyncStream<String>

    init(process: Process, lines: AsyncStream<String>) {
        self.process = process
        self.lines = lines
    }

    func wait() async -> Int32 {
        let process = self.process
        return await Task.detached {
            process.waitUntilExit()
            return process.terminationStatus
        }.value
    }

    func cancel() {
        if process.isRunning { process.terminate() }
    }

    func kill() {
        if process.isRunning { Foundation.kill(process.processIdentifier, SIGKILL) }
    }
}
