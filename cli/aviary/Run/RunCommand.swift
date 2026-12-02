import ArgumentParser
import AviaryKit
import Foundation

/// `aviary run` (spec 3.3 and 14.2): start a run and attach the terminal. What the shims call.
///
/// Flags the first version does not support are parsed and refused with exit 64 (ruling R2).
struct RunCommand: ContextCommand {
    static let configuration = CommandConfiguration(
        commandName: "run",
        abstract: "Start a run and attach the terminal.")

    // Spec is silent: a terminal the daemon cut while the run goes on exits 74 (EX_IOERR), apart
    // from 75, a daemon that is gone.
    static let disconnectedStatus: Int32 = 74

    /// The sentence of ruling R2.
    static let notInThisVersion = "not in this version of Aviary"

    @Option(name: .long, help: "The agent to run.") var agent: String = "claude-code"
    @Option(name: .long, help: "The profile to run with.") var profile: String?
    @Option(name: .long, help: "The file system mode: isolated.") var fs: String?
    @Option(name: .long, help: "The guest user (not in this version).") var user: String?
    @Option(name: .long, help: "The network mode: allowlist or open.") var net: String?
    @Option(name: .long, help: "A host to allow, as host or host:port. Repeatable.")
    var allow: [String] = []
    @Option(name: .long, help: "How changes are applied: manual.") var apply: String?
    @Option(name: .long, help: "The VM profile to use.") var vm: String?
    @Option(name: .long, help: "The image version (not in this version).") var image: String?
    @Flag(name: .long, help: "Wait for the image build instead of failing.") var waitImage = false
    @Flag(name: .long, help: "Do not print the banner.") var noBanner = false
    @Argument(parsing: .postTerminator, help: "The agent's arguments, after `--`.")
    var arguments: [String] = []

    /// Why the flags are refused, or `nil` when they are accepted. The text is final.
    func refusal() -> String? {
        if agent != "claude-code" {
            return "--agent \(shown(agent)) is \(Self.notInThisVersion); use --agent claude-code"
        }
        if let fs {
            if fs == "direct" { return "--fs direct is \(Self.notInThisVersion)" }
            if fs != "isolated" { return "--fs must be isolated or direct, not \(shown(fs))" }
        }
        if user != nil { return "--user is \(Self.notInThisVersion)" }
        if let apply {
            if apply == "automatic" { return "--apply automatic is \(Self.notInThisVersion)" }
            if apply != "manual" {
                return "--apply must be manual or automatic, not \(shown(apply))"
            }
        }
        if image != nil { return "--image is \(Self.notInThisVersion)" }
        if let net, NetworkMode(rawValue: net) == nil {
            return "--net must be allowlist or open, not \(shown(net))"
        }
        return nil
    }

    private func shown(_ text: String) -> String {
        "\"" + SafeText.clean(text, keepNewlines: false) + "\""
    }

    func perform(in context: CLIContext) async -> Int32 {
        await perform(in: context, services: .live(context: context))
    }

    func perform(in context: CLIContext, services: RunServices) async -> Int32 {
        if let message = refusal() {
            context.printError("aviary: " + message)
            return ExitStatus.usage
        }
        let request = makeRequest(context: context, services: services)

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

        let started: StartedRun
        do {
            started = try await connection.startRun(request) { progress in
                context.printError(
                    RunText.prefix + SafeText.clean(progress.text, keepNewlines: false))
            }
        } catch let error as AviaryError {
            context.printError(RunText.prefix + SafeText.block(error.description, indent: "  "))
            return RunExit.status(for: error)
        } catch {
            context.printError(RunText.prefix + "the run could not start.")
            return ExitStatus.failure
        }

        for warning in started.reply.warnings {
            context.printError(RunText.prefix + SafeText.clean(warning, keepNewlines: false))
        }
        if !noBanner, !started.reply.banner.isEmpty {
            context.printError(SafeText.block(started.reply.banner))
        }
        guard let terminal = started.terminal else {
            context.printError(RunText.prefix + "the daemon sent no terminal.")
            return ExitStatus.failure
        }
        return await Self.attach(
            terminal, runId: started.reply.runId, filterOn: Self.filterOn(started.reply),
            connection: connection, context: context, services: services)
    }

    /// Whether the terminal filter is on. A reply that does not say (an older daemon) means on.
    static func filterOn(_ reply: StartRunReply) -> Bool { reply.terminalFilter ?? true }

