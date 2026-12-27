import AviaryKit
import Foundation

/// Why the CLI could not reach the daemon. The exit status is 75.
struct DaemonUnavailable: Error, Equatable {
    var reason: String
}

/// Connects to the daemon, and when that fails starts the app and retries ("launches
/// it through the app and retries for 10 seconds"). The wait, the clock, the sleep and the
/// "open the app" action are injected, so tests never open anything and never wait.
struct DaemonLauncher: Sendable {
    enum Mode: Sendable, Equatable {
        /// Release: open the app once, then retry.
        case openApp
        /// Debug with `AVIARY_ROOT`: the test runner started the daemon; only retry.
        case retryOnly
    }

    /// Makes a new connection object. Throws when this build must not connect at all.
    var makeConnection: @Sendable () throws(AviaryError) -> DaemonConnection
    var mode: Mode
    var openApp: @Sendable () -> Void
    /// How long to keep trying, in seconds.
    var wait: TimeInterval = 10
    /// The pause between tries.
    var interval: TimeInterval = 0.25
    /// How long one `hello` may take before the try counts as failed.
    var attemptTimeout: TimeInterval = 2
    /// How long to wait for a daemon that says it is still starting, in seconds. The wait
    /// counts from the first answer that says so.
    var startingWait: TimeInterval = 120
    /// Shows the line "Aviary is starting: ..." once. A plain line on standard error, so it fits
    /// a terminal and a pipe alike.
    var notice: @Sendable (String) -> Void = {
        CLIContext.writer(to: STDERR_FILENO)($0 + "\n")
    }
    var now: @Sendable () -> Date = { Date() }
    var sleep: @Sendable (TimeInterval) async -> Void = {
        try? await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000))
    }

    /// A connection that has answered `hello`, or the reason it could not be made.
    func connect() async -> Result<DaemonConnection, DaemonUnavailable> {
        let start = now()
        var opened = false
        var reason = "The Aviary daemon did not answer."
        // Set at the first `hello` that says the daemon is starting.
        var startingSince: Date?
        while true {
            let connection: DaemonConnection
            do {
                connection = try makeConnection()
            } catch {
                return .failure(DaemonUnavailable(reason: error.message))
            }
            do {
                let info = try await hello(connection)
                if !info.isStarting { return .success(connection) }
                connection.close()
                if startingSince == nil {
                    startingSince = now()
                    notice(DaemonInfo.startingText)
                }
                reason = DaemonInfo.startingText
            } catch {
                connection.close()
                // A timeout while the daemon starts keeps the reason it is starting.
                if startingSince == nil {
                    reason = (error as? AviaryError)?.message ?? "\(error)"
                }
            }
            if let since = startingSince {
                if now().timeIntervalSince(since) >= startingWait {
                    return .failure(DaemonUnavailable(reason: reason))
                }
            } else if now().timeIntervalSince(start) >= wait {
                return .failure(DaemonUnavailable(reason: reason))
            }
            if mode == .openApp && !opened && startingSince == nil {
                opened = true
                openApp()
            }
            await sleep(interval)
        }
    }

    /// `hello` with `attemptTimeout`. On the limit the connection is closed, so a daemon that
    /// never answers cannot hold the call.
    private func hello(_ connection: DaemonConnection) async throws -> DaemonInfo {
        try await DaemonCall.within(attemptTimeout, closing: connection) {
            try await connection.hello()
        }
    }

    // MARK: This process

    /// The launcher of the real command: the Release service, or in a Debug build with
    /// `AVIARY_ROOT` the development service of that root.
    static func live(
        environment: [String: String], homeDirectory: String = NSHomeDirectory(),
        currentDirectory: String = FileManager.default.currentDirectoryPath
    ) -> DaemonLauncher {
        var name = ServiceName.release
        var mode = Mode.openApp
        #if DEBUG
            if let root = environment["AVIARY_ROOT"], !root.isEmpty {
                // The same reading as the daemon's `--root`: `~` expanded, relative to the folder.
                name = ServiceName.debug(
                    root: absolutePath(root, home: homeDirectory, current: currentDirectory))
                mode = .retryOnly
            }
        #endif
        let service = name
        return DaemonLauncher(
            makeConnection: { () throws(AviaryError) -> DaemonConnection in
                let policy = try PeerPolicy.forThisProgram()
                return DaemonConnection(machServiceName: service, policy: policy)
            },
            mode: mode,
            openApp: openTheApp)
    }

    /// `path` made absolute against `current`, `~` expanded, as `aviaryd` reads `--root`.
    static func absolutePath(_ path: String, home: String, current: String) -> String {
        var text = path
        if text == "~" {
            text = home
        } else if text.hasPrefix("~/") {
            text = home + text.dropFirst()
        } else if !text.hasPrefix("/") {
            text = current + "/" + text
        }
        return URL(fileURLWithPath: text).standardized.path
    }

    /// Starts the app, which registers the daemon. Spec is silent on how: `open -a Aviary`.
    private static func openTheApp() {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = ["-g", "-a", "Aviary"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
    }
}
