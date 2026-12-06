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
    /// The roots could not be prepared.
    case files(String)
    /// The supervisor was shut down; it starts nothing more.
    case closed
    /// The loaded job runs the daemon of another copy of Aviary, at this path. The supervisor
    /// leaves it alone (review S1).
    case otherCopy(program: String)
}

/// Owns the preview's daemon: registers it with launchd, waits for it and removes it (plan M6
/// ruling S6). The base image is built by the daemon itself (ruling K2 of the wave 11 plan of
/// M5), so the supervisor starts no child process.
public actor DaemonSupervisor {
    private let roots: PreviewRoots
    private let contents: URL
    private let uid: UInt32
    private let runner: ProcessRunning
    private let hello: @Sendable () async -> Bool
    private let sleep: @Sendable (TimeInterval) async -> Void
    private let helloWait: TimeInterval
    private let helloInterval: TimeInterval
    private var registered = false
    private var closed = false
    private let bootoutWait: TimeInterval
    private var gateHeld = false
    private var gateWaiters: [CheckedContinuation<Void, Never>] = []

    /// Makes a supervisor.
    /// - Parameters:
    ///   - roots: the preview's folders.
    ///   - bundleContents: the app's `Contents` folder.
    ///   - uid: the user id for `gui/<uid>`.
    ///   - runner: runs `launchctl`.
    ///   - hello: answers true once the daemon answers `hello`.
    ///   - sleep: the pause between `hello` tries.
    public init(
        roots: PreviewRoots, bundleContents: URL, uid: UInt32 = getuid(),
        runner: ProcessRunning = LiveProcessRunner(),
        hello: @escaping @Sendable () async -> Bool,
        helloWait: TimeInterval = 10, helloInterval: TimeInterval = 0.25,
        bootoutWait: TimeInterval = 25,
        sleep: @escaping @Sendable (TimeInterval) async -> Void = {
            try? await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000))
        }
    ) {
        self.roots = roots
        self.contents = bundleContents
        self.uid = uid
        self.runner = runner
        self.hello = hello
        self.helloWait = helloWait
        self.helloInterval = helloInterval
        self.bootoutWait = bootoutWait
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

    /// Registers the daemon and waits for `hello`. A job of this bundle left loaded by a crash
    /// is booted out first. A job that runs another copy's daemon is left alone and the start
    /// throws `SupervisorError.otherCopy`, unless `takeOverOtherCopy` is true (review S1). The
    /// app never passes true: neither its launch nor "Try again" stops another copy's daemon.
    public func start(takeOverOtherCopy: Bool) async throws {
        await acquire()
        defer { release() }
        try await startLocked(takeOverOtherCopy: takeOverOtherCopy)
    }

    /// `start()` without taking over another copy's job, for `DaemonSupervising`.
    public func start() async throws {
        try await start(takeOverOtherCopy: false)
    }

    private func startLocked(takeOverOtherCopy: Bool) async throws {
        guard !closed else { throw SupervisorError.closed }
        try prepareFolders()
        switch await jobOwner() {
        case .none:
            break
        case .this:
            // A job left by a crash of this copy: boot it out and register it afresh.
            try await bootout()
        case .other(let program):
            // Another copy's daemon and its runs: never stopped unless asked for.
            guard takeOverOtherCopy else { throw SupervisorError.otherCopy(program: program) }
            try await bootout()
        }
        // The app may have begun to quit during the calls above.
        guard !closed else { throw SupervisorError.closed }
        let data = try PropertyListSerialization.data(
            fromPropertyList: plist(), format: .xml, options: 0)
        do {
            try data.write(to: plistURL, options: .atomic)
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600], ofItemAtPath: plistURL.path)
        } catch {
            throw SupervisorError.files(ErrorText.plain(error))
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
        // Another copy of Aviary may have taken the label over since; its job is not ours.
        if case .other = await jobOwner() {
            registered = false
            return
        }
        try await bootout()
        registered = false
    }

    /// The end of the app: boots the daemon out and refuses every later `start()`, so a start
    /// that ends after this point does not register the daemon again.
    public func shutdown() async throws {
        closed = true
        // Waits for a start in flight; it stops early once `closed` is set.
        await acquire()
        defer { release() }
        // Ask launchd as well: a failed start can leave the job loaded. A job that runs the
        // daemon of another copy of Aviary (the label is the same for every copy that uses
        // this configuration root) belongs to that copy and is left alone.
        switch await jobOwner() {
        case .none:
            if registered { try await bootout() }
        case .this:
            try await bootout()
        case .other:
            break
        }
        registered = false
    }

    // MARK: Who owns the job

    /// Whose daemon the loaded job runs.
    public enum JobOwner: Sendable, Equatable {
        /// No job with this label is loaded.
        case none
        /// The job runs this bundle's daemon, or launchd did not say which program it runs.
        case this
        /// The job runs the daemon at this path, which is not this bundle's.
        case other(program: String)
    }

    /// The owner of the loaded job, from `launchctl print`.
    public func jobOwner() async -> JobOwner {
        guard
            let result = try? await runner.run("/bin/launchctl", ["print", "gui/\(uid)/\(label)"]),
            result.status == 0
        else { return .none }
        return Self.owner(printOutput: result.output, daemonPath: daemonPath)
    }

    /// The owner of a job from the text of `launchctl print`: the `program = <path>` line.
    /// Without that line the job counts as this bundle's, as before the check existed.
    nonisolated static func owner(printOutput: String, daemonPath: String) -> JobOwner {
        for line in printOutput.split(separator: "\n") {
            let text = line.trimmingCharacters(in: .whitespaces)
            guard text.hasPrefix("program = ") else { continue }
            let program = String(text.dropFirst("program = ".count))
            let mine = URL(fileURLWithPath: daemonPath).standardizedFileURL.path
            let theirs = URL(fileURLWithPath: program).standardizedFileURL.path
            return theirs == mine ? .this : .other(program: program)
        }
        return .this
    }

    /// The job as launchd reports it, for the app's retry rule (`DaemonRetry`). It only reads.
    public func jobStatus() async -> DaemonJobStatus {
        guard
            let result = try? await runner.run("/bin/launchctl", ["print", "gui/\(uid)/\(label)"]),
            result.status == 0
        else { return .notLoaded }
        return Self.status(printOutput: result.output, daemonPath: daemonPath)
    }

    /// The job's status from the text of `launchctl print`: the `runs = <n>` line and the owner.
    nonisolated static func status(printOutput: String, daemonPath: String) -> DaemonJobStatus {
        var runs: Int?
        for line in printOutput.split(separator: "\n") {
            let text = line.trimmingCharacters(in: .whitespaces)
            if text.hasPrefix("runs = ") { runs = Int(text.dropFirst("runs = ".count)) }
        }
        let other: String?
        if case .other(let program) = owner(printOutput: printOutput, daemonPath: daemonPath) {
            other = program
        } else {
            other = nil
        }
        return .loaded(runs: runs, otherProgram: other)
    }

    /// `stop()` then `start()`.
    public func restart() async throws {
        await acquire()
        defer { release() }
        try await stopLocked()
        try await startLocked(takeOverOtherCopy: false)
    }

    // MARK: One at a time

    /// Start, stop and shutdown change the same launchd job, and the actor is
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
            throw SupervisorError.files(ErrorText.plain(error))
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
