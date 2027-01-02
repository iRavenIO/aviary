import AviaryConfig
import AviaryImages
import AviaryKit
import AviaryStorage
import Darwin
import Foundation
import Synchronization

// `aviaryd serve`.
//
// The order: configuration, the app's files, the data folder lock, the services, recovery, the
// listener. A stop (the task is cancelled by SIGTERM or SIGINT in `main.swift`) runs the other
// way: new runs are refused, active runs end as Interrupted, the listener closes, the database
// closes, the lock is released, the status is 0.

extension ForegroundRunner {
    func serve(options: ForegroundOptions) async -> Int32 {
        let serving = serveEnvironment
        // A Debug build must never read the real `~/.aviary` or take the Release service name.
        // Debug options are on only in a Debug build or a test of one.
        if allowsDebugOptions && options.configRoot == nil {
            output.printError(
                "error: A Debug aviaryd serve needs --root <folder>, so it does not read the "
                    + "real configuration or take the Release service name.")
            output.printError(ForegroundArguments.usage + "\n" + ForegroundArguments.debugUsage)
            return DaemonExit.usage
        }
        // 1. The configuration, which also names the data folder (storage.root).
        // A policy never stops the daemon itself: runs, logs and the reason stay in reach.
        var resolved: RunConfigResolver.Resolved
        var problem: AviaryError?
        var policyStopsRuns: Bool
        do throws(AviaryError) {
            let loader = configLoader(options)
            let snapshot = loader.load()
            policyStopsRuns = snapshot.policy.stopsRuns
            (resolved, problem) = try RunConfigResolver(loader: loader).daemonSettings(snapshot)
        } catch {
            return fail(error)
        }

        // 2. The app's files and the data folder with its lock.
        let resources: BaseImageResources
        let folder: DataFolder
        let lock: DataFolderLock
        do throws(AviaryError) {
            resources = try self.resources(options)
            folder = try openDataFolder(options: options, config: resolved.config)
            switch try DataFolderLock.acquire(in: folder.root) {
            case .acquired(let held):
                lock = held
            case .busy(let holder):
                output.printError("error: " + Self.busyMessage(root: folder.root, holder: holder))
                return DaemonExit.unavailable
            }
        } catch {
            return fail(error)
        }
        defer { lock.release() }

        // The server's policy lies in the data folder, so the settings are read again with it:
        // the daemon's own limits meet it too (ADR 0015).
        let serverPolicy = serverPolicyStore(options: options, folder: folder)
        if let serverPolicy {
            do throws(AviaryError) {
                let loader = configLoader(options, serverPolicy: serverPolicy)
                let snapshot = loader.load()
                policyStopsRuns = snapshot.policy.stopsRuns
                (resolved, problem) = try RunConfigResolver(loader: loader).daemonSettings(snapshot)
            } catch {
                return fail(error)
            }
        }

        let log = DaemonLog(folder: folder.logs)
        log.write("aviaryd \(DaemonVersion.app) started as a service, process \(getpid()).")
        if let problem {
            log.write(problem.message)
            for finding in problem.diagnostics where policyStopsRuns {
                log.write("Policy: \(finding.keyPath): \(finding.problem) (line \(finding.line)).")
            }
        }

        // 3. The policy first: a Release build without a team identifier must not get further.
        let policy: PeerPolicy
        do throws(AviaryError) {
            policy = try serving.policy()
        } catch {
            log.write("Start-up failed: \(error.message)")
            return fail(error)
        }

        // 4. The services, then the recovery of what a dead daemon left.
        let configRootPath = options.configRoot.map(environment.absolutePath)
        let root =
            configRootPath.map { ConfigRoot(path: $0) }
            ?? ConfigRoot(homeDirectory: environment.homeDirectory)
        let services: ServeServices
        do throws(AviaryError) {
            services = try await serving.makeServices(
                ServeSetup(
                    folder: folder, resources: resources, config: resolved.config,
                    configRoot: root, homeDirectory: environment.homeDirectory,
                    physicalMemory: environment.physicalMemory, output: output, log: log,
                    appContents: options.appContents.map {
                        URL(fileURLWithPath: environment.absolutePath($0), isDirectory: true)
                    }, systemPolicyPath: environment.systemPolicyPath,
                    serverPolicy: serverPolicy, managedPath: environment.managedPath))
        } catch {
            log.write("Start-up failed: \(error.message)")
            return fail(error)
        }
        // 5. The listener. The peer check applies to every connection. It opens before the
        // recovery: `hello` answers at once and says the daemon is starting, and every
        // other call waits at the gate until the recovery has ended.
        let gate = StartGate(starting: true)
        let state = ServeState(gate: gate)
        let target = serving.target(configRootPath)
        let listener: DaemonListener
        do throws(AviaryError) {
            listener = try DaemonListener(
                target: target, policy: policy,
                exporter: { DaemonAPI(services: services, state: state) })
        } catch {
            log.write("The listener could not open: \(error.message)")
            await services.close()
            return fail(error)
        }
        listener.resume()
        serving.ready(listener)
        log.write("Listening on \(Self.describe(target)).")

        // 6. The recovery of what a dead daemon left. The gate opens when it ends, also when it
        // fails: each call then answers with that error.
        do throws(AviaryError) {
            await services.removeSpools()
            for id in try await services.runs.recover() {
                note(
                    "The run \(id.rawValue), left by an aviaryd that stopped, is Interrupted.", log)
            }
            // The builds too: a build row left "running" would make every run of its project
            // wait for ever.
            for id in try await services.recoverBuilds() {
                note(
                    "The build \(id), cut by an aviaryd that stopped, is marked failed "
                        + "(\(BuildDriver.interruptedReason)).", log)
            }
            for name in await services.sweepStaging() {
                log.write("Deleted the staging folder \(name).")
            }
            if let cluster = services.cluster {
                do { try await cluster.resume() } catch {
                    log.write("The runs on clusters could not be read: \(error.message)")
                }
            }
            gate.open()
            // After the gate, and in a task of its own, so no answer waits for it.
            // Under a policy that is not valid each would be refused and lose its mark, so they
            // wait for the next start of the daemon.
            if policyStopsRuns {
                log.write("Runs that keep running wait until Aviary starts with a valid policy.")
            } else {
                await services.runs.restartKept()
            }
        } catch {
            log.write("Recovery failed: \(error.message)")
            output.printError("error: Aviary could not recover after a stopped aviaryd.")
            gate.open(failure: error)
        }

        // 7. Serve until the task is cancelled, then stop in order, within a deadline. A second
        // signal skips the wait.
        await waitUntilCancelled()
        log.write("Stopping: the signal arrived.")
        let force = ForceStop()
        let unwatch = serving.stopSignals { force.fire() }
        defer { unwatch() }
        // The stop runs in tasks of its own, so the cancel that began it cannot cut it short.
        let finished = await ServeShutdown.run(
            deadline: serving.stopDeadline, force: force, log: { log.write($0) },
            work: {
                state.beginStop()
                await services.runs.stopRestarts()
                await ServeShutdown.stopActiveRuns(
                    services.runs, startsInFlight: { state.startsInFlight },
                    log: { log.write($0) })
                // A restart that made its run just now has stopped it by itself.
                await services.runs.restartsEnded()
                await ServeShutdown.stopActiveRuns(
                    services.runs, startsInFlight: { state.startsInFlight },
                    log: { log.write($0) })
                // A stop that was cut short must not go on to close the database.
                guard !Task.isCancelled else { return }
                listener.invalidate()
                await services.cluster?.close()
                await services.close()
            })
        guard finished else {
            listener.invalidate()
            log.write("aviaryd ended with status \(DaemonExit.failure), the stop was cut short.")
            output.printError("error: The Aviary daemon did not stop cleanly.")
            return DaemonExit.failure
        }
        log.write("aviaryd ended with status 0.")
        return DaemonExit.success
    }

