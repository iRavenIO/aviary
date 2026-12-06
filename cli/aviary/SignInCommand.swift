import ArgumentParser
import AviaryKit
import Darwin
import Foundation

/// How a program the person's own terminal runs ended.
enum HostProgramOutcome: Equatable, Sendable {
    case exited(Int32)
    case notFound
    case failedToStart
}

/// What `aviary sign-in` needs from the outside, injected so tests use a fake daemon, no
/// terminal and no real program.
struct SignInServices: Sendable {
    var credential: CredentialServices
    /// Whether the person is at a terminal (standard input and output).
    var atTerminal: @Sendable () -> Bool
    /// Runs `argv` with the person's own standard input, output and error, waits for it and
    /// returns how it ended. Reads nothing from the program.
    var runProgram: @Sendable (_ argv: [String]) -> HostProgramOutcome
    /// Shows the rows as an arrow-key menu and returns the person's choice, or nil when the
    /// terminal cannot be put in raw mode (the typed prompt is used then).
    var choose: @Sendable (_ rows: [String]) -> ChoiceMenuResult?

    static func live(context: CLIContext) -> SignInServices {
        let environment = context.environment
        return SignInServices(
            credential: .live(context: context),
            atTerminal: { isatty(STDIN_FILENO) != 0 && isatty(STDOUT_FILENO) != 0 },
            runProgram: { HostProgram.run($0, path: environment["PATH"]) },
            choose: { Forms.choose(SignInCommand.wayQuestion, titles: $0, context: context) })
    }
}

/// Runs a program of the daemon's reply in the person's terminal: found on PATH, never through
/// a shell, in the terminal's foreground process group (`ForegroundProgram`), not with
/// Foundation's `Process`, whose child is stopped when it uses the terminal.
enum HostProgram {
    static func run(_ argv: [String], path: String?) -> HostProgramOutcome {
        guard let name = argv.first, !name.isEmpty,
            let executable = resolve(name, path: path)
        else { return .notFound }
        // What the command printed so far must reach the terminal before the program draws.
        fflush(stdout)
        fflush(stderr)
        return ForegroundProgram(executable: executable, arguments: Array(argv.dropFirst())).run()
    }

    static func resolve(_ name: String, path: String?) -> String? {
        let manager = FileManager.default
        // The daemon never sends a path, so a name with `/` is refused, and only absolute PATH
        // folders are searched: the program never comes from the working folder.
        guard !name.contains("/") else { return nil }
        for folder in (path ?? "/usr/bin:/bin").split(separator: ":")
        where folder.hasPrefix("/") {
            let candidate = folder + "/" + name
            var isFolder: ObjCBool = false
            if manager.fileExists(atPath: candidate, isDirectory: &isFolder), !isFolder.boolValue,
                manager.isExecutableFile(atPath: candidate)
            {
                return candidate
            }
        }
        return nil
    }
}

/// `aviary sign-in [--agent <id>] [--way <id>] [--json]` (wave 14, rulings N6 and N11).
struct SignInCommand: ContextCommand {
    static let configuration = CommandConfiguration(
        commandName: "sign-in",
        abstract: "List the ways to sign in to an agent, and store the secret of one.",
        discussion: """
            Without --way at a terminal, the command lists the ways and asks which one to set \
            up. When the way has a command that gets a token and you are at a terminal, the \
            command runs in this terminal and its output is not read; then you paste the secret at a prompt that \
            does not echo, or pipe it in on standard input. When the way links to a sign-in \
            kept on this Mac, nothing is pasted: the daemon reads that sign-in at each run \
            start and keeps no copy, and macOS may ask once to let Aviary read it. A run takes the way set with \
            `aviary run --sign-in <way>`, else the one in the settings, else the one that \
            holds a secret.
            """)

    @Option(
        name: .customLong("agent"),
        help: ArgumentHelp(
            "The agent to sign in to, such as claude-code or codex (an API key only). "
                + "Default: at a terminal, ask when there is more than one; else claude-code.",
            valueName: "id"),
        completion: .agentIds)
    var agentOption: String?

    /// The agent of the command: the option, else the default.
    var agent: String { agentOption ?? AgentCatalog.defaultAgent }

    static let wayQuestion = "Which way do you want to sign in with?"
    static let agentQuestion = "Which agent do you want to sign in to?"

    @Option(
        name: .long,
        help: ArgumentHelp(
            "The way to set up. Default: list the ways, and at a terminal ask which.",
            valueName: "id"))
    var way: String?

