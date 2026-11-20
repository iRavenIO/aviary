import AviaryKit
import AviaryVM
import Foundation
import Synchronization

// The console of each VM, as the runner reads it: health reports (ruling R10 and the later
// ruling on health reports), the probe's facts, and waiting for a line.

/// What on a console line fails a scenario (plan section 3, B14 row; task 20).
enum HealthScan {
    /// The prefix of every report of the guest's health loop (`internal/health`).
    static let reportPrefix = "aviary-health "

    /// The finding on `text`, or nil for a clean line.
    static func finding(in text: String) -> String? {
        if let range = text.range(of: reportPrefix),
            text[range.upperBound...].hasPrefix("checksum:")
                || text[range.upperBound...].hasPrefix("kernel:")
        {
            return "health report: " + String(text[range.lowerBound...])
        }
        if text.contains("Illegal instruction") {
            return "Illegal instruction: " + text
        }
        // A kernel Oops: "Internal error: Oops: ..." on arm64, "Oops: ..." elsewhere.
        if text.range(of: #"\bOops\b[:\s]"#, options: .regularExpression) != nil {
            return "kernel Oops: " + text
        }
        return nil
    }
}

/// The probe's lines (`tests/fixtures/images/probe/aviary-it-probe.sh`).
enum ProbeLines {
    static let prefix = "aviary-it-probe: "

    /// The `key=value` of a probe line, or nil for any other line.
    static func fact(in text: String) -> (key: String, value: String)? {
        guard let range = text.range(of: prefix) else { return nil }
        let body = text[range.upperBound...]
        guard let equals = body.firstIndex(of: "=") else {
            return (String(body), "")
        }
        return (String(body[..<equals]), String(body[body.index(after: equals)...]))
    }

    /// Every fact of `lines`; a key seen twice keeps its last value, except `a1-line`, whose
    /// values are joined with a line break.
    static func facts(in lines: [String]) -> [String: String] {
        var facts: [String: String] = [:]
        for line in lines {
            guard let fact = fact(in: line) else { continue }
            if fact.key == "a1-line", let earlier = facts[fact.key] {
                facts[fact.key] = earlier + "\n" + fact.value
            } else {
                facts[fact.key] = fact.value
            }
        }
        return facts
    }
}

/// Everything the runner found wrong across the VMs of one scenario. Non-empty fails it.
final class Findings: Sendable {
    private let items = Mutex<[String]>([])

    func add(_ text: String) {
        items.withLock { $0.append(text) }
    }

    var all: [String] { items.withLock { $0 } }
}

/// The console of one VM: every line, kept in memory and copied to a file in the results
/// folder (the VM's own `console.log` is deleted with its folder), with health findings sent to
/// the scenario's `Findings`.
final class ConsoleWatch: Sendable {
    let label: String
    private let lines = Mutex<[String]>([])
    private let copy: Mutex<FileHandle?>
    private let findings: Findings
    private let log: ResultLog

    init(label: String, copyTo file: URL?, findings: Findings, log: ResultLog) {
        self.label = label
        self.findings = findings
        self.log = log
        if let file, FileManager.default.createFile(atPath: file.path, contents: nil) {
            copy = Mutex(try? FileHandle(forWritingTo: file))
        } else {
            copy = Mutex(nil)
        }
    }

    /// The console sink. Called on the VM manager's console queue.
    func take(_ line: ConsoleLine) {
        take(text: line.text, logText: line.logText)
    }

    func take(text: String, logText: String? = nil) {
        lines.withLock { $0.append(text) }
        copy.withLock { $0?.write(Data((logText ?? text + "\n").utf8)) }
        if let finding = HealthScan.finding(in: text) {
            findings.add("\(label): \(finding)")
            log.event("health-finding", ["vm": .string(label), "line": .string(text)])
        }
    }

    var allLines: [String] { lines.withLock { $0 } }
    var count: Int { lines.withLock { $0.count } }

    /// The probe's facts so far.
    var facts: [String: String] { ProbeLines.facts(in: allLines) }

    /// Waits until a line after the first `from` lines matches, up to `limit`. Returns the line.
    func waitForLine(
        from start: Int = 0, limit: Duration, _ what: String,
        matching predicate: @escaping @Sendable (String) -> Bool
    ) async throws -> String {
        try await withLimit(limit, what) { [self] in
            var index = start
            while true {
                let snapshot = allLines
                while index < snapshot.count {
                    if predicate(snapshot[index]) { return snapshot[index] }
                    index += 1
                }
                try await Task.sleep(for: .milliseconds(200))
            }
        }
    }

    /// Waits for the probe's `done` line and returns its facts.
    func waitForProbe(limit: Duration = .seconds(180)) async throws -> [String: String] {
        _ = try await waitForLine(limit: limit, "The probe of \(label)") {
            $0.contains(ProbeLines.prefix + "done")
        }
        return facts
    }

    func close() {
        copy.withLock {
            try? $0?.close()
            $0 = nil
        }
    }
}
