import ArgumentParser
import AviaryKit
import Foundation
import Synchronization

/// `aviary run` (spec 3.3 and 14.2, ruling E78): start a run. By default it goes on in the
/// background and the command prints its id; `-i` attaches the terminal. What the shims call.
///
/// Flags the first version does not support are parsed and refused with exit 64 (ruling R2).
struct RunCommand: ContextCommand {
    static let configuration = CommandConfiguration(
        commandName: "run",
        abstract: "Start a run in the background; with -i, attach the terminal.",
        discussion: """
            By default the run goes on in the background: the command prints the run id and \
            `aviary attach <id>`, then exits 0. Use -i to attach the terminal as the run starts.
            --prompt must be the last flag. It takes all the words after it, joins them with \
            spaces and gives them to the agent as its last argument. It cannot be used with \
            agent arguments after `--`.
            """)

    // Spec is silent: a terminal the daemon cut while the run goes on exits 74 (EX_IOERR), apart
    // from 75, a daemon that is gone.
    static let disconnectedStatus: Int32 = 74

    /// The sentence of ruling R2.
    static let notInThisVersion = "not in this version of Aviary"

    @Option(name: .long, help: "The agent to run. `aviary <agent> run` names it first.")
    var agent: String = AgentCatalog.defaultAgent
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
    @Flag(
        name: .long,
        help: "Do not restore the agent's saved state, and do not save it when the run ends.")
    var noSavedState = false
    @Flag(name: [.short, .long], help: "Attach the terminal, as the run starts.")
    var interactive = false
    @Flag(name: .long, help: PasteImport.optionHelp)
    var noPasteFiles = false
    @Argument(parsing: .postTerminator, help: "The agent's arguments, after `--`.")
    var arguments: [String] = []
    @Option(
        name: .long, parsing: .remaining,
        help: ArgumentHelp(
            "The first prompt. Must be the last flag; takes all the words after it.",
            valueName: "words"))
    var prompt: [String] = []

    /// The arguments the agent gets: those after `--`, or the prompt as one last argument.
    var agentArguments: [String] {
        prompt.isEmpty ? arguments : arguments + [prompt.joined(separator: " ")]
    }