    @Flag(help: "Print the ways as JSON and do not ask anything. Default: a table.")
    var json = false

    func perform(in context: CLIContext) async -> Int32 {
        await perform(in: context, services: .live(context: context))
    }

    func perform(in context: CLIContext, services: SignInServices) async -> Int32 {
        var command = self
        if agentOption == nil, way == nil, !json, services.atTerminal() {
            let ids = AgentCatalog.load(context).ids
            if ids.count > 1 {
                let start = ids.firstIndex(of: AgentCatalog.defaultAgent) ?? 0
                switch Forms.choose(
                    Self.agentQuestion, titles: ids, selected: start, context: context)
                {
                case .picked(let index) where ids.indices.contains(index):
                    command.agentOption = ids[index]
                case .picked, .left:
                    return usage("no agent was chosen; nothing was stored.", context)
                case nil:
                    break  // No form: the default agent, as before.
                }
            }
        }
        return await command.performChosen(in: context, services: services)
    }

    private func performChosen(in context: CLIContext, services: SignInServices) async -> Int32 {
        if !RunCommand.isSignInForm(agent) {
            return usage(
                "--agent must be an agent id: lowercase letters, digits and hyphens.", context)
        }
        if let way, !RunCommand.isSignInForm(way) {
            return usage("--way must be a way id: lowercase letters, digits and hyphens.", context)
        }
        let (made, status) = await ImageClient.connect(
            ImageServices(
                launcher: services.credential.launcher, signals: { SystemSignalSource() }),
            context: context)
        guard let connection = made else { return status }
        defer { connection.close() }
        let reply: SignInWaysReply
        do {
            reply = try await connection.signInWays(SignInWaysRequest(agentId: agent))
        } catch {
            return ImageClient.fail(error, context: context)
        }
        if json {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            do {
                context.print(String(decoding: try encoder.encode(reply), as: UTF8.self))
            } catch {
                return ImageClient.fail(error, context: context)
            }
            return ExitStatus.valid
        }
        guard !reply.ways.isEmpty else {
            context.print("The agent \(ImageText.safe(agent)) has no way to sign in.")
            return ExitStatus.valid
        }
        var chosen: SignInWay
        if let way {
            guard let found = reply.ways.first(where: { $0.id == way }) else {
                return unknown(way, in: reply.ways, context)
            }
            chosen = found
        } else {
            guard services.atTerminal() else {
                Self.show(reply, in: context)
                return ExitStatus.valid
            }
            let rows = reply.ways.map { Self.row($0, current: reply.current) }
            switch services.choose(rows) {
            case .picked(let index) where reply.ways.indices.contains(index):
                chosen = reply.ways[index]
            case .picked, .left:
                return usage("no way was chosen; nothing was stored.", context)
            case nil:
                // Raw mode is not possible: the list and the typed prompt of old.
                Self.show(reply, in: context)
                context.writeError("Which way? Number or id: ")
                guard let answer = context.readLine()?.trimmingCharacters(in: .whitespaces),
                    !answer.isEmpty
                else { return usage("no way was chosen; nothing was stored.", context) }
                if let number = Int(answer), (1...reply.ways.count).contains(number) {
                    chosen = reply.ways[number - 1]
                } else if let found = reply.ways.first(where: { $0.id == answer }) {
                    chosen = found
                } else {
                    return unknown(answer, in: reply.ways, context)
                }
            }
        }
        return await store(chosen, connection: connection, in: context, services: services)
    }

