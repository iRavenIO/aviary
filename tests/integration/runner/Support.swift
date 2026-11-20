import AviaryKit
import AviaryVM
import Darwin
import Foundation
import Synchronization

// Small pieces every scenario uses: the failure type, the JSON lines of the result file, a
// timeout for the runner's own waits, and running a command.

/// Why a scenario failed. The message is printed and written to the result file.
struct ScenarioFailure: Error, CustomStringConvertible {
    let message: String

    init(_ message: String) {
        self.message = message
    }

    var description: String { message }
}

/// Throws a `ScenarioFailure` with `message` when `condition` is false.
func require(_ condition: Bool, _ message: @autoclosure () -> String) throws {
    if !condition { throw ScenarioFailure(message()) }
}

/// Turns any error into the words of a scenario failure.
func failure(_ error: any Error, while action: String) -> ScenarioFailure {
    if let failure = error as? ScenarioFailure { return failure }
    if let error = error as? AviaryError {
        return ScenarioFailure("\(action): \(error.message)")
    }
    return ScenarioFailure("\(action): \(error)")
}

// MARK: Result lines

/// One value in a result line.
enum ResultField: Sendable, Equatable, ExpressibleByStringLiteral, ExpressibleByIntegerLiteral,
    ExpressibleByBooleanLiteral, ExpressibleByFloatLiteral
{
    case string(String)
    case int(Int64)
    case double(Double)
    case bool(Bool)
    case list([String])

    init(stringLiteral value: String) { self = .string(value) }
    init(integerLiteral value: Int64) { self = .int(value) }
    init(booleanLiteral value: Bool) { self = .bool(value) }
    init(floatLiteral value: Double) { self = .double(value) }

    var jsonObject: Any {
        switch self {
        case .string(let value): return value
        case .int(let value): return value
        case .double(let value): return value
        case .bool(let value): return value
        case .list(let value): return value
        }
    }

    /// Seconds with millisecond precision.
    static func seconds(_ duration: Duration) -> ResultField {
        .double((duration.secondsValue * 1000).rounded() / 1000)
    }
}

extension Duration {
    var secondsValue: Double {
        Double(components.seconds) + Double(components.attoseconds) / 1e18
    }
}

/// The JSON lines of one scenario run: one object per line, each with `time`, `scenario` and
/// `event`. Every line is also echoed to standard error in short form.
final class ResultLog: Sendable {
    let scenario: String
    let file: URL?
    private let handle: Mutex<FileHandle?>
    private let lines = Mutex<[String]>([])
    private let echo: Bool

    /// - Parameters:
    ///   - file: the result file; created new. Nil keeps the lines in memory only (self test).
    ///   - echo: whether each line also goes to standard error.
    init(scenario: String, file: URL?, echo: Bool = true) throws {
        self.scenario = scenario
        self.file = file
        self.echo = echo
        if let file {
            guard FileManager.default.createFile(atPath: file.path, contents: nil) else {
                throw ScenarioFailure("The runner could not create its result file \(file.path).")
            }
            chmod(file.path, 0o600)
            handle = Mutex(try FileHandle(forWritingTo: file))
        } else {
            handle = Mutex(nil)
        }
    }

    /// Writes one line.
    func event(_ name: String, _ fields: [String: ResultField] = [:]) {
        var object: [String: Any] = [
            "time": ConsoleLine.timestamp(Date().epochMicroseconds),
            "scenario": scenario, "event": name,
        ]
        for (key, value) in fields { object[key] = value.jsonObject }
        let data =
            (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]))
            ?? Data("{}".utf8)
        let line = String(decoding: data, as: UTF8.self)
        lines.withLock { $0.append(line) }
        handle.withLock { $0?.write(Data((line + "\n").utf8)) }
        if echo {
            let shown = fields.keys.sorted().map { "\($0)=\(Self.shortText(fields[$0]!))" }
            let text = ([name] + shown).joined(separator: " ")
            FileHandle.standardError.write(Data("[\(scenario)] \(text)\n".utf8))
        }
    }

    /// Every line written so far.
    var allLines: [String] { lines.withLock { $0 } }

    func close() {
        handle.withLock {
            try? $0?.close()
            $0 = nil
        }
    }

    private static func shortText(_ value: ResultField) -> String {
        switch value {
        case .string(let text): return text.contains(" ") ? "\"\(text)\"" : text
        case .int(let number): return String(number)
        case .double(let number): return String(number)
        case .bool(let flag): return String(flag)
        case .list(let items): return "[" + items.joined(separator: ", ") + "]"
        }
    }
}

// MARK: Waiting

/// Runs `body` and gives up after `limit`. The limit is the runner's own, for a scenario that
/// would otherwise wait for ever. No product timeout ends a VM on its own (B18); when this one
/// passes, the scenario fails and stops its VM itself.
func withLimit<T: Sendable>(
    _ limit: Duration, _ what: String, _ body: @escaping @Sendable () async throws -> T
) async throws -> T {
    try await withThrowingTaskGroup(of: T?.self) { group in
        group.addTask { try await body() }
        group.addTask {
            try await Task.sleep(for: limit)
            return nil
        }
        defer { group.cancelAll() }
        guard let first = try await group.next() else {
            throw ScenarioFailure("\(what) ended without an answer.")
        }
        guard let value = first else {
            throw ScenarioFailure(
                "\(what) took longer than the runner's limit of \(Int(limit.secondsValue)) s.")
        }
        return value
    }
}

// MARK: Commands

/// The result of a command the runner ran.
struct CommandResult: Sendable {
    let status: Int32
    let output: String
}

/// Runs `executable` with `arguments` and waits. Standard output and standard error are read
/// together.
func runCommand(
    _ executable: String, _ arguments: [String], directory: URL? = nil,
    environment: [String: String]? = nil
) throws -> CommandResult {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    if let directory { process.currentDirectoryURL = directory }
    if let environment { process.environment = environment }
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = pipe
    process.standardInput = FileHandle.nullDevice
    do {
        try process.run()
    } catch {
        throw ScenarioFailure("The runner could not start \(executable): \(error)")
    }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return CommandResult(
        status: process.terminationStatus, output: String(decoding: data, as: UTF8.self))
}

/// Writes `text` to standard error.
func printError(_ text: String) {
    FileHandle.standardError.write(Data((text + "\n").utf8))
}

/// A byte count in GiB with one decimal, for messages.
func gibibytes(_ bytes: UInt64) -> String {
    String(format: "%.1f GiB", Double(bytes) / Double(1 << 30))
}
