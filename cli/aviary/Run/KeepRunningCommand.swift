import ArgumentParser
import AviaryKit
import Foundation

/// The words of "Keep running", shared by `run` and `keep-running`.
enum KeepRunningWords {
    static let notice =
        "This run stays up until you stop it or quit Aviary. It comes back when Aviary starts "
        + "again, and goes on with the conversation. It does not go to standby, so it keeps "
        + "using memory."
    /// The notice that fits the restart rule; an unknown or missing rule brings the run back.
    static func notice(rule: String?) -> String {
        guard rule == RestartRule.never.rawValue else { return notice }
        return "This run stays up until you stop it or quit Aviary. It does not come back after "
            + "a restart. It does not go to standby, so it keeps using memory."
    }
    static let argumentsRefusal =
        "--keep-running cannot be used with agent arguments after --: Aviary does not store "
        + "them, so the run could not come back"
    static let restartRefusal =
        "--restart needs --keep-running, or run.keepRunning set for this project"
    static let rules = RestartRule.allCases.map(\.rawValue)

    static func ruleRefusal(_ shown: String) -> String {
        "--restart must be after-restart, always or never, not " + shown
    }
}

/// `aviary keep-running <run> [on|off]`: marks a live run to stay up, or takes the mark off.
/// Only the run changes; the project's file does not.
struct KeepRunningCommand: ContextCommand {
    static let configuration = CommandConfiguration(
        commandName: "keep-running",
        abstract: "Keep a live run up until you stop it, or end that.",
        discussion: """
            A kept run stays up while Aviary is open, also with its windows closed. After you quit \
            Aviary or restart the Mac it comes back when Aviary starts again, and goes on with \
            the conversation. It does not go to standby, so it keeps using memory. \
            "aviary stop <run>" ends it for good, also while it waits to come back.
            It waits while less than 5 GB of disk is free. A start that fails is tried 5 times. \
            After 5 runs in a row that each lived less than 10 minutes it stays ended. \
            It does not come back if it was started with arguments for the agent or \
            with several folders, if the project folder was replaced, or if the settings were \
            opened in a way Aviary cannot hold back. Access given for the session is asked again.
            """)

    enum Switch: String, ExpressibleByArgument, CaseIterable { case on, off }

    @Argument(
        help: ArgumentHelp("The id of the run, as `aviary ps` shows it.", valueName: "run"),
        completion: .runIds)
    var runId: String

    @Argument(help: ArgumentHelp("on or off. Default: on.", valueName: "on|off"))
    var state: Switch = .on

    @Option(
        name: .long,
        help: ArgumentHelp(
            "When the run comes back: after-restart, always (also when the agent ends or the "
                + "VM crashes) or never. Default: the run's own rule.",
            valueName: "rule"),
        completion: .list(KeepRunningWords.rules))
    var restart: String?

    func perform(in context: CLIContext) async -> Int32 {
        await perform(in: context, services: .live(context: context))
    }

    func perform(in context: CLIContext, services: RunServices) async -> Int32 {
        guard StopCommand.isPlausible(runId) else {
            context.printError("aviary: that is not a run id")
            return ExitStatus.usage
        }
        var rule: RestartRule?
        if let restart {
            guard let known = RestartRule(rawValue: restart) else {
                context.printError(
                    "aviary: "
                        + KeepRunningWords.ruleRefusal(
                            SafeText.clean(restart, keepNewlines: false)))
                return ExitStatus.usage
            }
            guard state == .on else {
                context.printError("aviary: --restart cannot be used with off")
                return ExitStatus.usage
            }
            rule = known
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
            let run = try await connection.setKeepRunning(
                runId: runId, on: state == .on, rule: rule)
            let id = SafeText.clean(run.id, keepNewlines: false)
            context.print("Keep running is \(state.rawValue) for run \(id).")
            if state == .on {
                context.printError(KeepRunningWords.notice(rule: run.restartRule?.rawValue))
            }
            return ExitStatus.valid
        } catch let error as AviaryError {
            context.printError(RunText.prefix + SafeText.block(error.description, indent: "  "))
            return RunExit.status(for: error)
        } catch {
            context.printError(RunText.prefix + "keep running could not be changed.")
            return ExitStatus.failure
        }
    }
}