    /// Runs the terminal session and prints the result line. When the session ends, the daemon
    /// is asked for the run's final state, so a run the user stopped exits 130 (R15, M2).
    static func attach(
        _ terminal: FileHandle, runId: String, filterOn: Bool, connection: DaemonConnection,
        context: CLIContext, services: RunServices, guest: Bool = false
    ) async -> Int32 {
        let begin = services.clock()
        let session = TerminalSession(
            daemon: terminal.fileDescriptor, standard: services.standard, filterOn: filterOn,
            signals: services.signals(), exitWait: services.exitWait,
            guest: guest)
        let outcome = await Task.detached { Result { try session.run() } }.value
        try? terminal.close()
        let elapsed = RunText.duration(services.clock().timeIntervalSince(begin))
        switch outcome {
        case .success(let result):
            if case .abandoned = result {
                context.printError(RunText.prefix + "stopped after " + elapsed)
                return result.exitStatus
            }
            if case .detached = result {
                context.printError(
                    RunText.prefix + "detached after " + elapsed + "; the run goes on")
                return result.exitStatus
            }
            let final = await Self.finalRun(
                of: runId, connection: connection, services: services,
                settled: result == .daemonGone)
            let state = final?.state
            switch result {
            case .exited where state != .interrupted:
                context.printError(
                    RunText.prefix
                        + RunText.resultLine(elapsed: elapsed, folder: final?.outputFolder))
            case .daemonGone where state == .running || state == .paused:
                // The daemon answers and the run goes on: only this terminal was cut (B-2).
                context.printError(
                    RunText.prefix + "this terminal was disconnected after " + elapsed
                        + "; the run goes on")
                return Self.disconnectedStatus
            case .daemonGone where state != .interrupted:
                context.printError(
                    RunText.prefix + "the Aviary daemon went away after " + elapsed
                        + "; the run was interrupted")
            case .abandoned, .detached:
                break
            default:
                // Interrupted while the daemon still answers: the user stopped it.
                context.printError(RunText.prefix + "stopped after " + elapsed)
                return RunExit.stopped
            }
            return result.exitStatus
        case .failure:
            context.printError(RunText.prefix + "the terminal connection failed.")
            return ExitStatus.failure
        }
    }

    /// The run's state as the daemon has it, or nil when the daemon cannot say. A state that is
    /// not final yet is asked for again a few times: the end of the stream can come first.
    private static func finalRun(
        of runId: String, connection: DaemonConnection, services: RunServices,
        settled: Bool = false
    ) async -> RunSummary? {
        let final: Set<RunState> = [.completed, .failed, .interrupted]
        var state: RunSummary?
        for attempt in 0..<6 {
            do {
                state = try await DaemonCall.within(
                    services.stateTimeout, closing: connection
                ) { try await connection.getRun(runId) }
            } catch {
                return nil
            }
            if let state, final.contains(state.state) { return state }
            // A cut terminal of a live run needs no wait: the state will not change for it.
            if settled, let state, state.state == .running || state.state == .paused {
                return state
            }
            if attempt < 5 { try? await Task.sleep(nanoseconds: 200_000_000) }
        }
        return state
    }

    func makeRequest(context: CLIContext, services: RunServices) -> StartRunRequest {
        let folder = URL(fileURLWithPath: context.currentDirectory).resolvingSymlinksInPath().path
        let root = RunEnvironment.projectRoot(of: folder, home: context.homeDirectory)
        let size = RunEnvironment.terminalSize(services.standard)
        let environment = RunEnvironment.allowed(context.environment)
        var request = StartRunRequest(
            agentId: agent, projectRoot: root, workingFolder: folder,
            columns: size.columns, rows: size.rows,
            term: environment["TERM"] ?? "xterm-256color", environment: environment,
            arguments: arguments,
            stdin: RunEnvironment.kind(services.standard.input),
            stdout: RunEnvironment.kind(services.standard.output),
            stderr: RunEnvironment.kind(services.standard.error))
        request.profile = profile
        request.filesystemMode = fs == nil ? nil : .isolated
        request.networkMode = net.flatMap { NetworkMode(rawValue: $0) }
        request.allow = allow.isEmpty ? nil : allow
        request.changeApply = apply == nil ? nil : .manual
        request.vmProfile = vm
        request.waitForImage = waitImage ? true : nil
        return request
    }
}
