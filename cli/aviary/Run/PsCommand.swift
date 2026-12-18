import ArgumentParser
import AviaryKit
import Foundation

/// `aviary ps` (spec 14.2): list the active runs with their posture. Spec is silent on what the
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
            let runs = try await connection.listRuns(RunListRequest(states: live))
            if json {
                do {
                    context.print(try ListSupport.json(runs.map(RunJSON.init)))
                } catch {
                    context.printError(RunText.prefix + "the runs could not be written as JSON.")
                    return ExitStatus.failure
                }
                return ExitStatus.valid
            }
            context.print(Self.table(runs))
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

        init(_ run: RunSummary) {
            id = run.id
            name = run.title
            agent = run.agentId
            project = run.projectId
            state = run.state.rawValue
            started = run.startedAt
            posture = run.profile
            folder = run.cwd
        }
    }

    /// One line per run. Every field is cleaned: the daemon's text is not trusted.
    static func table(_ runs: [RunSummary], style: TerminalStyle = .plain) -> String {
        guard !runs.isEmpty else { return "No active runs." }
        // The NAME column shows only when a run has a title (the Desktop run is "Claude Desktop").
        let named = runs.contains { !($0.title ?? "").isEmpty }
        let head =
            named
            ? ["RUN", "NAME", "STATE", "AGENT", "POSTURE", "FOLDER"]
            : ["RUN", "STATE", "AGENT", "POSTURE", "FOLDER"]
        let rows = runs.map { run -> [String] in
            let rest = [run.state.rawValue, run.agentId, run.profile, run.cwd]
            return named ? [run.id, run.title ?? "-"] + rest : [run.id] + rest
        }
        return TextTable(titledRows: [head] + rows)
            .render(style: style)
    }
}
