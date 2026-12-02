import AviaryKit
import Foundation

/// Why the supervisor could not do what it was asked.
public enum SupervisorError: Error, Equatable, Sendable {
    /// `launchctl bootstrap` failed; the text is its output.
    case bootstrapFailed(String)
    /// `launchctl bootout` failed and the job is still loaded.
    case bootoutFailed(String)
    /// The daemon did not answer `hello` in time.
    case daemonDidNotAnswer
    /// A base image build was asked for while runs are active.
    case runsActive(Int)
    /// A base image build was asked for and the daemon did not say which runs are active.
    case runsUnknown
    /// A base image build is already going.
    case buildInProgress
    /// The roots could not be prepared.
    case files(String)
    /// The supervisor was shut down; it starts nothing more.
    case closed
}

/// What a base image build did.
public struct BaseBuildOutcome: Sendable, Equatable {
    /// The exit status of the build child.
    public var exitStatus: Int32
    /// Whether the build was cancelled by the user.
    public var cancelled: Bool
    /// The reason the daemon could not be registered again, or nil when it is up.
    public var daemonError: String?
}

/// Owns the preview's daemon: registers it with launchd, waits for it, removes it, and runs the
/// base image build while the daemon is out (plan M6 rulings S6 and S8). It never kills a
/// process by name or pattern; it signals only the child it started.
public actor DaemonSupervisor {
    private let roots: PreviewRoots
    private let contents: URL
    private let uid: UInt32
    private let runner: ProcessRunning
    private let hello: @Sendable () async -> Bool
    private let activeRuns: @Sendable () async -> Int?
    private let sleep: @Sendable (TimeInterval) async -> Void
    private let helloWait: TimeInterval
    private let helloInterval: TimeInterval
    private var registered = false
    private var building = false
    private var child: RunningChild?
    private var cancelRequested = false
    private var closed = false
    private let bootoutWait: TimeInterval
    private let childWait: TimeInterval
    private var gateHeld = false
    private var gateWaiters: [CheckedContinuation<Void, Never>] = []

    /// Makes a supervisor.
    /// - Parameters:
    ///   - roots: the preview's folders.
    ///   - bundleContents: the app's `Contents` folder.
    ///   - uid: the user id for `gui/<uid>`.
    ///   - runner: runs `launchctl` and the build child.
    ///   - hello: answers true once the daemon answers `hello`.
    ///   - activeRuns: the number of active runs, read from the daemon by the caller, or nil
    ///     when the daemon did not answer.
    ///   - sleep: the pause between `hello` tries.
    public init(
        roots: PreviewRoots, bundleContents: URL, uid: UInt32 = getuid(),
        runner: ProcessRunning = LiveProcessRunner(),
        hello: @escaping @Sendable () async -> Bool,
        activeRuns: @escaping @Sendable () async -> Int?,
        helloWait: TimeInterval = 10, helloInterval: TimeInterval = 0.25,
        bootoutWait: TimeInterval = 25, childWait: TimeInterval = 10,
        sleep: @escaping @Sendable (TimeInterval) async -> Void = {
            try? await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000))
        }
    ) {
        self.roots = roots
        self.contents = bundleContents
        self.uid = uid
        self.runner = runner
        self.hello = hello
        self.activeRuns = activeRuns
        self.helloWait = helloWait
        self.helloInterval = helloInterval
        self.bootoutWait = bootoutWait
        self.childWait = childWait
        self.sleep = sleep
    }

    // MARK: Names

    /// The Mach service name: `ServiceName.debug(root:)` of the configuration root.
    public nonisolated var serviceName: String { ServiceName.debug(root: roots.configRoot.path) }

    /// The launchd label: `com.iraven.aviary.preview.<8 hex>`, the same 8 hex as the service.
    public nonisolated var label: String {
        "com.iraven.aviary.preview." + String(serviceName.suffix(8))
    }

    /// Where the plist is written, inside the configuration root.
    public nonisolated var plistURL: URL {
        roots.configRoot.appendingPathComponent("\(label).plist", isDirectory: false)
    }

    /// The daemon binary inside the bundle: `Contents/MacOS/aviaryd`, where the build puts it
    /// (spec 15.4) and where the launchd plist of the release names it.
    public nonisolated var daemonPath: String {
        contents.appendingPathComponent("MacOS/aviaryd").path
    }

    /// `serve` arguments of ruling S6 (after the program path).
    nonisolated var serveArguments: [String] {
        [
            "serve", "--root", roots.configRoot.path, "--data-root", roots.dataRoot.path,
            "--app-contents", contents.path,
        ]
    }

    /// The plist that registers the daemon, as the integration runner writes it (ruling R3).
    public nonisolated func plist() -> [String: Any] {
        [
            "Label": label,
            "ProgramArguments": [daemonPath] + serveArguments,
            "MachServices": [serviceName: true],
            "RunAtLoad": true,
            "KeepAlive": false,
            "ExitTimeOut": 20,
            "StandardOutPath": roots.configRoot.appendingPathComponent("aviaryd.log").path,
            "StandardErrorPath": roots.configRoot.appendingPathComponent("aviaryd.log").path,
        ]
    }

    // MARK: Start and stop

    /// Registers the daemon and waits for `hello`. A job left loaded by a crash is booted out
    /// first.
    public func start() async throws {
        await acquire()
        defer { release() }
        try await startLocked()
    }

    private func startLocked() async throws {
        guard !closed else { throw SupervisorError.closed }
        try prepareFolders()
        if try await isLoaded() { try await bootout() }
        // The app may have begun to quit during the calls above.
        guard !closed else { throw SupervisorError.closed }
        let data = try PropertyListSerialization.data(
            fromPropertyList: plist(), format: .xml, options: 0)
        do {
            try data.write(to: plistURL, options: .atomic)
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600], ofItemAtPath: plistURL.path)
        } catch {
            throw SupervisorError.files("\(error)")
        }
        // Set before the call: a quit that arrives while launchctl runs must boot the job out.
        registered = true
        let boot = try await runner.run(
            "/bin/launchctl", ["bootstrap", "gui/\(uid)", plistURL.path])
        guard boot.status == 0 else {
            // launchctl can fail and still leave the job loaded.
            registered = (try? await isLoaded()) ?? true
            throw SupervisorError.bootstrapFailed(boot.output)
        }
        let tries = Int((helloWait / helloInterval).rounded(.up)) + 1
        for attempt in 0..<tries {
            guard !closed else { throw SupervisorError.closed }
            if await hello() { return }
            if attempt < tries - 1 { await sleep(helloInterval) }
        }
        throw SupervisorError.daemonDidNotAnswer
    }

    /// Boots the daemon out and waits for launchctl to return. Does nothing when this
    /// supervisor did not register it.
    public func stop() async throws {
        await acquire()
        defer { release() }
        try await stopLocked()
    }

    private func stopLocked() async throws {
        guard registered else { return }
        try await bootout()
        registered = false
    }

    /// The end of the app: cancels a build and waits for its child (SIGKILL to that child after
    /// `childWait`), boots the daemon out and refuses every later `start()`, so a start or a
    /// build that ends after this point does not register the daemon again.
    public func shutdown() async throws {
        closed = true
        cancelRequested = true
        child?.cancel()
        let tries = Int((childWait / helloInterval).rounded(.up))
        for _ in 0..<tries where child != nil {
            await sleep(helloInterval)
            await Task.yield()
        }
        child?.kill()
        // Waits for a start or a build in flight; both stop early once `closed` is set.
        await acquire()
        defer { release() }
        // Ask launchd as well: a failed start can leave the job loaded.
        let loaded = (try? await isLoaded()) ?? false
        if registered || loaded {
            try await bootout()
            registered = false
        }
    }

    /// `stop()` then `start()`.
    public func restart() async throws {
        await acquire()
        defer { release() }
        try await stopLocked()
        try await startLocked()
    }

    // MARK: One at a time

    /// Start, stop, build and shutdown change the same launchd job, and the actor is
    /// re-entrant, so they take turns here in the order they asked.
    private func acquire() async {
        if !gateHeld {
            gateHeld = true
            return
        }
        await withCheckedContinuation { gateWaiters.append($0) }
    }

    private func release() {
        if gateWaiters.isEmpty {
            gateHeld = false
        } else {
            gateWaiters.removeFirst().resume()
        }
    }

    // MARK: Base image build

    /// Builds the base image (ruling S8): refused while a run is active; boots the daemon out;
    /// runs `aviaryd base build` as a child, passing each output line to `lines`; registers the
    /// daemon again after success, failure or cancel.
    public func buildBase(lines: @escaping @Sendable (String) -> Void) async throws
        -> BaseBuildOutcome
    {
        guard !closed else { throw SupervisorError.closed }
        guard !building else { throw SupervisorError.buildInProgress }
        // Set before the first suspension: the actor is re-entrant.
        building = true
        cancelRequested = false
        defer { building = false }
        await acquire()
        defer { release() }
        guard !closed else { throw SupervisorError.closed }
        // Booting the daemon out ends its runs, so an unknown count refuses the build. When
        // the daemon is not registered there is no run to end.
        if registered {
            guard let active = await activeRuns() else { throw SupervisorError.runsUnknown }
            guard active == 0 else { throw SupervisorError.runsActive(active) }
        }
        try await stopLocked()
        guard !closed else { throw SupervisorError.closed }

        var status: Int32 = -1
        do {
            let started = try runner.start(
                daemonPath,
                [
                    "base", "build", "--agent", "claude-code", "--root", roots.configRoot.path,
                    "--data-root", roots.dataRoot.path, "--app-contents", contents.path,
                ])
            child = started
            if cancelRequested { started.cancel() }
            for await line in started.lines { lines(line) }
            status = await started.wait()
        } catch {
            lines("Could not start the build: \(error)")
        }
        child = nil
        let cancelled = cancelRequested
        var daemonError: String?
        if !closed {
            do { try await startLocked() } catch { daemonError = "\(error)" }
        }
        return BaseBuildOutcome(exitStatus: status, cancelled: cancelled, daemonError: daemonError)
    }

    /// Cancels a running build with SIGTERM to the build child. The daemon is registered again
    /// by `buildBase` when the child ends.
    public func cancelBuild() {
        guard building else { return }
        cancelRequested = true
        child?.cancel()
    }

    // MARK: Helpers

    private func prepareFolders() throws {
        let fm = FileManager.default
        do {
            for url in [roots.configRoot, roots.dataRoot] {
                try fm.createDirectory(
                    at: url, withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700])
            }
        } catch {
            throw SupervisorError.files("\(error)")
        }
    }

    private func isLoaded() async throws -> Bool {
        try await runner.run("/bin/launchctl", ["print", "gui/\(uid)/\(label)"]).status == 0
    }

    private func bootout() async throws {
        let result = try await runner.run("/bin/launchctl", ["bootout", "gui/\(uid)/\(label)"])
        // launchctl can return while the job is still ending. The daemon holds the data folder
        // until it exits, so wait until the label is gone (the job's ExitTimeOut is 20 s).
        let tries = Int((bootoutWait / helloInterval).rounded(.up)) + 1
        for attempt in 0..<tries {
            if try await !isLoaded() { return }
            if attempt < tries - 1 { await sleep(helloInterval) }
        }
        throw SupervisorError.bootoutFailed(result.output)
    }
}
