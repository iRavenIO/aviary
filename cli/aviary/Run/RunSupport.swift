import AviaryImages
import AviaryKit
import Darwin
import Foundation
import Synchronization

/// What the run commands need from the outside, injected so tests use a fake daemon and pipes.
struct RunServices: Sendable {
    var launcher: DaemonLauncher
    var standard: StandardDescriptors
    var signals: @Sendable () -> any SessionSignalSource
    var clock: @Sendable () -> Date
    var exitWait: TimeInterval
    /// How long the final-state question to the daemon may take after a run ends.
    var stateTimeout: TimeInterval = 5
    /// How long one question of `run --task` about the changed files may take.
    var changesTimeout: TimeInterval = 60
    /// The most bytes of a patch `run --task` holds: it prints the patch whole or not at all.
    var maxPatchBytes = 256 << 20
    /// How long `run --task` waits between two questions about the run's state.
    var taskPoll: TimeInterval = 1
    /// Whether the standard descriptors are a person at a terminal: stdin and stdout both are.
    /// Only then may a run without `-i` go to the background; a script keeps pipe mode.
    var atTerminal: @Sendable (StandardDescriptors) -> Bool = {
        isatty($0.input) == 1 && isatty($0.output) == 1
    }
    /// Called at a terminal when the run start failed with `credentialMissing`. Asks the
    /// person and runs the sign-in of the agent on the same connection; true when a way was
    /// stored. Nil: nothing is offered.
    var offerSignIn:
        (
            @Sendable (_ agent: String, _ connection: DaemonConnection, _ context: CLIContext) async
                -> Bool
        )? = nil

    static func live(context: CLIContext) -> RunServices {
        RunServices(
            launcher: .live(
                environment: context.environment, homeDirectory: context.homeDirectory,
                currentDirectory: context.currentDirectory),
            standard: .process,
            signals: { SystemSignalSource() },
            clock: { Date() },
            exitWait: 2,
            offerSignIn: { agent, connection, context in
                await SignInCommand.offer(
                    agent: agent, connection: connection, context: context,
                    services: .live(context: context),
                    ask: { SignInCommand.askYes($0, context: context) })
            })
    }
}

/// The one place that asks the daemon for a run with no terminal.
enum RunDetach {
    static func apply(to request: inout StartRunRequest) { request.detached = true }
}

/// Exit statuses of the run commands.
enum RunExit {
    static let unavailable: Int32 = 75
    static let imageOrShare: Int32 = 69
    /// A run the user stopped.
    static let stopped: Int32 = 130

    /// The status for an error the daemon sent: 78 invalid configuration, 69 the image cannot
    /// be built or the share is refused, 64 an id that does not exist, 75 a daemon that is
    /// stopping, 70 anything else.
    // Spec is silent on `capacity` and `credentialMissing`; they are 69 and 70.
    static func status(for error: AviaryError) -> Int32 {
        // A daemon that is stopping is "service unavailable", not an internal fault.
        if error.isDaemonStopping { return unavailable }
        return switch error.code {
        case .configInvalid: 78
        case .imageMissing, .imageBuildFailed, .shareRefused, .capacity: imageOrShare
        case .notFound: ExitStatus.usage
        case .invalidState, .credentialMissing, .conflict, .internal: ExitStatus.failure
        }
    }
}

/// The text of the run commands' messages.
enum RunText {
    static let prefix = "Aviary \u{25B8} "

    /// `finished in <time> · changes kept in <folder>`, as `RunBanner.resultLine` words it, without
    /// the prefix. The folder comes from the daemon, so it is cleaned. No folder, no second part.
    static func resultLine(elapsed: String, folder: String?, changes: Int? = nil) -> String {
        var text = "finished in " + elapsed
        // "N files changed · review open in Aviary", only when there is a change set.
        if let changes, changes > 0 {
            text += " \u{00B7} " + (changes == 1 ? "1 file changed" : "\(changes) files changed")
            text += " \u{00B7} review open in Aviary"
        }
        if let folder, !folder.isEmpty {
            text += " \u{00B7} changes kept in " + SafeText.clean(folder, keepNewlines: false)
        }
        return text
    }