    private func store(
        _ chosen: SignInWay, connection: DaemonConnection, in context: CLIContext,
        services: SignInServices
    ) async -> Int32 {
        if let hint = chosen.hint, !hint.isEmpty {
            context.print(SafeText.block(hint, indent: ""))
        }
        // A link way: the daemon reads the sign-in this Mac keeps. Nothing is pasted and no
        // command runs (premium plan ruling G5).
        if case .hostKeychain = chosen.setup {
            return await link(chosen, connection: connection, in: context)
        }
        // Only at a terminal: a piped secret must not reach the command's standard input.
        if case .hostCommand(let argv, _) = chosen.setup, services.atTerminal() {
            context.print("Running: " + argv.map(ImageText.safe).joined(separator: " "))
            switch services.runProgram(argv) {
            case .exited(0): break
            case .exited(let code):
                context.printError(
                    RunText.prefix + "the command ended with status \(code). You can still paste "
                        + "the secret.")
            case .notFound:
                context.printError(
                    RunText.prefix + "the program \(ImageText.safe(argv.first ?? "")) was not "
                        + "found on PATH. You can still paste the secret.")
            case .failedToStart:
                context.printError(
                    RunText.prefix + "the command could not be started. You can still paste "
                        + "the secret.")
            }
        }
        var secret: Data
        do {
            secret = try services.credential.readSecret(chosen.slot)
        } catch {
            context.printError(RunText.prefix + SafeText.clean(error.message, keepNewlines: false))
            return ExitStatus.usage
        }
        defer { CredentialCommand.Set.wipe(&secret) }
        guard !secret.isEmpty else {
            return usage("the secret is empty; nothing was stored.", context)
        }
        let request = SetCredentialRequest(
            slot: chosen.slot, label: chosen.title, kind: .header, header: chosen.header,
            format: chosen.format, hosts: chosen.hosts, placeholderPrefix: nil)
        let waiting = Waiting("Storing the secret in the Keychain", context: context)
        do {
            let saved = try await connection.setCredential(request, secret: secret)
            CredentialCommand.Set.wipe(&secret)
            waiting.end()
            context.result(
                .success,
                "Stored credential \(ImageText.safe(saved.slot)) for the way "
                    + "\(ImageText.safe(chosen.id)).")
            return ExitStatus.valid
        } catch {
            waiting.end()
            return ImageClient.failResult(error, context: context)
        }
    }

    /// What a successful link prints.
    static let linkedText =
        "Aviary now uses the Claude Code sign-in of this Mac. It reads it at each run start and "
        + "keeps no copy."

    /// Chooses a link way: the request carries its id, the daemon reads the item once (macOS
    /// may ask then) and stores only the fact that the way is chosen.
    private func link(
        _ chosen: SignInWay, connection: DaemonConnection, in context: CLIContext
    ) async -> Int32 {
        let reply: SignInWaysReply
        let waiting = Waiting("Reading the sign-in of this Mac", context: context)
        do {
            reply = try await connection.signInWays(
                SignInWaysRequest(agentId: agent, link: chosen.id))
            waiting.end()
        } catch {
            waiting.end()
            return ImageClient.failResult(error, context: context)
        }
        guard let linked = reply.ways.first(where: { $0.id == chosen.id }),
            linked.state == .stored
        else {
            // Spec is silent on the status of a link the daemon answered as not usable; 70, as
            // for any failure that is not the command line or the configuration.
            let note =
                reply.ways.first(where: { $0.id == chosen.id })?.note
                ?? "the sign-in of this Mac could not be read; nothing was stored."
            context.result(.failure, SafeText.clean(note, keepNewlines: false))
            return ExitStatus.failure
        }
        context.result(.success, Self.linkedText)
        return ExitStatus.valid
    }

    static func stateWords(_ way: SignInWay) -> String {
        switch way.state {
        case .stored: return "stored"
        case .storedInOldSlot: return "stored in the old slot \(ImageText.safe(way.credential))"
        case .empty: return "not stored"
        }
    }

    /// One menu row: the title, the state and the mark of the default way.
    static func row(_ way: SignInWay, current: String?) -> String {
        ImageText.safe(way.title) + " (" + stateWords(way) + ")"
            + (way.id == current ? ", default" : "")
    }

    private static func show(_ reply: SignInWaysReply, in context: CLIContext) {
        var rows = [["", "Id", "Title", "State", "Default"]]
        for (index, way) in reply.ways.enumerated() {
            rows.append([
                String(index + 1), ImageText.safe(way.id), ImageText.safe(way.title),
                stateWords(way), way.id == reply.current ? "*" : "",
            ])
        }
        for line in ImageText.table(rows) { context.print(line) }
        if reply.current != nil {
            context.print("* The way a run takes when nothing is set.")
        }
    }

    private func unknown(_ id: String, in ways: [SignInWay], _ context: CLIContext) -> Int32 {
        usage(
            "there is no way \"\(SafeText.clean(id, keepNewlines: false))\". The ways are: "
                + ways.map { ImageText.safe($0.id) }.joined(separator: ", ") + ".", context)
    }

    private func usage(_ text: String, _ context: CLIContext) -> Int32 {
        context.printError(RunText.prefix + text)
        return ExitStatus.usage
    }
}

extension RunCommand {
    /// The form of a way or agent id: lowercase letters, digits and hyphens, 1 to 64 bytes.
    /// Spec is silent on a longest id; 64 matches the other ids.
    static func isSignInForm(_ text: String) -> Bool {
        text.wholeMatch(of: #/[a-z0-9-]{1,64}/#) != nil
    }
}