    /// Why the flags are refused, or `nil` when they are accepted. The text is final.
    func refusal(known: [String] = AgentCatalog.fallbackIDs) -> String? {
        if !known.contains(agent) {
            return "--agent \(shown(agent)) is \(Self.notInThisVersion); use --agent "
                + known.joined(separator: " or --agent ")
        }
        if !prompt.isEmpty {
            if !arguments.isEmpty {
                return "--prompt cannot be used with agent arguments after --"
            }
            if prompt.joined(separator: " ").allSatisfy(\.isWhitespace) {
                return "--prompt needs at least one word"
            }
            let text = prompt.joined(separator: " ")
            // L1: the agent would read a leading dash as one of its own options.
            if text.hasPrefix("-") {
                return "--prompt cannot start with a dash; the agent would read it as an option"
            }
        }
        // M5: the guest takes at most 1,024 bytes an argument and no control characters except
        // tab and line breaks. Refused here, before a VM boots.
        if agentArguments.count > GuestLimits.clientArguments {
            return "too many agent arguments (the most is \(GuestLimits.clientArguments))"
        }
        for argument in agentArguments where !GuestLimits.acceptsArgument(argument) {
            let what = prompt.isEmpty ? "an agent argument" : "the prompt"
            if argument.utf8.count > GuestLimits.argumentBytes {
                return "\(what) is \(argument.utf8.count) bytes long; the most is "
                    + "\(GuestLimits.argumentBytes)"
            }
            return "\(what) holds a control character; only tab and line breaks are allowed"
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
        if let message = refusal(known: AgentCatalog.load(context).ids) {
            context.printError("aviary: " + message)
            return ExitStatus.usage
        }
        var request = makeRequest(context: context, services: services)
        // H1: without a terminal on stdin and stdout (a pipe, a script) the run is attached, so
        // its output and exit status reach the caller. Only a person at a terminal gets the
        // background default.
        let attached = interactive || !services.atTerminal(services.standard)
        if !attached { RunDetach.apply(to: &request) }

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
        let announced = Mutex(false)
        do {
            started = try await connection.startRun(request) { progress in
                // M1: the id comes with the first line, so a run whose starter went away can be
                // found and stopped.
                if let id = progress.runId, Self.firstTime(announced) {
                    let shown = SafeText.clean(id, keepNewlines: false)
                    context.printError(
                        RunText.prefix + "run " + shown + " (stop it with: aviary stop " + shown
                            + ")")
                }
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
        if !attached {
            // A detached start has no terminal (H2); one that arrives is closed unread.
            try? started.terminal?.close()
            let id = SafeText.clean(started.reply.runId, keepNewlines: false)
            context.print(id)
            context.print("aviary attach \(id)")
            context.print("aviary stop \(id)")
            return 0
        }
        guard let terminal = started.terminal else {
            context.printError(RunText.prefix + "the daemon sent no terminal.")
            return ExitStatus.failure
        }
        let paste =
            PasteImport.isOn(option: noPasteFiles, environment: context.environment)
            ? PasteImport.live(
                connection: connection, runId: started.reply.runId, home: context.homeDirectory,
                projectFolder: request.projectRoot) : nil
        return await Self.attach(
            terminal, runId: started.reply.runId, filterOn: Self.filterOn(started.reply),
            connection: connection, context: context, services: services, pasteImport: paste)
    }

    /// True the first time it is called with `flag`.
    private static func firstTime(_ flag: borrowing Mutex<Bool>) -> Bool {
        flag.withLock { value in
            defer { value = true }
            return !value
        }
    }

    /// The lines for a run's notes, each made safe for the terminal (the daemon's text may carry
    /// a guest's words) and bounded as `RunSummary` bounds them.
    static func noteLines(_ run: RunSummary?) -> [String] {
        RunSummary.boundedNotes(run?.notes ?? []).map {
            RunText.prefix + SafeText.clean($0, keepNewlines: false)
        }
    }

    /// Whether the terminal filter is on. A reply that does not say (an older daemon) means on.
    static func filterOn(_ reply: StartRunReply) -> Bool { reply.terminalFilter ?? true }

    /// Runs the terminal session and prints the result line. When the session ends, the daemon
    /// is asked for the run's final state, so a run the user stopped exits 130 (R15, M2).
    static func attach(
        _ terminal: FileHandle, runId: String, filterOn: Bool, connection: DaemonConnection,
        context: CLIContext, services: RunServices, guest: Bool = false,
        pasteImport: PasteImport? = nil
    ) async -> Int32 {
        let begin = services.clock()
        // F2: the session takes the detach key only when stdin is a terminal; say so once.
        if isatty(services.standard.input) == 1 {
            context.printError(RunText.detachHint)
        }
        let session = TerminalSession(
            daemon: terminal.fileDescriptor, standard: services.standard, filterOn: filterOn,
            signals: services.signals(), exitWait: services.exitWait,
            guest: guest, pasteImport: pasteImport)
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
            if case .detachKey = result {
                // F2: the run goes on, for `attach` and for `run -i` alike. The daemon treats the
                // starter's leg like any other: closing it removes the leg and nothing more
                // (`TerminalFanOut.legGone`, E77; daemon test
                // `RunAttachTests.theRunGoesOnWhenEveryTerminalCloses` closes the start's own
                // terminal). The start's watch (M1) stops a run only when the client goes away
                // before the reply, and this session begins after the reply.
                for line in RunText.detachLines(runId: runId, elapsed: elapsed) {
                    context.printError(line)
                }
                return result.exitStatus
            }
            var exited = false
            if case .exited = result { exited = true }
            let (final, wasEnding) = await Self.finalRun(
                of: runId, connection: connection, services: services,
                settled: result == .daemonGone, exited: exited)
            // Plan ruling T16, point 4: the daemon's notes about the agent's state, before the
            // line that ends the run.
            for line in Self.noteLines(final) { context.printError(line) }
            let state = final?.state
            // A cut terminal of a run that was ending waited for its final state above.
            let waited = result == .daemonGone && wasEnding
            let live = state == .running || state == .paused
            switch result {
            case .exited where state != .interrupted:
                context.printError(
                    RunText.prefix
                        + RunText.resultLine(
                            elapsed: elapsed, folder: final?.outputFolder,
                            changes: await Self.changeCount(
                                of: runId, connection: connection, services: services)))
            // Ruling T18, E-5: a daemon that answers with a final state did not go away, whether
            // or not an earlier answer showed the run ending.
            case .daemonGone where state == .completed:
                // The run ended on its own while its end work went on: as for an exit frame.
                context.printError(
                    RunText.prefix
                        + RunText.resultLine(
                            elapsed: elapsed, folder: final?.outputFolder,
                            changes: await Self.changeCount(
                                of: runId, connection: connection, services: services)))
                return Self.status(of: final?.exitCode)
            case .daemonGone where state == .failed:
                context.printError(RunText.prefix + "the run failed after " + elapsed)
                return ExitStatus.failure
            case .daemonGone where waited && live:
                // Ruling T18, E-4: the wait ran out while the run was still being stopped.
                context.printError(
                    RunText.prefix + "this terminal was disconnected after " + elapsed
                        + "; the run is still ending")
                return Self.disconnectedStatus
            case .daemonGone where live:
                // The daemon answers and the run goes on: only this terminal was cut (B-2).
                context.printError(
                    RunText.prefix + "this terminal was disconnected after " + elapsed
                        + "; the run goes on")
                return Self.disconnectedStatus
            case .daemonGone where state != .interrupted:
                context.printError(
                    RunText.prefix + "the Aviary daemon went away after " + elapsed
                        + "; the run was interrupted")
            case .abandoned, .detached, .detachKey:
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
    /// After the agent exited, a run that is still live may be saving the agent's state (plan
    /// ruling T15, at most 60 seconds), so the question is asked again until `saveWait` has
    /// passed. A cut terminal of a run the daemon says is `ending` (a Stop began, or the end
    /// work is in progress) waits as long; `ending` in the result says that it did.
    /// Ruling T18, E-3: the whole wait, the questions included, ends `saveWait` after it began
    /// by `services.clock()`, however many questions it took.
    private static func finalRun(
        of runId: String, connection: DaemonConnection, services: RunServices,
        settled: Bool = false, exited: Bool = false
    ) async -> (run: RunSummary?, ending: Bool) {
        let final: Set<RunState> = [.completed, .failed, .interrupted]
        let deadline = services.clock().addingTimeInterval(Self.saveWait)
        var state: RunSummary?
        var attempt = 0
        var ending = false
        while true {
            let left = max(0, deadline.timeIntervalSince(services.clock()))
            do {
                state = try await DaemonCall.within(
                    min(services.stateTimeout, left), closing: connection
                ) { try await connection.getRun(runId) }
            } catch {
                // The wait ran out during a later question: the last answer stands.
                if attempt > 0, services.clock() >= deadline { return (state, ending) }
                return (nil, ending)
            }
            if let state, final.contains(state.state) { return (state, ending) }
            let live = state.map { $0.state == .running || $0.state == .paused } ?? false
            if live, state?.ending == true { ending = true }
            // A cut terminal of a live run that is not ending needs no wait: the state will not
            // change for it.
            if settled, live, !ending { return (state, ending) }
            attempt += 1
            let long = (exited || ending) && live
            if !long, attempt >= 6 { return (state, ending) }
            if services.clock() >= deadline { return (state, ending) }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
    }

    /// The number of files in the run's change set, or nil when it has none or the daemon cannot
    /// say. A failed question only leaves the count out of the result line.
    private static func changeCount(
        of runId: String, connection: DaemonConnection, services: RunServices
    ) async -> Int? {
        guard
            let sets = try? await DaemonCall.within(
                services.stateTimeout, closing: connection,
                { try await connection.changeSets(runId: runId) }),
            let last = sets.last
        else { return nil }
        return last.changeSet.stats?.total ?? last.total
    }

    /// The exit status for a run that completed with `code` (R15): the code when it fits,
    /// else the internal failure status. Spec is silent: a run whose code is not known exits 0, as its agent ended well.
    static func status(of code: Int?) -> Int32 {
        guard let code else { return 0 }
        return (0...255).contains(code) ? Int32(code) : ExitStatus.failure
    }

    /// Spec is silent: how long the client waits for a save at the end. 75 seconds, the save's
    /// limit of 60 seconds and room for stopping the VM, asked every 200 ms.
    static let saveWait: TimeInterval = 75

    func makeRequest(context: CLIContext, services: RunServices) -> StartRunRequest {
        let folder = URL(fileURLWithPath: context.currentDirectory).resolvingSymlinksInPath().path
        let root = RunEnvironment.projectRoot(of: folder, home: context.homeDirectory)
        let size = RunEnvironment.terminalSize(services.standard)
        let environment = RunEnvironment.allowed(context.environment)
        var request = StartRunRequest(
            agentId: agent, projectRoot: root, workingFolder: folder,
            columns: size.columns, rows: size.rows,
            term: environment["TERM"] ?? "xterm-256color", environment: environment,
            arguments: agentArguments,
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
        request.noSavedState = noSavedState ? true : nil
        return request
    }
}