    /// "5s", "12m 34s", "1h 02m 03s".
    static func duration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let rest = total % 60
        if hours > 0 { return String(format: "%dh %02dm %02ds", hours, minutes, rest) }
        if minutes > 0 { return "\(minutes)m \(String(format: "%02d", rest))s" }
        return "\(rest)s"
    }

    /// Printed once when a terminal session starts at a terminal.
    static let detachHint =
        prefix + "press " + DetachKeyScanner.name
        + " to detach; the run goes on. Ctrl-C goes to the agent."

    /// Printed once when `attach` shows a task: its program has no input.
    static let taskHint =
        prefix + "a task: nobody can type here. Ctrl-C leaves this view; the run goes on."

    /// Printed after the detach key: the run id and how to come back or stop it.
    static func detachLines(runId: String, elapsed: String) -> [String] {
        let id = SafeText.clean(runId, keepNewlines: false)
        return [
            prefix + "detached after " + elapsed + "; run " + id + " goes on",
            prefix + "attach again with: aviary attach " + id,
            prefix + "stop it with: aviary stop " + id,
        ]
    }
}

/// What the CLI sends about the Mac side of a run.
enum RunEnvironment {
    /// Only `TERM`, `COLORTERM`, `LANG` and `LC_*` leave the Mac. A value that is
    /// long or holds a control character is not sent.
    static func allowed(_ environment: [String: String]) -> [String: String] {
        environment.filter { key, value in
            isAllowed(key) && value.utf8.count <= 256
                && value.unicodeScalars.allSatisfy { $0.value >= 0x20 && $0.value != 0x7F }
        }
    }

    static func isAllowed(_ key: String) -> Bool {
        key == "TERM" || key == "COLORTERM" || key == "LANG" || key.hasPrefix("LC_")
    }

    /// The project root of `folder`: the nearest ancestor holding `.git`, the
    /// folder itself included, never the home folder or above it. Else the folder.
    // Spec is silent on how the CLI finds the root; the daemon repeats the rule and decides.
    static func projectRoot(of folder: String, home: String) -> String {
        let start = URL(fileURLWithPath: folder).resolvingSymlinksInPath().path
        let homePath = URL(fileURLWithPath: home).resolvingSymlinksInPath().path
        // The daemon's rule (`ProjectRoot.find`): no walk for a folder outside the home folder.
        guard start.hasPrefix(homePath + "/") else { return start }
        var current = start
        while current != "/" && current != homePath {
            // A link or a file named `.git` counts too, as for the daemon.
            if (try? FileManager.default.attributesOfItem(atPath: current + "/.git")) != nil {
                return current
            }
            current = (current as NSString).deletingLastPathComponent
        }
        return start
    }

    /// The window size of the first descriptor that is a terminal, else 80 by 24.
    static func terminalSize(_ standard: StandardDescriptors) -> (columns: Int, rows: Int) {
        for fd in [standard.output, standard.error, standard.input] where isatty(fd) == 1 {
            var size = winsize()
            if ioctl(fd, TIOCGWINSZ, &size) == 0, size.ws_row > 0, size.ws_col > 0 {
                return (Int(size.ws_col), Int(size.ws_row))
            }
        }
        return (80, 24)
    }

    static func kind(_ fd: Int32) -> StreamKind { isatty(fd) == 1 ? .tty : .pipe }
}

/// A daemon call with a time limit that really ends the call. When the limit passes, the
/// connection is closed, so a call the daemon never answers fails at once and nothing waits for it.
enum DaemonCall {
    /// What `within` throws at its limit.
    static let timedOut = AviaryError(
        .internal, message: "The Aviary daemon did not answer in time.")

    private final class Answer<T: Sendable>: Sendable {
        private let held: Mutex<CheckedContinuation<T, any Error>?>

        init(_ continuation: CheckedContinuation<T, any Error>) {
            held = Mutex(continuation)
        }

        func send(_ result: Result<T, any Error>) {
            let taken = held.withLock { value -> CheckedContinuation<T, any Error>? in
                defer { value = nil }
                return value
            }
            taken?.resume(with: result)
        }
    }

    static func within<T: Sendable>(
        _ seconds: TimeInterval, closing connection: DaemonConnection,
        _ call: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<T, any Error>) in
            let answer = Answer(continuation)
            let timer = Task {
                try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
                guard !Task.isCancelled else { return }
                // The answer first: closing ends the call with an error of its own, which on a
                // loaded Mac came here before this one, and then the limit was not named.
                answer.send(.failure(timedOut))
                connection.close()
            }
            Task {
                do {
                    answer.send(.success(try await call()))
                } catch {
                    answer.send(.failure(error))
                }
                timer.cancel()
            }
        }
    }
}
