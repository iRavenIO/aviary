import AviaryKit
import CryptoKit
import Darwin
import Foundation

// Helpers of the two M4 apply scenarios (plan task 14): a connection to the harness daemon over
// XPC, the run that appeared in `runs/`, the change set of a run with all its rows, and the file
// modes the plain hashes of `RunKit` leave out.

enum ApplyKit {
    /// A connection to the daemon the session started, by the service name the runner computed.
    /// It uses the debug peer policy: the same user, as the CLI does in this harness.
    static func connect(_ session: HostSession) -> DaemonConnection {
        DaemonConnection(machServiceName: session.layout.service, policy: .debug())
    }

    /// The run folder that appeared in `runs/` after `before`.
    static func newRun(dataRoot: URL, before: Set<String>) async throws -> String {
        let runs = dataRoot.appendingPathComponent("runs", isDirectory: true)
        let clock = ContinuousClock()
        let end = clock.now.advanced(by: .seconds(60))
        while clock.now < end {
            if let name = RunKit.names(in: runs).subtracting(before).sorted().first { return name }
            try await Task.sleep(for: .milliseconds(250))
        }
        throw ScenarioFailure("No new run folder appeared in \(runs.path).")
    }

    /// The run's change set, once the daemon has stored it after the run (up to 120 seconds).
    static func waitForChangeSet(_ daemon: DaemonConnection, run: String) async throws
        -> ChangeSetSummary
    {
        let clock = ContinuousClock()
        let end = clock.now.advanced(by: .seconds(120))
        while clock.now < end {
            if let found = try? await daemon.changeSets(runId: run), let first = found.first {
                return first
            }
            try await Task.sleep(for: .seconds(1))
        }
        throw ScenarioFailure("The change set of \(run) was not stored in 120 seconds.")
    }

    /// Every row of a change set, page by page.
    static func allRows(_ daemon: DaemonConnection, run: String, changeSet: String) async throws
        -> (summary: ChangeSetSummary, rows: [ChangeRow])
    {
        var rows: [ChangeRow] = []
        var after: String?
        var summary: ChangeSetSummary?
        repeat {
            let page = try await daemon.changeSet(
                ChangeSetRequest(runId: run, changeSetId: changeSet, after: after))
            summary = page.summary
            rows += page.rows
            after = page.nextAfter
        } while after != nil
        guard let summary else { throw ScenarioFailure("The change set page had no summary.") }
        return (summary, rows)
    }

    /// An apply or an undo as a value: the result, or the error the daemon answered.
    enum Outcome {
        case result(ApplyResult)
        case failed(String)

        var result: ApplyResult? {
            if case .result(let value) = self { return value }
            return nil
        }

        var text: String {
            switch self {
            case .result(let value):
                return "\(value.status.rawValue) rows "
                    + value.rows.map { "\($0.path)=\($0.outcome.rawValue)" }.joined(separator: ",")
                    + (value.error.map { " error \($0.code.rawValue)" } ?? "")
            case .failed(let text): return "refused: \(text)"
            }
        }
    }

    static func apply(
        _ daemon: DaemonConnection, run: String, changeSet: String, selections: [String]
    ) async -> Outcome {
        do {
            return .result(
                try await daemon.apply(
                    ApplyChangesRequest(
                        runId: run, changeSetId: changeSet, selections: selections)))
        } catch {
            return .failed("\(error)")
        }
    }

    static func undo(_ daemon: DaemonConnection, run: String, apply: String) async -> Outcome {
        do {
            return .result(try await daemon.undo(ApplyRef(runId: run, applyId: apply)))
        } catch {
            return .failed("\(error)")
        }
    }

    /// The hash of a text, as `RunKit.hashes` writes it for a regular file.
    static func sha(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// The permission bits (with setuid, setgid and sticky) of every entry, by relative path.
    /// Uses `lstat` only; nothing is opened.
    static func modes(of folder: URL) throws -> [String: Int] {
        var result: [String: Int] = [:]
        for path in try FileManager.default.subpathsOfDirectory(atPath: folder.path) {
            var info = stat()
            guard lstat(folder.appendingPathComponent(path).path, &info) == 0 else { continue }
            result[path] = Int(info.st_mode & 0o7777)
        }
        return result
    }

    /// Entries that must never arrive in the project: symlinks, FIFOs and other special files,
    /// and any setuid or setgid bit. Uses `lstat` only; nothing is opened.
    static func dangerous(in folder: URL) throws -> [String] {
        var found: [String] = []
        for path in try FileManager.default.subpathsOfDirectory(atPath: folder.path) {
            var info = stat()
            guard lstat(folder.appendingPathComponent(path).path, &info) == 0 else { continue }
            let kind = info.st_mode & S_IFMT
            if kind != S_IFREG && kind != S_IFDIR { found.append("\(path) (type \(kind))") }
            if info.st_mode & (S_ISUID | S_ISGID) != 0 {
                found.append("\(path) (setuid or setgid)")
            }
        }
        return found
    }
}
