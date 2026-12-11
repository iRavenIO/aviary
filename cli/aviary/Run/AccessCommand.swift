import ArgumentParser
import AviaryKit
import Foundation

/// `aviary access` (next version plan, task C8): the access requests of the runs. An agent or
/// the gateway asks for a host, port or folder; the person answers here or in the app. The
/// attached terminal is never interrupted by a prompt, because that would break the agent's
/// screen. The agent's reason is its own text: it is cleaned again before it is printed.
struct AccessCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "access",
        abstract: "List the open access requests of runs and answer them.",
        subcommands: [List.self, Answer.self])
}

/// What the access commands need from the outside, injected so tests use a fake daemon.
struct AccessServices: Sendable {
    var launcher: DaemonLauncher

    static func live(context: CLIContext) -> AccessServices {
        AccessServices(
            launcher: .live(
                environment: context.environment, homeDirectory: context.homeDirectory,
                currentDirectory: context.currentDirectory))
    }
}

enum AccessText {
    /// The words of the answers, in the order the help shows them.
    static let answers = AccessAnswer.allCases.map(\.rawValue)

    static func safe(_ text: String) -> String { SafeText.clean(text, keepNewlines: false) }

    /// A table of the requests: id, run, kind, target, source, reason. For root the reason is
    /// the command the agent wants to run as root (stage R).
    static func rows(_ requests: [AccessRequest]) -> [String] {
        var rows = [["ID", "RUN", "KIND", "TARGET", "SOURCE", "REASON"]]
        for request in requests {
            var target = safe(request.target)
            if let port = request.port { target += ":\(port)" }
            rows.append([
                safe(request.id), safe(request.runId), request.kind.rawValue, target,
                request.source.rawValue, request.reason.map { "\"" + safe($0) + "\"" } ?? "-",
            ])
        }
        return ImageText.table(rows)
    }

    /// Connects, or prints why not and returns the status.
    static func connect(
        _ services: AccessServices, context: CLIContext
    ) async -> (DaemonConnection?, Int32) {
        await ImageClient.connect(
            ImageServices(launcher: services.launcher, signals: { SystemSignalSource() }),
            context: context)
    }

    /// A run id or request id is short printable text. Anything else is refused.
    static func isPlausible(_ id: String) -> Bool { StopCommand.isPlausible(id) }
}

extension AccessCommand {
    /// `aviary access list [--run <id>]`.
    struct List: ContextCommand {
        static let configuration = CommandConfiguration(
            abstract: "List the open access requests.",
            discussion: """
                The text after the target is what the agent said it wants the access for. It is \
                the agent's own words: it never changes what is allowed.
                """)

        @Option(
            help: ArgumentHelp("Only the requests of this run.", valueName: "run"),
            completion: .runIds)
        var run: String?

        func perform(in context: CLIContext) async -> Int32 {
            await perform(in: context, services: .live(context: context))
        }

        func perform(in context: CLIContext, services: AccessServices) async -> Int32 {
            if let run, !AccessText.isPlausible(run) {
                context.printError("aviary: that is not a run id")
                return ExitStatus.usage
            }
            let (made, status) = await AccessText.connect(services, context: context)
            guard let connection = made else { return status }
            defer { connection.close() }
            do {
                let open = try await connection.accessRequests(AccessRequestsRequest(runId: run))
                if open.isEmpty {
                    context.print("No open access requests.")
                    return ExitStatus.valid
                }
                for line in AccessText.rows(open) { context.print(line) }
                return ExitStatus.valid
            } catch {
                return ImageClient.fail(error, context: context)
            }
        }
    }

    /// `aviary access answer <id> once|session|project|deny [--run <id>]`.
    struct Answer: ContextCommand {
        static let configuration = CommandConfiguration(
            abstract: "Answer one open access request.",
            discussion: """
                once: allow it for this request only. session: allow it until the run stops. \
                project: allow it for this project from now on. deny: refuse it. An answer only \
                ever adds a rule for exactly the host, port or folder of the request. A root \
                request asks to run one command as root in the run's VM: once runs that command, \
                session gives root until the run ends, and project is refused.
                """)

        @Argument(
            help: ArgumentHelp("The request, as aviary access list shows it.", valueName: "id"))
        var id: String

        @Argument(help: ArgumentHelp("once, session, project or deny.", valueName: "answer"))
        var answer: String

        @Option(
            help: ArgumentHelp(
                "The run of the request. Default: found from the open requests.",
                valueName: "run"),
            completion: .runIds)
        var run: String?

        func perform(in context: CLIContext) async -> Int32 {
            await perform(in: context, services: .live(context: context))
        }

        func perform(in context: CLIContext, services: AccessServices) async -> Int32 {
            guard let chosen = AccessAnswer(rawValue: answer) else {
                context.printError(
                    "aviary: the answer must be one of "
                        + AccessText.answers.joined(separator: ", ")
                        + ".")
                return ExitStatus.usage
            }
            guard AccessText.isPlausible(id), run.map(AccessText.isPlausible) ?? true else {
                context.printError("aviary: that is not a request id or run id")
                return ExitStatus.usage
            }
            let (made, status) = await AccessText.connect(services, context: context)
            guard let connection = made else { return status }
            defer { connection.close() }
            do {
                let runId: String
                var found: AccessRequest?
                if let run {
                    runId = run
                    if chosen == .project {
                        found = try await connection.accessRequests(
                            AccessRequestsRequest(runId: run)
                        ).first { $0.id == id }
                    }
                } else {
                    let open = try await connection.accessRequests(AccessRequestsRequest())
                    guard let match = open.first(where: { $0.id == id }) else {
                        context.printError(
                            RunText.prefix + "no open access request has the id "
                                + AccessText.safe(id) + ".")
                        return ExitStatus.usage
                    }
                    runId = match.runId
                    found = match
                }
                // Stage R: root is about the run's VM only; the daemon refuses it as well.
                if let found, !found.answers.contains(chosen) {
                    context.printError(
                        RunText.prefix + "a \(found.kind.rawValue) request can't be answered "
                            + "\(chosen.rawValue). Answer "
                            + found.answers.map(\.rawValue).joined(separator: ", ") + ".")
                    return ExitStatus.usage
                }
                let done = try await connection.answerAccessRequest(
                    AnswerAccessRequestRequest(runId: runId, id: id, answer: chosen))
                var target = AccessText.safe(done.target)
                if let port = done.port { target += ":\(port)" }
                context.print(
                    "Answered \(chosen.rawValue): \(done.kind.rawValue) \(target) of run "
                        + AccessText.safe(done.runId) + ".")
                return ExitStatus.valid
            } catch {
                return ImageClient.fail(error, context: context)
            }
        }
    }
}
