import AviaryKit
import Darwin
import Foundation

/// `aviary context <run> export [-o <path>]` (amendment C45): the run's suggestion records
/// from `adviceRecords`, as the JSON lines the daemon gives, to standard output or to a new
/// file the person names. The daemon writes no export file; this is the only file written.
enum ContextExport {
    /// The mode of the file: the records are the person's own, so only the owner reads them.
    static let fileMode: mode_t = 0o600

    static func perform(
        runId: String, path: String?, connection: DaemonConnection, context: CLIContext
    ) async -> Int32 {
        // The daemon answers an empty text for a run it does not know, so the run is checked
        // first: an unknown run ends as in the other commands (review N3).
        do {
            _ = try await connection.getRun(runId)
        } catch {
            return SettingsCommand.report(
                error, what: "the run could not be read.", context: context)
        }
        let lines: String
        do {
            lines = try await connection.adviceRecords(AdviceRecordsRequest(runId: runId)).jsonLines
        } catch {
            return SettingsCommand.report(
                error, what: "the run's suggestion records could not be read.", context: context)
        }
        // JSON escapes the C0 controls but not C1 controls or the line and paragraph
        // separators. A text that holds one is refused whole, before anything is printed or
        // written (review N1).
        guard isSafe(lines) else {
            context.printError(
                RunText.prefix + "the run's suggestion records hold a control character; "
                    + "nothing was exported.")
            return ExitStatus.failure
        }
        let count = lines.split(separator: "\n", omittingEmptySubsequences: true).count
        guard let path else {
            // The lines go out exactly as the daemon gave them.
            if lines.isEmpty {
                context.printError(
                    RunText.prefix + "run \(SafeText.clean(runId, keepNewlines: false)) has no "
                        + "suggestion records.")
            } else {
                context.writeOutput(lines)
            }
            return ExitStatus.valid
        }
        let target = context.absolutePath(path)
        let shown = SafeText.clean(target, keepNewlines: false)
        switch write(Data(lines.utf8), to: target) {
        case .success:
            context.print(
                "Saved \(count) suggestion " + (count == 1 ? "record" : "records") + " to "
                    + shown)
            return ExitStatus.valid
        case .failure(let problem):
            context.printError(RunText.prefix + "cannot write \(shown): \(problem.text)")
            return ExitStatus.failure
        }
    }

    /// True when `text` holds no C0 control other than the line feed between records, no
    /// DEL, no C1 control (U+0080 to U+009F) and no U+2028 or U+2029.
    static func isSafe(_ text: String) -> Bool {
        text.unicodeScalars.allSatisfy { scalar in
            switch scalar.value {
            case 0x0A: return true
            case 0x00...0x1F, 0x7F...0x9F, 0x2028, 0x2029: return false
            default: return true
            }
        }
    }

    struct Problem: Error {
        var text: String
    }

    /// Creates `path` as a new file (never an existing file, never through a link) and writes
    /// `data`. A file this call created and could not fill is emptied through its descriptor.
    /// `writeBytes` is `write(2)`; a test passes one that fails.
    static func write(
        _ data: Data, to path: String,
        writeBytes: (Int32, UnsafeRawPointer, Int) -> Int = { Darwin.write($0, $1, $2) }
    ) -> Result<Void, Problem> {
        let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, fileMode)
        guard fd >= 0 else {
            let code = errno
            if code == EEXIST {
                return .failure(Problem(text: "it already exists; name a new file"))
            }
            return .failure(Problem(text: String(cString: strerror(code))))
        }
        var failure: Int32 = 0
        data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count, let base = buffer.baseAddress {
                let written = writeBytes(fd, base + offset, buffer.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    failure = errno
                    return
                }
                offset += written
            }
        }
        if failure == 0, fsync(fd) != 0 { failure = errno }
        guard failure == 0 else {
            // Emptied through the descriptor, never removed by name: another process could
            // have put a different file at the path since it was opened (review N4).
            _ = ftruncate(fd, 0)
            close(fd)
            return .failure(
                Problem(
                    text: String(cString: strerror(failure))
                        + "; an empty file was left at the path"))
        }
        if close(fd) != 0 {
            return .failure(
                Problem(
                    text: String(cString: strerror(errno))
                        + "; the file at the path may be incomplete"))
        }
        return .success(())
    }
}