    private static func describe(_ target: DaemonListener.Target) -> String {
        switch target {
        case .machService(let name): "the Mach service \(name)"
        case .anonymous: "an anonymous listener"
        }
    }

    /// The words of a second `serve` on one data folder.
    static func busyMessage(root: URL, holder: Int32?) -> String {
        let process = holder.map { " (process \($0))" } ?? ""
        return "aviaryd is already running for the data folder \(root.path)\(process)."
    }
}

/// A flag a signal sets and a waiter can wait on.
final class ForceStop: Sendable {
    private struct State {
        var fired = false
        var handler: (@Sendable () -> Void)?
    }
    private let state = Mutex(State())

    func fire() {
        let handler = state.withLock { state -> (@Sendable () -> Void)? in
            state.fired = true
            defer { state.handler = nil }
            return state.handler
        }
        handler?()
    }

    /// Calls `handler` once, now when the flag is set already.
    func onFire(_ handler: @escaping @Sendable () -> Void) {
        let now = state.withLock { state -> Bool in
            if state.fired { return true }
            state.handler = handler
            return false
        }
        if now { handler() }
    }
}

/// One answer for a race between tasks: the first to call `finish` wins.
private final class FirstAnswer: Sendable {
    private let continuation = Mutex<CheckedContinuation<Bool, Never>?>(nil)

