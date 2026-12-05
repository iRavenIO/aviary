import AviaryKit
import Foundation

/// `aviary context <run> files` and `show` (plan `docs/plans/context-plan.md`, stage 3,
/// rulings S6, S7, S9). The daemon's answer is untrusted: every text is cleaned here.
extension ContextUseCommand {
    /// The words for the state of an entry.
    static func stateWords(_ status: ContextEntryStatus) -> String {
        switch status {
        case .ok: "ok"
        case .notFound: "not there"
        case .refused: "refused"
        case .failed: "failed"
        }
    }

    /// `text` for a terminal: every control character except newline and tab, and every bidi
    /// mark, becomes U+FFFD. Nothing is dropped, so the text keeps its length and the reader
    /// sees where something was.
    static func terminalSafe(_ text: String) -> String {
        var out = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x0A, 0x09:
                out.append(scalar)
            case 0x00...0x1F, 0x7F...0x9F, 0x061C, 0x200E, 0x200F, 0x202A...0x202E,
                0x2066...0x2069:
                out.append("\u{FFFD}")
            default:
                out.append(scalar)
            }
        }
        return String(out)
    }

    /// The listing as plain text: one line per entry, then one per file.
    static func filesText(_ reply: ContextFilesReply, runId: String) -> String {
        let run = SafeText.clean(runId, keepNewlines: false)
        guard !reply.entries.isEmpty else {
            return "The agent's definition of run \(run) names no context files."
        }
        func clean(_ text: String) -> String { SafeText.clean(text, keepNewlines: false) }
        var lines = ["Context files of run \(run)"]
        let header = table(
            reply.entries.map { [clean($0.id), clean($0.title), stateWords($0.status)] })
        for (entry, line) in zip(reply.entries, header) {
            lines.append(line)
            let rows = entry.files.enumerated().map { index, file in
                [
                    "\(index)", file.name.isEmpty ? "(the file)" : clean(file.name),
                    "\(number(Int64(file.size))) bytes",
                ]
            }
            lines += table(rows).map { "  " + $0 }
        }
        return lines.joined(separator: "\n")
    }

    /// The JSON form: the daemon's reply, with sorted keys. JSON escapes control characters.
    static func prettyJSON<T: Encodable>(_ value: T) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(value) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }

    func listFiles(connection: DaemonConnection, context: CLIContext) async -> Int32 {
        let reply: ContextFilesReply
        do {
            reply = try await connection.contextFiles(ContextFilesRequest(runId: runId))
        } catch {
            return SettingsCommand.report(
                error, what: "the context files could not be listed.", context: context)
        }
        context.print(
            json ? Self.prettyJSON(reply) : Self.filesText(reply, runId: runId))
        return ExitStatus.valid
    }

    func showFile(connection: DaemonConnection, context: CLIContext) async -> Int32 {
        guard rest.count == 1 || rest.count == 2 else {
            context.printError(
                RunText.prefix + "show needs an entry and, if you like, a file number: "
                    + "aviary context <run> show <entry> [<number>]")
            return ExitStatus.usage
        }
        var index = 0
        if rest.count == 2 {
            guard let value = Int(rest[1]), value >= 0 else {
                context.printError(
                    RunText.prefix + "the file number must be a whole number, 0 or more")
                return ExitStatus.usage
            }
            index = value
        }
        let reply: ContextFileReply
        do {
            reply = try await connection.readContextFile(
                ContextFileRequest(runId: runId, entry: rest[0], index: index))
        } catch {
            return SettingsCommand.report(
                error, what: "the context file could not be read.", context: context)
        }
        if json {
            context.print(Self.prettyJSON(reply))
            return ExitStatus.valid
        }
        let text = Self.terminalSafe(reply.text)
        context.print(text)
        if reply.truncated {
            context.printError(
                "Showing the first \(reply.text.utf8.count) of \(reply.size) bytes.")
        }
        return ExitStatus.valid
    }
}
