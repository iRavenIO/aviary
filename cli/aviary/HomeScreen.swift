import AviaryKit
import Darwin
import Foundation

/// What the home needs from outside: the daemon's data, the three run actions and the size of
/// the screen. Tests inject a fake daemon, scripted keys and a fixed size.
struct HomeServices: Sendable {
    /// The runs, the images and the sign-in state. A thrown error leaves the home.
    var load: @Sendable () async throws -> HomeData
    /// What `aviary attach <id>` does, in the given context.
    var attach: @Sendable (String, CLIContext) async -> Int32
    /// What `aviary stop <id>` does.
    var stop: @Sendable (String, CLIContext) async -> Int32
    /// What `aviary review <id>` does.
    var review: @Sendable (String, CLIContext) async -> Int32
    /// Columns and rows of the screen.
    var size: @Sendable () -> (columns: Int, rows: Int)

    static func live(context: CLIContext) -> HomeServices {
        make(
            context: context,
            launcher: .live(
                environment: context.environment, homeDirectory: context.homeDirectory,
                currentDirectory: context.currentDirectory),
            run: { .live(context: $0) }, review: { .live(context: $0) },
            size: { liveSize() })
    }

    /// The services over `launcher` and the commands' own services.
    static func make(
        context: CLIContext, launcher: DaemonLauncher,
        run: @escaping @Sendable (CLIContext) -> RunServices,
        review: @escaping @Sendable (CLIContext) -> ReviewServices,
        size: @escaping @Sendable () -> (columns: Int, rows: Int)
    ) -> HomeServices {
        let agents = AgentCatalog.listed(context)
        return HomeServices(
            load: { try await HomeScreen.load(launcher: launcher, agents: agents) },
            attach: { id, context in
                guard let command = try? AttachCommand.parse(["--", id]) else {
                    return ExitStatus.usage
                }
                return await command.perform(in: context, services: run(context))
            },
            stop: { id, context in
                guard let command = try? StopCommand.parse(["--", id]) else {
                    return ExitStatus.usage
                }
                return await command.perform(in: context, services: run(context))
            },
            review: { id, context in
                guard let command = try? ReviewCommand.parse(["--", id]) else {
                    return ExitStatus.usage
                }
                return await command.perform(in: context, services: review(context))
            },
            size: size)
    }

    /// The size of the terminal on standard error, else 80 by 24.
    static func liveSize() -> (columns: Int, rows: Int) {
        var size = winsize()
        if ioctl(STDERR_FILENO, TIOCGWINSZ, &size) == 0, size.ws_col > 0, size.ws_row > 0 {
            return (Int(size.ws_col), Int(size.ws_row))
        }
        return (80, 24)
    }
}

/// The daemon could not be reached; the reason is the launcher's.
struct HomeUnavailable: Error {
    let reason: String
}

/// `aviary` with no words at a terminal: a full-screen home on the alternate screen. The
/// terminal is entered and restored in one pair around each stay in the home, so every path
/// out (an action, Esc, Ctrl-C, the end of the input, a read error, a daemon error) leaves the
/// alternate screen, shows the cursor and turns raw mode off before anything else is printed.
enum HomeScreen {
    static let newRunLine =
        "Start a run with: aviary <agent> run, for example aviary claude-code run or "
        + "aviary codex run."
    static let nothingStopped = "Nothing was stopped."

    /// Runs the home. Nil when no keyboard or raw mode is to be had; the caller then keeps the
    /// behaviour of before.
    static func run(context: CLIContext, services: HomeServices) async -> Int32? {
        guard let terminal = context.keys() else { return nil }
        var state = HomeState(runIds: [])
        var note: String?
        var first = true
        while true {
            guard terminal.enter(fullScreen: true) else {
                return first ? nil : ExitStatus.valid
            }
            first = false
            let action: HomeAction
            do {
                action = try await stay(
                    terminal, state: &state, note: note, context: context, services: services)
            } catch {
                terminal.restore()
                return report(error, context: context)
            }
            terminal.restore()
            note = nil
            switch action {
            case .leave, .reload:
                return ExitStatus.valid
            case .newRun:
                context.print(newRunLine)
                return ExitStatus.valid
            case .attach(let id):
                return await services.attach(id, context)
            case .stop(let id):
                let shown = SafeText.clean(id, keepNewlines: false)
                switch Forms.confirm(
                    "Stop run \(shown)?", keep: "Let it run", act: "Stop the run", yes: false,
                    context: context)
                {
                case .confirmed:
                    note = await captured(context) { await services.stop(id, $0) }
                case .declined, .cannotAsk:
                    note = nothingStopped
                }
            case .review(let id):
                note = await captured(context) { await services.review(id, $0) }
            }
        }
    }

