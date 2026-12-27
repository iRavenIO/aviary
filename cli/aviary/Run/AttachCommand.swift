import ArgumentParser
import AviaryKit
import Foundation

/// `aviary attach <run-id>`: connect this terminal to a Running run as
/// one more terminal. The terminal handling and the exit status are those of `aviary run`.
struct AttachCommand: ContextCommand {
    static let configuration = CommandConfiguration(
        commandName: "attach", abstract: "Attach this terminal to a running run.")

    @Argument(
        help: ArgumentHelp("The id of the run, as `aviary ps` shows it.", valueName: "run"),
        completion: .runIds)
    var runId: String
    @Flag(name: .long, help: PasteImport.optionHelp)
    var noPasteFiles = false

    func perform(in context: CLIContext) async -> Int32 {
        await perform(in: context, services: .live(context: context))
    }

    func perform(in context: CLIContext, services: RunServices) async -> Int32 {
        guard StopCommand.isPlausible(runId) else {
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

        // A task takes no input: the daemon drops it, and this view does not send it. A daemon that
        // cannot say it is asked the usual way.
        let id = runId
        let run = try? await DaemonCall.within(services.stateTimeout, closing: connection) {
            try await connection.getRun(id)
        }
        let isTask = run?.interaction == .nobody
        let terminal: FileHandle
        do {
            terminal = try await connection.attachRun(runId)
        } catch let error as AviaryError {
            context.printError(RunText.prefix + SafeText.block(error.description, indent: "  "))
            return RunExit.status(for: error)
        } catch {
            context.printError(RunText.prefix + "the terminal could not be attached.")
            return ExitStatus.failure
        }
        // The attach reply does not carry the filter setting, so the filter is
        // on, which is the safe default of `RunCommand.filterOn`.
        return await RunCommand.attach(
            terminal, runId: runId, filterOn: true, connection: connection,
            context: context, services: services, guest: true, outputOnly: isTask,
            pasteImport: !isTask
                && PasteImport.isOn(option: noPasteFiles, environment: context.environment)
                ? .live(
                    connection: connection, runId: runId, home: context.homeDirectory,
                    projectFolder: nil) : nil)
    }
}
