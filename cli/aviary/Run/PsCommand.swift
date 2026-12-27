import ArgumentParser
import AviaryKit
import Foundation

/// `aviary ps`: list the active runs with their posture. Spec is silent on what the
/// posture holds; the plainest reading is the run's security profile, the `profile` of the
/// summary (strict, balanced and so on), which names its filesystem, network and apply stance.
struct PsCommand: ContextCommand {
    static let configuration = CommandConfiguration(
        commandName: "ps", abstract: "List the active runs.")

    @Flag(help: "Print JSON in place of the table.")
    var json = false

    func perform(in context: CLIContext) async -> Int32 {
        await perform(in: context, services: .live(context: context))
    }

    func perform(in context: CLIContext, services: RunServices) async -> Int32 {
        let connection: DaemonConnection
        switch await services.launcher.connect() {
        case .success(let made): connection = made
        case .failure(let failure):
            context.printError(
                RunText.prefix + "the Aviary daemon is not available: "
                    + SafeText.clean(failure.reason, keepNewlines: false))
            return RunExit.unavailable
        }
        defer { connection.close() }
        do {
            let live: [RunState] = [.queued, .starting, .running, .paused]
            var runs = try await connection.listRuns(RunListRequest(states: live))
            // A kept run that waits for its restart has ended, and a person must still find it
            // to stop it.
            // With the rule `always` it waits after its agent ended too, as completed. That list is
            // asked for by itself, so many completed runs push no other one out.
            var ended = try await connection.listRuns(
                RunListRequest(states: [.interrupted, .failed], keepRunning: true, limit: 200))
            ended += try await connection.listRuns(
                RunListRequest(states: [.completed], keepRunning: true, limit: 200))
            let listed = Set(runs.map(\.id))
            runs += ended.filter {
                $0.state.isEnded && $0.keepRunning == true && !listed.contains($0.id)
            }
            if json {
                do {
                    context.print(try ListSupport.json(runs.map(RunJSON.init)))
                } catch {
                    context.printError(RunText.prefix + "the runs could not be written as JSON.")
                    return ExitStatus.failure
                }
                return ExitStatus.valid
            }
            context.print(Self.table(runs, style: context.listStyle))
            return ExitStatus.valid
        } catch let error as AviaryError {
            context.printError(RunText.prefix + SafeText.block(error.description, indent: "  "))
            return RunExit.status(for: error)
        } catch {
            context.printError(RunText.prefix + "the runs could not be listed.")
            return ExitStatus.failure
        }
    }

    /// One run in the JSON form: the raw values, escaped by the encoder. The table shows no
    /// token counts and `RunSummary` carries none, so there are none here.
    struct RunJSON: Encodable, Equatable {
        var id: String
        var name: String?
        var agent: String
        var project: String
        var state: String
        var started: EpochMicroseconds?
        var posture: String
        var folder: String
        /// Both are left out of a run without the mark.
        var keepRunning: Bool?
        var restart: String?

        init(_ run: RunSummary) {
            id = run.id
            name = run.title
            agent = run.agentId
            project = run.projectId
            state = run.state.rawValue
            started = run.startedAt
            posture = run.profile
            folder = run.cwd
            if run.keepRunning == true {
                keepRunning = true
                restart = run.restartRule?.rawValue
            }
        }
    }

    /// One line per run. Every field is cleaned: the daemon's text is not trusted.
    static func table(_ runs: [RunSummary], style: TerminalStyle = .plain) -> String {
        guard !runs.isEmpty else { return style.empty("No active runs.") }
        // The NAME column shows only when a run has a title (the Desktop run is "Claude Desktop").
        let named = runs.contains { !($0.title ?? "").isEmpty }
        // The KEEP column shows only when a run is marked to keep running.
        let kept = runs.contains { $0.keepRunning == true }
        let head =
            ["RUN"] + (named ? ["NAME"] : []) + ["STATE"] + (kept ? ["KEEP"] : [])
            + ["AGENT", "POSTURE", "FOLDER"]
        let rows = runs.map { run -> [String] in
            var row = [run.id]
            if named { row.append(run.title ?? "-") }
            row.append(run.state.rawValue)
            if kept {
                row.append(
                    run.keepRunning != true ? "-" : run.state.isEnded ? "waiting" : "yes")
            }
            return row + [run.agentId, run.profile, run.cwd]
        }
        return TextTable(titledRows: [head] + rows)
            .render(style: style)
    }
}