    /// One stay in the home: load, draw, read keys until one asks for something that leaves
    /// the home. R reloads in place. A read error or the end of the input leaves.
    private static func stay(
        _ terminal: any KeyTerminal, state: inout HomeState, note: String?,
        context: CLIContext, services: HomeServices
    ) async throws -> HomeAction {
        while true {
            let data = try await services.load()
            state.reload(runIds: data.runs.map(\.id))
            let action = read(terminal, state: &state) {
                let size = services.size()
                terminal.write(
                    HomeView.frame(
                        HomeView.lines(
                            data, selected: $0, note: note, styled: context.style.styled,
                            width: size.columns, height: size.rows)))
            }
            if action != .reload { return action }
        }
    }

    /// Reads keys and redraws until an action comes.
    private static func read(
        _ terminal: any KeyTerminal, state: inout HomeState, draw: (Int) -> Void
    ) -> HomeAction {
        do {
            while true {
                draw(state.selected)
                guard let byte = try terminal.readByte(timeoutTenths: nil) else { return .leave }
                var action = state.feed(byte)
                while action == nil, state.inEscape {
                    // A lone ESC is told from an arrow by a short wait for the next byte.
                    if let next = try terminal.readByte(timeoutTenths: 1) {
                        action = state.feed(next)
                    } else {
                        action = state.escapeTimedOut()
                        break
                    }
                }
                if let action { return action }
            }
        } catch {
            return .leave
        }
    }

    /// Runs `body` with its output kept, and gives its last line, cleaned, for the home.
    private static func captured(
        _ context: CLIContext, _ body: (CLIContext) async -> Int32
    ) async -> String? {
        let box = HomeCapture()
        var quiet = context
        // Plain: the home keeps one line, and it must be the answer, not the hint below it.
        quiet.style = context.style.plainForm
        quiet.writeOutput = { box.add($0, error: false) }
        quiet.writeError = { box.add($0, error: true) }
        _ = await body(quiet)
        return box.lastLine()
    }

    static func load(launcher: DaemonLauncher, agents: [String]) async throws -> HomeData {
        let connection: DaemonConnection
        switch await launcher.connect() {
        case .success(let made): connection = made
        case .failure(let failure): throw HomeUnavailable(reason: failure.reason)
        }
        defer { connection.close() }
        let runs = try await connection.listRuns(RunListRequest())
        let images = try await connection.listImages()
        var signIn: [HomeSignIn] = []
        for agent in agents {
            // Only the state of each way is read, never a secret. A daemon that cannot say
            // leaves the state unknown rather than closing the home.
            let reply = try? await connection.signInWays(SignInWaysRequest(agentId: agent))
            signIn.append(
                HomeSignIn(
                    agent: agent,
                    signedIn: reply.map { $0.ways.contains { $0.state != .empty } }))
        }
        return HomeData(runs: runs, images: images, signIn: signIn)
    }

    /// Prints why the home closed and gives the status.
    static func report(_ error: any Error, context: CLIContext) -> Int32 {
        if let error = error as? HomeUnavailable {
            context.printError(
                RunText.prefix + "the Aviary daemon is not available: "
                    + SafeText.clean(error.reason, keepNewlines: false))
            return RunExit.unavailable
        }
        return ListSupport.report(error, what: "the home could not be loaded.", context: context)
    }
}

/// The output of an action run from the home.
private final class HomeCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var output = ""
    private var error = ""

    func add(_ text: String, error toError: Bool) {
        lock.withLock {
            if toError { error += text } else { output += text }
        }
    }

    /// The last line with text: of standard output, else of standard error.
    func lastLine() -> String? {
        lock.withLock {
            for text in [output, error] {
                let lines = text.split(whereSeparator: { $0 == "\n" || $0 == "\r" }).map {
                    SafeText.clean(String($0), keepNewlines: false)
                        .trimmingCharacters(in: .whitespaces)
                }
                if let last = lines.last(where: { !$0.isEmpty }) { return last }
            }
            return nil
        }
    }
}
