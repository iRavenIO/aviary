import ArgumentParser
import AviaryKit
import Foundation

/// The exit statuses of the command, ("64 for wrong usage, 70 for an internal
/// error, ... 78 for invalid configuration").
enum ExitStatus {
    /// Everything named is valid, or the command did what was asked.
    static let valid: Int32 = 0
    /// A configuration file or text is invalid (78).
    static let invalid: Int32 = 78
    /// The command line itself is wrong: an unknown option, a missing value, a refused option
    /// (64).
    static let usage: Int32 = 64
    /// `aviary verify --file`: the file says that the run was deleted, and nothing proves it.
    static let unproven: Int32 = 65
    /// The command could not do what was asked for a reason that is not the configuration or
    /// the command line (70, internal error).
    static let failure: Int32 = 70

    /// The status for a failure with `error`.
    // Spec is silent on errors other than invalid configuration and internal ones. A file the
    // store refuses because of what is in the settings folder (a link, a folder in place of a
    // file, invalidState) is invalid configuration; anything else, a save that met a file
    // changed on disk included, is an internal error, 70.
    static func of(_ error: AviaryError) -> Int32 {
        switch error.code {
        case .configInvalid, .invalidState: return invalid
        default: return failure
        }
    }
}

/// What the command reads from and writes to outside its arguments. The live context is this
/// process's; tests inject a temporary home folder, a current folder, the environment (for
/// `$EDITOR`), and capture the output, so no test reads or writes the real `~/.aviary`.
struct CLIContext: Sendable {
    /// The user's home folder: the default configuration root is `~/.aviary` in it, and paths
    /// in messages are shown with `~` below it.
    var homeDirectory: String
    /// The folder the command was started in. The project of `config show`, `edit` and `path`
    /// is the one this folder belongs to.
    var currentDirectory: String
    /// The environment, for `EDITOR`. Also the editor's environment.
    var environment: [String: String]
    /// The Mac's physical memory in bytes, for the defaults level.
    var physicalMemory: UInt64
    /// The folder for the editing copy of `config edit`.
    var temporaryDirectory: String
    /// Writes to standard output.
    var writeOutput: @Sendable (String) -> Void
    /// Writes to standard error.
    var writeError: @Sendable (String) -> Void
    /// Reads one line of standard input, without its line break, or `nil` at its end.
    var readLine: @Sendable () -> String?
    /// The folder of the agent definition files (`<id>.json`), or nil for the built-in default.
    var agentsFolder: String?
    /// Styled or plain output, built once from the process (`TerminalStyle.process`). Plain by
    /// default, so a test context gets what a pipe gets.
    var style: TerminalStyle = .plain
    /// Whether standard input and standard output are both terminals: a form may only open then.
    var interactive: Bool = false
    /// The clock of the loading lines. Frozen by default, so no test depends on the wall clock.
    var clock: TerminalClock = .frozen
    /// Whether a loading line redraws on its own timer (the live process) or only when the
    /// command checks it (tests).
    var liveTicks: Bool = false
    /// The keyboard of a form; nil when there is none.
    var keys: @Sendable () -> (any KeyTerminal)? = { nil }

    /// The context of this process.
    static func live(
        output: Int32 = STDOUT_FILENO, error: Int32 = STDERR_FILENO
    ) -> CLIContext {
        let environment = ProcessInfo.processInfo.environment
        var context = CLIContext(
            homeDirectory: NSHomeDirectory(),
            currentDirectory: FileManager.default.currentDirectoryPath,
            environment: ProcessInfo.processInfo.environment,
            physicalMemory: ProcessInfo.processInfo.physicalMemory,
            temporaryDirectory: FileManager.default.temporaryDirectory.path,
            writeOutput: writer(to: output),
            writeError: writer(to: error),
            readLine: { Swift.readLine(strippingNewline: true) },
            agentsFolder: AgentCatalog.liveFolder(environment: ProcessInfo.processInfo.environment))
        context.style = TerminalStyle.process(environment: environment)
        context.interactive = isatty(STDIN_FILENO) == 1 && isatty(STDOUT_FILENO) == 1
        context.clock = .live
        context.liveTicks = true
        context.keys = { LiveKeyTerminal() }
        return context
    }

    /// Writes all of the text, and gives up quietly when the terminal or the pipe is gone.
    /// `FileHandle.write` raises an Objective-C exception there, which aborts the process.
    static func writer(to descriptor: Int32) -> @Sendable (String) -> Void {
        { text in
            var bytes = ArraySlice(text.utf8)
            while !bytes.isEmpty {
                let written = bytes.withUnsafeBytes {
                    Darwin.write(descriptor, $0.baseAddress, $0.count)
                }
                if written >= 0 {
                    bytes = bytes.dropFirst(written)
                } else if errno == EAGAIN {
                    var ready = pollfd(fd: descriptor, events: Int16(POLLOUT), revents: 0)
                    _ = poll(&ready, 1, -1)
                } else if errno != EINTR {
                    return
                }
            }
        }
    }

    /// `--plain` before any `--`: removed from the words, and the output made plain.
    mutating func takePlainFlag(_ arguments: inout [String]) {
        let end = arguments.firstIndex(of: "--") ?? arguments.endIndex
        let before = arguments[..<end]
        guard before.contains(Self.plainFlag) else { return }
        arguments = before.filter { $0 != Self.plainFlag } + arguments[end...]
        style = style.plainForm
    }

