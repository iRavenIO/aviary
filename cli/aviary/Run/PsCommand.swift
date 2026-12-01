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
    static func table(_ runs: [RunSummary]) -> String {
        guard !runs.isEmpty else { return "No active runs." }
        func cell(_ text: String) -> String { SafeText.clean(text, keepNewlines: false) }
        let rows = runs.map {
            [cell($0.id), $0.state.rawValue, cell($0.agentId), cell($0.profile), cell($0.cwd)]
        }
        let all = [["RUN", "STATE", "AGENT", "POSTURE", "FOLDER"]] + rows
        let widths = (0..<5).map { column in all.map { $0[column].count }.max() ?? 0 }
        return all.map { row in
            zip(row, widths).enumerated().map { index, pair in
                index == 4 ? pair.0 : pair.0.padding(toLength: pair.1, withPad: " ", startingAt: 0)
            }.joined(separator: "  ")
        }.joined(separator: "\n")
    }
}
