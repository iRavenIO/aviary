import ArgumentParser
import AviaryConfig
import AviaryKit
import Darwin
import Dispatch
import Foundation
import Synchronization

/// The `aviary image` group: the three reading commands of task 14 and `build`.
struct ImageCommands: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "image",
        abstract: "Show, build and list the project's images and read their build logs.",
        subcommands: [
            ImageCommand.Status.self, ImageBuildCommand.self, ImageCommand.Logs.self,
            ImageCommand.List.self,
        ])
}

extension ExitStatus {
    /// The image cannot be built (spec 14.2: 69).
    static let imageNotBuilt: Int32 = 69
    /// The daemon is unavailable (spec 14.2: 75).
    static let daemonUnavailable: Int32 = 75
    /// The statuses aviaryd's foreground mode gives, passed on unchanged.
    static let fromDaemon: Set<Int32> = [
        valid, usage, imageNotBuilt, failure, daemonUnavailable, invalid,
    ]
}

/// `aviary image build [--agent <id>]` (spec 14.2, plan task 19).
///
/// Ruling Q2: in M1 the command has no XPC service to call and no virtualization entitlement
/// (spec 15.5), so it starts aviaryd in its foreground build mode, passes on aviaryd's output
/// (the build log on standard output, messages on standard error) as it comes, and exits with
/// aviaryd's status. M2 replaces the child with an XPC call.
struct ImageBuildCommand: ContextCommand {
    static let configuration = CommandConfiguration(
        commandName: "build",
        abstract: "Start a build of the project's image and follow its log.")

    @Option(help: "The agent. Only claude-code in this version.")
    var agent: String = AgentOption.firstVersionAgent

    @OptionGroup var options: ImageOptions

    /// The environment variable that names aviaryd in a Debug build.
    static let daemonVariable = "AVIARY_DAEMON"

    func perform(in context: CLIContext) async -> Int32 {
        let session = ConfigSession(
            context: context, root: options.rootOption.configRoot(in: context))
        if let refusal = AgentOption.showRefusal(agent) {
            session.printProblem(refusal.problem, hint: refusal.hint)
            return ExitStatus.usage
        }
        guard
            let daemon = DaemonLocator.find(
                environment: context.environment, executable: Bundle.main.executableURL)
        else {
            session.printProblem(
                "The Aviary daemon (aviaryd) was not found beside this command",
                hint: "run the aviary command from the Aviary app")
            return ExitStatus.daemonUnavailable
        }
        let arguments = daemonArguments(in: context)
        return await DaemonProcess.run(
            daemon, arguments: arguments, context: context, forwarder: .shared)
    }

    /// What aviaryd is started with: the current folder as the project, the agent, and the
    /// Debug options as absolute paths.
    func daemonArguments(in context: CLIContext) -> [String] {
        var arguments = ["image", "build", "--project", context.currentDirectory, "--agent", agent]
        #if DEBUG
            if let root = options.rootOption.root {
                arguments += ["--root", context.absolutePath(root)]
            }
        #endif
        if let dataRoot = options.dataRootOverride {
            arguments += ["--data-root", context.absolutePath(dataRoot)]
        }
        if let guest = options.guestBinaryOverride {
            arguments += ["--guest-binary", context.absolutePath(guest)]
        }
        return arguments
    }
}

/// Where aviaryd is.
enum DaemonLocator {
    /// `AVIARY_DAEMON` in a Debug build, else `Contents/MacOS/aviaryd` of the app whose
    /// `Contents/Helpers/aviary` is `executable` (spec 15.4, amendment B19). A link to the
    /// command, such as one on the PATH, is followed first.
    static func find(environment: [String: String], executable: URL?) -> URL? {
        #if DEBUG
            if let path = environment[ImageBuildCommand.daemonVariable], !path.isEmpty {
                return URL(fileURLWithPath: path)
            }
        #endif
        guard let executable, let daemon = bundledDaemon(besides: executable) else { return nil }
        return FileManager.default.isExecutableFile(atPath: daemon.path) ? daemon : nil
    }

    /// `Contents/MacOS/aviaryd` for a command at `Contents/Helpers/<name>`, or nil.
    static func bundledDaemon(besides executable: URL) -> URL? {
        let helpers = executable.resolvingSymlinksInPath().deletingLastPathComponent()
        guard helpers.lastPathComponent == "Helpers" else { return nil }
        let contents = helpers.deletingLastPathComponent()
        guard contents.lastPathComponent == "Contents" else { return nil }
        return contents.appendingPathComponent("MacOS/aviaryd", isDirectory: false)
    }
}