    /// The global flag for plain output, read before the command line is parsed.
    static let plainFlag = "--plain"

    /// Writes `text` and a line break to standard output.
    func print(_ text: String) {
        writeOutput(text + "\n")
    }

    /// Writes an error and a line break to standard error. At a styled terminal it starts with
    /// "Error:" and says what to do now; a line that is not an error goes through `printNote`.
    func printError(_ text: String) {
        writeError(style.problem(text) + "\n")
    }

    /// `path` made absolute against the current folder, `~` expanded, `.` and `..` removed
    /// without following links.
    func absolutePath(_ path: String) -> String {
        var text = path
        if text == "~" {
            text = homeDirectory
        } else if text.hasPrefix("~/") {
            text = homeDirectory + text.dropFirst()
        } else if !text.hasPrefix("/") {
            text = currentDirectory + "/" + text
        }
        return URL(fileURLWithPath: text).standardized.path
    }
}

/// A command that runs in a `CLIContext` and returns its exit status.
protocol ContextCommand: ParsableCommand {
    func perform(in context: CLIContext) async -> Int32
}

/// The root of the command: `aviary`.
struct AviaryCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "aviary",
        abstract: "The Aviary command. Start a run with `aviary <agent> run`, for example "
            + "`aviary claude-code run` or `aviary codex run`; `aviary run` uses the default "
            + "agent.",
        discussion: """
            Start a run: aviary <agent> run [options] -- [agent arguments]
            For example: aviary claude-code run, or aviary codex run
            Codex signs in with an API key or with the ChatGPT sign-in on this Mac.
            The older form, aviary run [--agent <agent>], does the same with the default agent.
            Add --plain to any command for plain output: no colour, no motion and no form with \
            arrow keys. NO_COLOR, AVIARY_PLAIN=1, TERM=dumb and a pipe do the same.
            Aviary is licensed under the Apache License 2.0 (Apache-2.0).
            """,
        version: ProductVersion.current,
        subcommands: [
            ConfigCommand.self, ImageCommands.self, ShimsCommand.self, RunCommand.self,
            PsCommand.self, StopCommand.self, KeepRunningCommand.self, AttachCommand.self,
            CredentialCommand.self,
            ReviewCommand.self, SettingsCommand.self, ContextUseCommand.self,
            SignInCommand.self, ReferenceCommand.self, ActivityCommand.self,
            NetworkCommand.self, McpCommand.self, MemoryCommand.self, AccessCommand.self,
            CompletionCommand.self, ContainersCommand.self, SSHProxyCommand.self,
            SSHConfigCommand.self, DesktopCommand.self, LogCommand.self, VerifyCommand.self,
        ])
}

/// Parses the arguments and runs the command they name.
enum AviaryCLI {
    /// Runs `aviary` with `arguments` (without the program name) in `context` and returns the
    /// exit status: 0 valid, 78 invalid configuration, 64 usage, 70 any other failure.
    /// `completion` is the source of live values for the shell's completion call; nil is the
    /// daemon of `context`. `home` serves `aviary` with no words at a terminal; nil is the live
    /// daemon.
    static func run(
        arguments: [String], context: CLIContext, completion: CompletionSource? = nil,
        home: HomeServices? = nil
    ) async -> Int32 {
        // The shell's completion call: quiet, fast, and status 0 whatever happens.
        if CompletionValues.isCompletionCall(arguments) {
            return await CompletionValues.answer(
                arguments, context: context, source: completion ?? .live(context: context))
        }
        // A secret option is refused with its reason wherever it stands, even before the slot.
        if let status = CredentialCommand.Set.refuseSecretOptions(in: arguments, context: context) {
            return status
        }
        var arguments = arguments
        var context = context
        context.takePlainFlag(&arguments)
        switch AgentForm.rewrite(arguments, catalog: AgentCatalog.load(context)) {
        case .unchanged: break
        case .rewritten(let words): arguments = words
        case .refused(let text):
            context.printError("aviary: " + text)
            return ExitStatus.usage
        }
        let command: any ParsableCommand
        do {
            command = try AviaryCommand.parseAsRoot(arguments)
        } catch {
            return report(error, context: context)
        }
        if let command = command as? any ContextCommand {
            return await command.perform(in: context)
        }
        // `aviary` with no words at a terminal that allows forms: the full-screen home. Piped,
        // plain or with no keyboard, the help as before.
        if arguments.isEmpty, command is AviaryCommand, context.formsAllowed,
            let status = await HomeScreen.run(
                context: context, services: home ?? .live(context: context))
        {
            return status
        }
        // `aviary` or `aviary config` alone: the parser's own behaviour, which shows the help.
        do {
            var plain = command
            try plain.run()
            return ExitStatus.valid
        } catch {
            return report(error, context: context)
        }
    }

    /// Prints the parser's message for `error`: help and the version on standard output with
    /// status 0, anything else on standard error with the usage status.
    private static func report(_ error: any Error, context: CLIContext) -> Int32 {
        let message = AviaryCommand.fullMessage(for: error)
        if AviaryCommand.exitCode(for: error) == .success {
            if !message.isEmpty { context.print(message) }
            return ExitStatus.valid
        }
        if !message.isEmpty { context.printError(message) }
        return ExitStatus.usage
    }
}
