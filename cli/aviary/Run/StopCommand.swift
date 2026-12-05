import ArgumentParser
import AviaryKit
import Foundation

/// `aviary stop <run-id>` (spec 14.2): stop a run.
struct StopCommand: ContextCommand {
    static let configuration = CommandConfiguration(
        commandName: "stop", abstract: "Stop a run.")

    @Argument(
        help: ArgumentHelp("The id of the run, as `aviary ps` shows it.", valueName: "run"),
        completion: .runIds)
    var runId: String

    /// An id is short printable text. Anything else is refused before the daemon sees it.
    static func isPlausible(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= 128
            && id.unicodeScalars.allSatisfy { $0.value > 0x20 && $0.value < 0x7F }
    }

    func perform(in context: CLIContext) async -> Int32 {
        await perform(in: context, services: .live(context: context))
    }

    func perform(in context: CLIContext, services: RunServices) async -> Int32 {
        guard Self.isPlausible(runId) else {
            context.printError("aviary: that is not a run id")
            return ExitStatus.usage
        }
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
            let run = try await connection.stopRun(runId)
            context.print(
                "Stopped run \(SafeText.clean(run.id, keepNewlines: false)) ("
                    + run.state.rawValue + ").")
            return ExitStatus.valid
        } catch let error as AviaryError {
            context.printError(RunText.prefix + SafeText.block(error.description, indent: "  "))
            return RunExit.status(for: error)
        } catch {
            context.printError(RunText.prefix + "the run could not be stopped.")
            return ExitStatus.failure
        }
    }
}
