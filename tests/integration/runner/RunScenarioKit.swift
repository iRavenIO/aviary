import CryptoKit
import Darwin
import Foundation

// Helpers the run scenarios share: pass and fail lines with measured values, file hashes that
// never follow a link, and the steps every run scenario lists for the dry run.

/// Collects the checks of one scenario. Each check prints one line and writes one result event.
/// `finish` fails the scenario when any check failed, so one run shows every problem.
final class Checks {
    private let log: ResultLog
    private(set) var failures: [String] = []
    private(set) var count = 0

    init(log: ResultLog) { self.log = log }

    func expect(_ ok: Bool, _ id: String, _ what: String, measured: String) {
        count += 1
        print("  \(ok ? "pass" : "FAIL") \(id): \(what) (measured: \(measured))")
        log.event(
            "check",
            [
                "id": .string(id), "what": .string(what), "measured": .string(measured),
                "passed": .bool(ok),
            ])
        if !ok { failures.append("\(id): \(what) (measured: \(measured))") }
    }

    func finish() throws {
        guard failures.isEmpty else {
            throw ScenarioFailure(
                "\(failures.count) of \(count) checks failed:\n  - "
                    + failures.joined(separator: "\n  - "))
        }
    }
}

enum RunKit {
    /// The runner's own limits. No product timeout ends a run (B18).
    static let promptLimit: Duration = .seconds(180)
    static let exitLimit: Duration = .seconds(120)
    /// The cold start budget of the specification (spec 16.3 and the performance table).
    static let coldStartBudget: Duration = .seconds(15)

    static let steps = [
        "Check the gate, the roots and free disk; make a scenario root under ~/Library/Caches "
            + "(refused inside the real ~/.aviary or Application Support/Aviary)",
        "Build the base image with the real guest, register aviaryd as the runner's service with "
            + "launchctl (ruling R3) and wait until `aviary ps` answers",
        "Run once to build the project image (not timed)",
    ]
    static let end =
        "Stop the daemon (launchd sends SIGTERM, then SIGKILL), remove the scenario root, also "
        + "when a check failed or the runner was interrupted"

    /// Waits for the bash prompt of a pty run by asking it to print a sum.
    static func waitForShell(_ program: DrivenProgram) async throws -> Int {
        program.send("echo READY-$((40+2))\n")
        return try await program.wait(
            for: "READY-42", timeout: promptLimit, what: "Waiting for the agent's shell")
    }

    /// File hashes of a folder, by relative path. A link is recorded by its target; nothing is
    /// followed or opened except regular files.
    static func hashes(of folder: URL) throws -> [String: String] {
        let fm = FileManager.default
        var result: [String: String] = [:]
        for path in try fm.subpathsOfDirectory(atPath: folder.path) {
            let url = folder.appendingPathComponent(path)
            var info = stat()
            guard lstat(url.path, &info) == 0 else { continue }
            switch info.st_mode & S_IFMT {
            case S_IFLNK:
                result[path] =
                    "link:" + ((try? fm.destinationOfSymbolicLink(atPath: url.path)) ?? "?")
            case S_IFREG:
                let data = try Data(contentsOf: url)
                result[path] = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            case S_IFDIR:
                result[path] = "dir"
            default:
                result[path] = "special:\(info.st_mode & S_IFMT)"
            }
        }
        return result
    }

    /// The folder names in `url`, or none.
    static func names(in url: URL) -> Set<String> {
        Set((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? [])
    }

    /// The `workspace` folder of the run that appeared in `runs/` after `before`. The workspace
    /// moves there after the VM stops, so this waits.
    static func newWorkspace(dataRoot: URL, before: Set<String>) async throws -> URL {
        let runs = dataRoot.appendingPathComponent("runs", isDirectory: true)
        let clock = ContinuousClock()
        let end = clock.now.advanced(by: .seconds(60))
        while clock.now < end {
            for name in names(in: runs).subtracting(before) {
                let workspace = runs.appendingPathComponent(name).appendingPathComponent(
                    "workspace")
                if FileManager.default.fileExists(atPath: workspace.path) { return workspace }
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        throw ScenarioFailure("No new runs/<run-id>/workspace folder appeared in \(runs.path).")
    }

    /// `KEY:value` lines of a program's output as a dictionary. The last value of a key wins.
    static func fields(_ text: String) -> [String: String] {
        var result: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            guard let colon = line.firstIndex(of: ":") else { continue }
            result[String(line[..<colon])] = String(line[line.index(after: colon)...])
                .trimmingCharacters(in: .whitespaces)
        }
        return result
    }
}
