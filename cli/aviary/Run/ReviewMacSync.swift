import AviaryKit
import Foundation

/// The Mac sync part of `aviary review` (next version plan, E6): the files the run brought in
/// from the Mac, the files changed on both sides, and `--take-mac`.
extension ReviewCommand {
    /// The newest notice of the run, or nil when there is none or the events cannot be read. A
    /// failed read costs only these lines.
    static func latestMacNotice(runId: String, _ connection: DaemonConnection) async
        -> MacCopyChange?
    {
        let request = EventsRequest(
            runId: runId, limit: EventsRequest.maxLimit, kinds: [.system],
            tail: EventsRequest.maxTail)
        guard let page = try? await connection.events(request) else { return nil }
        return MacCopyChange.notices(in: page.events).last
    }

    /// "Synced from the Mac: 3 files.", the line of a walk cut at its limit and the list
    /// "Changed on both sides:", when there is something to say.
    static func syncLines(_ notice: MacCopyChange) -> [String] {
        var lines: [String] = []
        if notice.synced > 0 {
            lines.append(
                "Synced from the Mac: \(notice.synced) \(notice.synced == 1 ? "file" : "files").")
        }
        if notice.incomplete {
            lines.append("Some files were not checked: the project is too large to watch fully.")
        }
        if !notice.conflicts.isEmpty {
            lines.append("Changed on both sides (take one with --take-mac <path>):")
            for path in notice.conflicts {
                lines.append("  " + SafeText.clean(path, keepNewlines: false))
            }
        }
        return lines
    }

    static func printSync(runId: String, _ connection: DaemonConnection, _ context: CLIContext)
        async
    {
        guard let notice = await latestMacNotice(runId: runId, connection) else { return }
        for line in syncLines(notice) { context.print(line) }
    }

    static func take(
        _ path: String, runId: String, _ connection: DaemonConnection, _ context: CLIContext
    ) async -> Int32 {
        do {
            let done = try await connection.takeMacVersion(
                TakeMacVersionRequest(runId: runId, path: path))
            context.print(
                "Took the Mac's version of " + SafeText.clean(done.path, keepNewlines: false)
                    + ".")
            return ExitStatus.valid
        } catch let error as AviaryError {
            context.printError(RunText.prefix + SafeText.block(error.description, indent: "  "))
            return RunExit.status(for: error)
        } catch {
            context.printError(RunText.prefix + "the Mac's version could not be taken.")
            return ExitStatus.failure
        }
    }
}