    init(_ continuation: CheckedContinuation<Bool, Never>) {
        self.continuation.withLock { $0 = continuation }
    }

    func finish(_ value: Bool) {
        let taken = continuation.withLock { held -> CheckedContinuation<Bool, Never>? in
            defer { held = nil }
            return held
        }
        taken?.resume(returning: value)
    }
}

/// The stop of a daemon.
enum ServeShutdown {
    /// The most rounds of stopping runs that are still there. A run that was starting when the
    /// stop began shows up in a later round.
    static let rounds = 5

    /// Runs `work` and waits for it, but no longer than `deadline`, and not after `force` fires.
    /// Returns true when `work` ended in time. Work that does not end is cancelled and left.
    static func run(
        deadline: Duration, force: ForceStop, log: @escaping @Sendable (String) -> Void,
        work: @escaping @Sendable () async -> Void
    ) async -> Bool {
        await withCheckedContinuation { continuation in
            let answer = FirstAnswer(continuation)
            let job = Task {
                await work()
                answer.finish(true)
            }
            let timer = Task {
                try? await Task.sleep(for: deadline)
                guard !Task.isCancelled else { return }
                log("The stop took longer than the deadline. The daemon exits now.")
                answer.finish(false)
                job.cancel()
            }
            force.onFire {
                log("A second signal arrived during the stop. The daemon exits now.")
                answer.finish(false)
                job.cancel()
            }
            Task {
                _ = await job.value
                timer.cancel()
            }
        }
    }

    /// Stops every active run as Interrupted, as the daemon's own stop, and returns when
    /// none is left and no start is in
    /// flight. A run that cannot be stopped is logged and does not hold up the others. A start
    /// that has not yet made its run is waited for, so the run is stopped too.
    static func stopActiveRuns(
        _ runs: any RunControlling, startsInFlight: @escaping @Sendable () -> Int,
        log: @escaping @Sendable (String) -> Void
    ) async {
        var stopRounds = 0
        while stopRounds < rounds {
            let ids = await runs.activeRuns
            if ids.isEmpty {
                // New starts are refused already, so this count only goes down.
                if startsInFlight() == 0 { return }
                try? await Task.sleep(for: .milliseconds(10))
                if Task.isCancelled { return }
                continue
            }
            stopRounds += 1
            await withTaskGroup(of: Void.self) { group in
                for id in ids {
                    group.addTask {
                        do throws(AviaryError) {
                            try await runs.stopForShutdown(id)
                        } catch {
                            log("The run \(id.rawValue) could not be stopped: \(error.message)")
                        }
                    }
                }
            }
        }
    }
}

/// Waits until the current task is cancelled. Returns at once when it is cancelled already.
func waitUntilCancelled() async {
    let gate = CancellationGate()
    await withTaskCancellationHandler {
        await withCheckedContinuation { gate.wait($0) }
    } onCancel: {
        gate.open()
    }
}

/// One continuation and one flag, so a cancel before or after the wait both work.
final class CancellationGate: Sendable {
    private struct State {
        var open = false
        var waiter: CheckedContinuation<Void, Never>?
    }
    private let state = Mutex(State())

    func wait(_ continuation: CheckedContinuation<Void, Never>) {
        let resumeNow = state.withLock { state -> Bool in
            if state.open { return true }
            state.waiter = continuation
            return false
        }
        if resumeNow { continuation.resume() }
    }

    func open() {
        let waiter = state.withLock { state -> CheckedContinuation<Void, Never>? in
            state.open = true
            defer { state.waiter = nil }
            return state.waiter
        }
        waiter?.resume()
    }
}