/// Runs aviaryd as a child and passes its output and status on.
enum DaemonProcess {
    /// Starts `executable` with `arguments` in the context's folder and environment, writes
    /// its output to the context as whole lines arrive, and returns the exit status: aviaryd's
    /// own when it is one of spec 14.2, else 70. A daemon that cannot start, or that is killed
    /// by a signal, gives 75.
    static func run(
        _ executable: URL, arguments: [String], context: CLIContext, forwarder: SignalForwarder
    ) async -> Int32 {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = context.environment
        process.currentDirectoryURL = URL(
            fileURLWithPath: context.currentDirectory, isDirectory: true)
        let output = Pipe()
        let error = Pipe()
        process.standardOutput = output
        process.standardError = error
        process.standardInput = FileHandle.nullDevice

        let ended = Ended()
        process.terminationHandler = { _ in ended.signal() }
        do {
            try process.run()
        } catch {
            context.printError(
                "error: The Aviary daemon \(executable.path) could not be started: "
                    + "\(error.localizedDescription)")
            return ExitStatus.daemonUnavailable
        }
        let pid = process.processIdentifier
        forwarder.add(pid)
        async let relayedOutput: Void = relay(output.fileHandleForReading, to: context.writeOutput)
        async let relayedError: Void = relay(error.fileHandleForReading, to: context.writeError)
        await ended.wait()
        forwarder.remove(pid)
        _ = await (relayedOutput, relayedError)

        switch process.terminationReason {
        case .uncaughtSignal:
            // Spec is silent on a build whose daemon dies. As for a run (spec 6.4), the daemon
            // is unavailable, 75; the build is marked failed at aviaryd's next start.
            context.printError(
                "Aviary stopped: aviaryd ended with signal \(process.terminationStatus), so the "
                    + "build was interrupted.")
            return ExitStatus.daemonUnavailable
        case .exit:
            let status = process.terminationStatus
            if ExitStatus.fromDaemon.contains(status) { return status }
            context.printError("error: aviaryd ended with the unexpected status \(status).")
            return ExitStatus.failure
        @unknown default:
            return ExitStatus.failure
        }
    }

    /// Reads `handle` to its end on a thread of its own and writes whole lines to `write`; a
    /// last line without a break is written at the end.
    static func relay(_ handle: FileHandle, to write: @escaping @Sendable (String) -> Void) async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async {
                let fd = handle.fileDescriptor
                var pending = Data()
                var buffer = [UInt8](repeating: 0, count: 64 * 1024)
                while true {
                    let count = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
                    if count < 0 && errno == EINTR { continue }
                    if count <= 0 { break }
                    pending.append(contentsOf: buffer[0..<count])
                    if let cut = pending.lastIndex(of: 0x0A) {
                        write(String(decoding: pending[...cut], as: UTF8.self))
                        pending.removeSubrange(...cut)
                    }
                }
                if !pending.isEmpty { write(String(decoding: pending, as: UTF8.self)) }
                try? handle.close()
                done.resume()
            }
        }
    }

    /// The end of the child, signalled from its termination handler.
    final class Ended: Sendable {
        private let state = Mutex<(done: Bool, waiter: CheckedContinuation<Void, Never>?)>(
            (false, nil))

        func signal() {
            let waiter = state.withLock { state in
                state.done = true
                defer { state.waiter = nil }
                return state.waiter
            }
            waiter?.resume()
        }

        func wait() async {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let resumeNow = state.withLock { state in
                    if state.done { return true }
                    state.waiter = continuation
                    return false
                }
                if resumeNow { continuation.resume() }
            }
        }
    }
}

/// Passes SIGINT, SIGTERM and SIGHUP on to the running aviaryd children, so a stopped command
/// lets aviaryd cancel its build and clean up instead of leaving it behind. With no child
/// running, the signal has its usual effect.
final class SignalForwarder: Sendable {
    static let signals = [SIGINT, SIGTERM, SIGHUP]

    /// The forwarder of this process. It installs its handlers on first use.
    static let shared = SignalForwarder(installsHandlers: true)

    private let children = Mutex<Set<pid_t>>([])
    private let sources: Mutex<[any DispatchSourceSignal]> = Mutex([])

    /// A forwarder; with `installsHandlers` false it only forwards what `deliver` is given,
    /// which is how tests use it.
    init(installsHandlers: Bool) {
        guard installsHandlers else { return }
        let made = Self.signals.map { number -> any DispatchSourceSignal in
            Darwin.signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
            source.setEventHandler { [weak self] in self?.deliver(number) }
            source.resume()
            return source
        }
        sources.withLock { $0 = made }
    }

    func add(_ pid: pid_t) {
        _ = children.withLock { $0.insert(pid) }
    }

    func remove(_ pid: pid_t) {
        _ = children.withLock { $0.remove(pid) }
    }

    /// Sends `number` to every child, or, with none, gives it its default effect.
    func deliver(_ number: Int32) {
        let pids = children.withLock { $0 }
        guard !pids.isEmpty else {
            let installed = sources.withLock { !$0.isEmpty }
            if installed {
                Darwin.signal(number, SIG_DFL)
                raise(number)
            }
            return
        }
        for pid in pids { kill(pid, number) }
    }
}
