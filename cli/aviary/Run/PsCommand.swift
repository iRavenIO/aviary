import ArgumentParser
import AviaryKit
import Foundation

/// `aviary ps` (spec 14.2): list the active runs with their posture. Spec is silent on what the
/// posture holds; the plainest reading is the run's security profile, the `profile` of the
/// summary (strict, balanced and so on), which names its filesystem, network and apply stance.
struct PsCommand: ContextCommand {
    static let configuration = CommandConfiguration(
        commandName: "ps", abstract: "List the active runs.")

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

    /// One line per run. Every field is cleaned: the daemon's text is not trusted.
    static func table(_ runs: [RunSummary], style: TerminalStyle = .plain) -> String {
        guard !runs.isEmpty else { return "No active runs." }
        let rows = runs.map { [$0.id, $0.state.rawValue, $0.agentId, $0.profile, $0.cwd] }
        return TextTable(titledRows: [["RUN", "STATE", "AGENT", "POSTURE", "FOLDER"]] + rows)
            .render(style: style)
    }
}
