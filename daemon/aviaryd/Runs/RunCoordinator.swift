import AviaryKit
import AviaryTelemetry
import AviaryVM
import AviaryWorkspace
import Foundation

/// Everything the coordinator needs from outside, so a test can pass fakes.
public struct RunCoordinatorParts: Sendable {
    public var records: any RunRecords
    public var projects: any RunProjectResolving
    public var config: any RunConfigResolving
    public var agents: any RunAgentCatalog
    public var images: any RunImageSource
    public var workspaces: any RunWorkspaces
    public var vms: any RunVMHost
    public var relays: any RunRelayFactory
    /// The free bytes of the volume of the data folder (ADR 0007).
    public var freeBytes: @Sendable () throws(AviaryError) -> UInt64
    public var now: @Sendable () -> EpochMicroseconds
    public var newRunID: @Sendable () -> RunID
    /// Waits for a time. Throws when the task is cancelled.
    public var sleep: @Sendable (Duration) async throws -> Void
    public var timings: RunTimings
    /// The network a run VM really has in this build; the banner says it (M4 of the review).
    public var network: RunBanner.Network

    public init(
        records: any RunRecords, projects: any RunProjectResolving,
        config: any RunConfigResolving, agents: any RunAgentCatalog, images: any RunImageSource,
        workspaces: any RunWorkspaces, vms: any RunVMHost, relays: any RunRelayFactory,
        freeBytes: @escaping @Sendable () throws(AviaryError) -> UInt64,
        now: @escaping @Sendable () -> EpochMicroseconds = { Date().epochMicroseconds },
        newRunID: @escaping @Sendable () -> RunID = {
            RunID(generator: RunCoordinator.idGenerator)
        },
        sleep: @escaping @Sendable (Duration) async throws -> Void = {
            try await Task.sleep(for: $0)
        },
        timings: RunTimings = RunTimings(),
        network: RunBanner.Network = RunBanner.Network.thisBuild
    ) {
        self.records = records
        self.projects = projects
        self.config = config
        self.agents = agents
        self.images = images
        self.workspaces = workspaces
        self.vms = vms
        self.relays = relays
        self.freeBytes = freeBytes
        self.now = now
        self.newRunID = newRunID
        self.sleep = sleep
        self.timings = timings
        self.network = network
    }
}

/// The run coordinator (spec 3.3, 3.4, 8.8; M2 plan task 13). It takes a run from the request to
/// the end: configuration, image, disk check, share, workspace, VM, hello, `configureRun`,
/// `startAgent`, the terminal relay, and the end by exit, Stop, a closed terminal or a failure.
/// Every failure point cleans up and leaves the run recorded Failed with its reason.
public actor RunCoordinator {
    public static let idGenerator = ULIDGenerator()

    /// What the CLI and the app read after a run ended.
    private struct Report {
        var end: RunEnd
        var banner: String
        var seconds: Int
        var folder: String?
    }

    private let parts: RunCoordinatorParts
    private var sessions: [RunID: RunSession] = [:]
    private var reports: [RunID: Report] = [:]
    private var reportOrder: [RunID] = []
    /// The runs recorded Paused now (ADR 0007, plan ruling T5).
    private var pausedRuns: Set<RunID> = []
    /// The VMs paused now, for any reason, as the VM manager last said.
    private var pausedVMs: Set<VMID> = []
    /// The runs whose Stop has begun, the Stop grace included (plan ruling T13, B-7).
    private var stoppingRuns: Set<RunID> = []
    /// Spec is silent: how many finished runs the coordinator remembers for `banner` and
    /// `resultLine`.
    private static let reportLimit = 256

    public init(parts: RunCoordinatorParts) {
        self.parts = parts
    }

    /// The runs that have not ended.
    public var activeRuns: [RunID] { sessions.keys.sorted() }

    // MARK: Start

    /// Starts a run and returns when it is Running, with the terminal. A run that must wait for
    /// an image build is Queued meanwhile and `progress` gets lines. Throws before a run exists
    /// for a request that is refused (configuration, image, working folder); throws after, with
    /// the reason, for a run that failed (it is recorded Failed).
    public func start(
        _ request: StartRunRequest,
        progress: @escaping @Sendable (RunProgress) -> Void = { _ in }
    ) async throws(AviaryError) -> RunLaunch {
        try Self.refuseUnsupported(request)
        // A root the share check refuses (`/`, the home folder, a volume root) is refused here,
        // before a project file or a database row exists for it.
        try parts.workspaces.openProject(path: request.projectRoot).close()
        let project = try await parts.projects.project(forFolder: request.projectRoot)
        let config = try await parts.config.resolve(request, projectFolder: project.path)
        try Self.refuseUnsupported(config)
        let workingFolder = try Self.workingFolder(request, mount: project.path)
        let launch = try parts.agents.launch(agentId: request.agentId)
        let decision = try await parts.images.choose(
            projectId: project.id, agentId: request.agentId, settings: config.image)

        var image: RunImage?
        var warnings: [String] = []
        var phase = RunSession.Phase.starting
        switch decision {
        case .fail(let message):
            throw AviaryError(.imageMissing, message: message)
        case .boot(let chosen, let warning):
            image = chosen
            if let warning { warnings.append(warning) }
        case .wait:
            phase = .queued
        }

        let id = parts.newRunID()
        let session = RunSession(
            id: id, request: request,
            project: ProjectRecordSnapshot(id: project.id, path: project.path, name: project.name),
            config: config, launch: launch, workingFolder: workingFolder, phase: phase,
            progress: progress)
        session.image = image
        session.pendingDecision = decision
        session.warnings = warnings
        try await parts.records.insert(
            Self.row(session, state: phase == .queued ? .queued : .starting))
        try? await parts.records.touchProject(project.id, at: parts.now())
        sessions[id] = session
        session.driveTask = Task { await self.drive(session) }

        let result = await withCheckedContinuation { continuation in
            if let ready = session.startResult {
                // The session keeps no copy: the terminal handle must have one owner.
                session.startResult = nil
                continuation.resume(returning: ready)
            } else {
                session.startWaiter = continuation
            }
        }
        return try result.get()
    }

    // MARK: Stop and wait

    /// Stops a run (spec 3.4): `signal TERM` to the agent, 10 seconds, then the VM is stopped.
    /// The run ends Interrupted. Returns when the run has ended. A run that ended already is not
    /// an error.
    public func stop(_ id: RunID) async throws(AviaryError) {
        guard let session = sessions[id] else {
            if reports[id] != nil { return }
            throw AviaryError(.notFound, message: "The run \(id.rawValue) does not exist.")
        }
        // Marked before the event is handled, so an attach in between is refused too.
        if session.phase < .ending { stoppingRuns.insert(id) }
        deliver(id, .stopRequested)
        _ = await waitForEnd(session)
    }

    /// Attaches one more terminal to a Running run (spec 3.4, 14.1; plan ruling T3) and returns
    /// the client's end. The terminal sees the agent's output from now on. A run that is not
    /// Running, or whose Stop has begun, is refused with `invalidState`, one that is not known
    /// with `notFound`, and a run with all its terminals with `capacity`. A run recorded Paused
    /// is live and may be attached (plan ruling T13).
    public func attach(_ id: RunID) throws(AviaryError) -> FileHandle {
        guard let session = sessions[id] else {
            if reports[id] != nil { throw Self.notRunning(id) }
            throw AviaryError(.notFound, message: "The run \(id.rawValue) does not exist.")
        }
        guard session.phase == .running, !stoppingRuns.contains(id),
            let terminal = session.terminal
        else {
            throw Self.notRunning(id)
        }
        return try terminal.relay.attach()
    }

    static func notRunning(_ id: RunID) -> AviaryError {
        AviaryError(
            .invalidState,
            message: "The run \(id.rawValue) is not Running. Only a Running run can be attached.")
    }

    /// Waits until the run has ended and says how. Nil for an id the coordinator never saw.
    public func end(of id: RunID) async -> RunEnd? {
        if let session = sessions[id] { return await waitForEnd(session) }
        return reports[id]?.end
    }

    /// Spec 3.3 step 7 and amendment B13: the banner of a run, as printed on stderr.
    public func banner(for id: RunID) -> String? {
        sessions[id]?.banner ?? reports[id]?.banner
    }

    /// The result line of a finished run, for the preview.
    public func resultLine(for id: RunID) -> String? {
        guard let report = reports[id] else { return nil }
        return RunBanner.resultLine(seconds: report.seconds, folder: report.folder)
    }

    // MARK: Pause (ADR 0007, plan ruling T5)

    /// The VM manager paused or resumed VMs, for disk space or for sleep. `paused` is every VM
    /// paused now, for any reason. A Running run whose VM is in it is recorded Paused; a Paused
    /// run whose VM is not is recorded Running again. A run that is not Running yet changes
    /// when it gets there. A record that cannot be written leaves the run as it was.
    public func vmPauseChanged(paused: Set<VMID>) async {
        pausedVMs = paused
        for id in sessions.keys.sorted() {
            if let s = sessions[id] { await applyPause(s) }
        }
    }

    /// Whether run `id` is recorded Paused now.
    public func isPaused(_ id: RunID) -> Bool { pausedRuns.contains(id) }

    private func applyPause(_ s: RunSession) async {
        guard s.phase == .running, let vm = s.vm?.id else { return }
        let pause = pausedVMs.contains(vm)
        guard pause != pausedRuns.contains(s.id) else { return }
        // Marked before the write, so a call that comes while it waits sees the new state.
        if pause { pausedRuns.insert(s.id) } else { pausedRuns.remove(s.id) }
        do {
            try await parts.records.move(
                s.id, to: pause ? .paused : .running, startedAt: nil, endedAt: nil)
        } catch {
            guard s.phase == .running else { return }
            if pause { pausedRuns.remove(s.id) } else { pausedRuns.insert(s.id) }
        }
    }

    // MARK: Recovery (R12)

    /// After a restart: stops the VMs a dead daemon left, then marks every run found Queued,
    /// Starting or Running as Interrupted. A workspace that reached the VM's share is moved to
    /// the run's folder, as for a Stop. Returns the runs it changed.
    @discardableResult
    public func recover() async throws(AviaryError) -> [RunID] {
        _ = try await parts.vms.recoverAfterRestart()
        var changed: [RunID] = []
        var firstError: AviaryError?
        // Each run is handled on its own, so one failure leaves the others marked.
        for run in try await parts.records.activeRuns() where sessions[run.id] == nil {
            do {
                try await recoverOne(run)
                changed.append(run.id)
            } catch {
                firstError = firstError ?? error
            }
        }
        if let firstError { throw firstError }
        return changed
    }

    /// Safe after a crash between any two steps of `finish`: a workspace that was moved out
    /// already is kept and never deleted.
    private func recoverOne(_ run: Run) async throws(AviaryError) {
        var kept = parts.workspaces.movedWorkspace(run: run.id) != nil
        var moveFailed = false
        if let vm = run.vmId {
            if !kept, run.state == .running || run.state == .paused {
                if (try? await parts.workspaces.finishWorkspace(run: run.id, vm: vm)) != nil {
                    kept = true
                } else {
                    // The work may still be in the VM's share: leave it for the sweep.
                    moveFailed = true
                }
            }
            if !moveFailed { try? await parts.workspaces.discardVMFolder(vm) }
        }
        if !kept { try? await parts.workspaces.discardRunFolder(run.id) }
        try await parts.records.move(
            run.id, to: .interrupted, startedAt: nil, endedAt: parts.now())
    }

    // MARK: The run

    private func drive(_ s: RunSession) async {
        var finish: RunFinish
        do {
            try await launch(s)
            s.phase = .running
            s.reachedRunning = true
            resolveStart(s, .success(startedRun(s)))
            // A VM paused while the run was starting makes the run Paused at once.
            await applyPause(s)
            finish = await supervise(s)
        } catch {
            finish = classify(error, s)
        }
        // The cleanup runs in a task of its own, so a cancel of the run's task cannot cut it.
        let outcome = finish
        await Task { await self.finish(s, outcome) }.value
    }

    private func startedRun(_ s: RunSession) -> RunLaunch {
        // The launch takes the client's end. The session keeps no copy, so the relay's end
        // sees the client's close (H2).
        let client = s.terminal?.client
        s.terminal?.client = nil
        return RunLaunch(
            runId: s.id, banner: s.banner, warnings: s.warnings,
            terminal: client ?? FileHandle.nullDevice)
    }

    /// The sequence of spec 8.8 and 3.3 up to the running agent.
    private func launch(_ s: RunSession) async throws {
        if s.phase == .queued {
            try await waitForImage(s)
        }
        try check(s)
        try FreeSpace.checkRun(freeBytes: try parts.freeBytes())
        guard let image = s.image else {
            throw AviaryError(.internal, message: "The run has no image to boot.")
        }
        // MC-13 and M1: the image id, version and digest are stored once, before the VM starts.
        try await parts.records.setImage(s.id, image: image)

        let project = try parts.workspaces.openProject(path: s.project.path)
        s.projectShare = project
        try project.verify()
        try check(s)

        let vm = try await parts.vms.start(
            RunVMStart(
                runId: s.id, image: image, cpus: s.config.cpus,
                memoryBytes: s.config.memoryBytes, share: project))
        s.vm = vm
        watchVM(s, vm.id)
        try await parts.records.setVM(s.id, vm: vm.id)
        try check(s)

        let workspace = try await parts.workspaces.buildWorkspace(
            project: project, run: s.id, vm: vm.id, config: s.config)
        s.workspace = workspace
        try check(s)

        startPump(s, channels: vm.channels)
        try await awaitHello(s, channels: vm.channels)
        try check(s)

        let terminal = try parts.relays.makeRelay(
            guest: vm.channels, handlers: relayHandlers(s.id),
            run: RunRelayContext(
                runId: s.id, columns: s.request.columns, rows: s.request.rows))
        s.terminal = terminal
        // The terminal must be attached before the agent starts (task 10).
        await vm.channels.attachTerminal(terminal.relay)

        setTimer(s, .readyTimeout, after: parts.timings.readyWait)
        try await vm.channels.send(.configureRun(configureRun(s, workspace)))
        try await awaitReady(s)
        s.timer?.cancel()
        try check(s)

        try await vm.channels.send(.startAgent(startAgent(s)))
        terminal.relay.start()

        let started = parts.now()
        try await parts.records.move(s.id, to: .running, startedAt: started, endedAt: nil)
        s.runningSince = started
        s.banner = RunBanner.lines(
            agent: s.launch.displayName, project: s.project.name, imageVersion: image.version,
            config: s.config, workspace: workspace, network: parts.network
        ).joined(separator: "\n")
    }

    private func waitForImage(_ s: RunSession) async throws {
        guard case .wait(let startBuild, let reason)? = s.pendingDecision else { return }
        let id = s.id.rawValue
        let progress = s.progress
        progress(RunProgress(runId: id, text: reason))
        let image = try await parts.images.buildAndWait(
            projectId: s.project.id, agentId: s.request.agentId, settings: s.config.image,
            startBuild: startBuild,
            progress: { progress(RunProgress(runId: id, text: $0)) })
        s.image = image
        try check(s)
        try await parts.records.move(s.id, to: .starting, startedAt: nil, endedAt: nil)
        s.phase = .starting
    }

    /// Spec 8.8 step 7 with B18: after the report time the coordinator says "No response from
    /// the VM." and goes on waiting. Only the VM's stop, a Stop or a closed terminal ends it.
    private func awaitHello(_ s: RunSession, channels: any RunGuestChannels) async throws {
        let progress = s.progress
        let id = s.id.rawValue
        let sleep = parts.sleep
        let wait = parts.timings.helloReport
        let report = Task {
            guard (try? await sleep(wait)) != nil else { return }
            progress(RunProgress(runId: id, text: GuestChannels.noResponseMessage))
        }
        do {
            _ = try await channels.waitForHello()
        } catch {
            report.cancel()
            // The channels close when the VM stops, and the VM's own stop may be reported a
            // moment later than this failure, so the reason names both.
            throw AviaryError(
                error.code,
                message: "The VM has stopped or its guest channels closed before hello: "
                    + error.message)
        }
        report.cancel()
    }

    /// Waits for the guest's answer to `configureRun`. Anything but one `ready` ends the run.
    private func awaitReady(_ s: RunSession) async throws {
        while let event = await nextEvent(s) {
            switch event {
            case .guest(.ready):
                return
            case .guest(.status(let status)):
                throw AviaryError(
                    .invalidState,
                    message: "The guest refused the run's configuration: \(status.state)")
            case .guest(let message):
                throw AviaryError(
                    .invalidState,
                    message: "The guest sent \(message.typeName) before it was ready.")
            case .readyTimeout:
                throw AviaryError(
                    .invalidState, message: "The guest did not answer configureRun in time.")
            case .vmStopped, .stopRequested, .clientClosed, .relayFailed, .flood:
                throw RunAborted()
            case .exit, .graceOver:
                continue
            }
        }
        throw AviaryError(.internal, message: "The run's events ended before the guest was ready.")
    }

    /// The agent runs. Returns how the run ends.
    private func supervise(_ s: RunSession) async -> RunFinish {
        while let event = await nextEvent(s) {
            switch event {
            case .guest(.agentExited(let exited)):
                await drainTerminal(s)
                return .completed(code: exited.code, signal: exited.signal)
            case .exit(let code, let signal):
                return .completed(code: code, signal: signal)
            case .guest(let message):
                return .failed("The guest sent \(message.typeName) while the agent was running.")
            case .vmStopped:
                return .failed("The VM stopped while the agent was running.")
            case .relayFailed(let reason):
                return .failed(reason)
            case .flood:
                return .failed(Self.floodMessage)
            case .clientClosed:
                return await stopAgent(s, .clientClosed)
            case .stopRequested:
                return await stopAgent(s, .stopped)
            case .readyTimeout, .graceOver:
                continue
            }
        }
        return .failed("The run's events ended.")
    }

    /// `signal TERM`, then up to the grace for the agent to exit (spec 3.4).
    private func stopAgent(_ s: RunSession, _ cause: RunInterruption) async -> RunFinish {
        stoppingRuns.insert(s.id)
        try? await s.vm?.channels.send(.signal(.term))
        setTimer(s, .graceOver, after: parts.timings.stopGrace)
        while let event = await nextEvent(s) {
            switch event {
            case .guest(.agentExited(let exited)):
                return .interrupted(cause, exit: (exited.code, exited.signal))
            case .exit(let code, let signal):
                return .interrupted(cause, exit: (code, signal))
            case .graceOver, .vmStopped, .relayFailed, .flood:
                return .interrupted(cause, exit: nil)
            case .guest, .clientClosed, .stopRequested, .readyTimeout:
                continue
            }
        }
        return .interrupted(cause, exit: nil)
    }

    /// After `agentExited` the client still has to get the `exit` frame. Waits for the relay to
    /// deliver it, up to the grace.
    private func drainTerminal(_ s: RunSession) async {
        setTimer(s, .graceOver, after: parts.timings.stopGrace)
        while let event = await nextEvent(s) {
            switch event {
            case .exit, .clientClosed, .relayFailed, .graceOver, .vmStopped, .flood: return
            default: continue
            }
        }
    }

    // MARK: The end

    private func finish(_ s: RunSession, _ result: RunFinish) async {
        var result = result
        // The agent's own exit, kept even when a later step turns the end into a failure (L10).
        var seenExit: (code: Int, signal: Int)?
        switch result {
        case .completed(let code, let signal): seenExit = (code, signal)
        case .interrupted(_, let exit): seenExit = exit
        case .failed: break
        }
        s.phase = .ending
        pausedRuns.remove(s.id)
        stoppingRuns.remove(s.id)
        s.timer?.cancel()
        s.pump?.cancel()
        s.terminal?.relay.close()

        var vmMayRun = false
        if let vm = s.vm, !s.vmStopped {
            do {
                _ = try await parts.vms.stop(vm.id)
            } catch  where error.code != .notFound {
                vmMayRun = true
                result = Self.failing(
                    result, "The VM could not be stopped: \(error.message)", code: error.code)
            } catch {}
        }
        s.inbox.finish()

        // The work of a run that reached Running is kept, whatever ended it. A run that never
        // got there has no work: its run folder goes with the rest. Every step is safe to
        // repeat, and a workspace that was moved out is never deleted (H1).
        if s.reachedRunning, let vm = s.vm, s.workspace != nil, !vmMayRun {
            do {
                s.outputFolder = try await parts.workspaces.finishWorkspace(run: s.id, vm: vm.id)
            } catch {
                result = Self.failing(
                    result, "The workspace could not be moved out of the VM: \(error.message)",
                    code: error.code)
            }
        }
        if s.outputFolder == nil { s.outputFolder = parts.workspaces.movedWorkspace(run: s.id) }
        // A workspace that could not be moved stays in the VM's folder for the sweep.
        let workLeftInVM = s.reachedRunning && s.workspace != nil && s.outputFolder == nil
        if let vm = s.vm, !vmMayRun, !workLeftInVM {
            try? await parts.workspaces.discardVMFolder(vm.id)
        }
        if s.outputFolder == nil {
            // B-10: the recorder's task may still be about to create `terminal.cast`. The
            // relay was closed above; wait for the recorder to close its file, so the folder
            // is deleted with it and nothing is created in it afterwards.
            if let recorded = s.terminal?.relay as? any RunRelayRecording {
                await recorded.recordingClosed()
            }
            try? await parts.workspaces.discardRunFolder(s.id)
        }
        // The client's end of the terminal, when the run never handed it out.
        s.terminal?.client = nil
        s.projectShare?.close()

        let ended = parts.now()
        switch result {
        case .completed(let code, let signal):
            try? await parts.records.setExit(
                s.id, code: Self.exitCode(code, signal), endedAt: ended)
            try? await parts.records.move(s.id, to: .completed, startedAt: nil, endedAt: ended)
        case .interrupted(_, let exit):
            if let exit {
                try? await parts.records.setExit(
                    s.id, code: Self.exitCode(exit.code, exit.signal), endedAt: ended)
            }
            try? await parts.records.move(s.id, to: .interrupted, startedAt: nil, endedAt: ended)
        case .failed(let reason, _):
            if let exit = seenExit {
                try? await parts.records.setExit(
                    s.id, code: Self.exitCode(exit.code, exit.signal), endedAt: ended)
            }
            try? await parts.records.setFailure(s.id, reason: reason)
            try? await parts.records.move(s.id, to: .failed, startedAt: nil, endedAt: ended)
        }

        let end = Self.end(of: result)
        let seconds = s.runningSince.map { Int(max(ended - $0, 0) / 1_000_000) } ?? 0
        s.phase = .ended
        s.end = end
        if case .failed(let reason, let code) = result {
            resolveStart(s, .failure(AviaryError(code, message: reason)))
        }
        resolveStart(s, .failure(AviaryError(.internal, message: "The run ended while starting.")))
        sessions[s.id] = nil
        remember(
            s.id,
            Report(
                end: end, banner: s.banner, seconds: seconds, folder: s.outputFolder?.path))
        for waiter in s.endWaiters { waiter.resume(returning: end) }
        s.endWaiters = []
    }

    private func classify(_ error: any Error, _ s: RunSession) -> RunFinish {
        if let abort = s.abort {
            switch abort {
            case .stopRequested: return .interrupted(.stopped, exit: nil)
            case .clientClosed: return .interrupted(.clientClosed, exit: nil)
            case .relayFailed(let reason): return .failed(reason)
            case .flood: return .failed(Self.floodMessage)
            default: return .failed("The VM stopped before the agent was ready.")
            }
        }
        // M3: the kind of the failure reaches the client (`capacity` is exit 69).
        if let error = error as? AviaryError { return .failed(error.message, code: error.code) }
        return .failed("The run failed: \(error)")
    }

    private static func failing(
        _ result: RunFinish, _ reason: String, code: AviaryError.Code = .internal
    ) -> RunFinish {
        if case .failed = result { return result }
        return .failed(reason, code: code)
    }

    private static func end(of result: RunFinish) -> RunEnd {
        switch result {
        case .completed(let code, let signal): .completed(code: code, signal: signal)
        case .interrupted(let cause, _): .interrupted(cause)
        case .failed(let reason, _): .failed(reason)
        }
    }

    /// Spec is silent on the stored code of a run the agent's signal ended. R15 gives the
    /// client 128 plus the signal number, and the run records the same number.
    static func exitCode(_ code: Int, _ signal: Int) -> Int {
        signal > 0 ? 128 + signal : code
    }

    // MARK: Events

    private static let floodMessage =
        "The guest sent too many control messages before they were read."

    /// Delivers an event from outside the run's own task (a relay handler, the VM watcher,
    /// `stop`). A run that has not reached Running is cut short at once.
    private func deliver(_ id: RunID, _ event: RunEvent) {
        guard let s = sessions[id], s.phase < .ending else { return }
        if case .vmStopped = event { s.vmStopped = true }
        s.inbox.post(event)
        if s.phase < .running, event.abortsStart {
            if s.abort == nil { s.abort = event }
            s.driveTask?.cancel()
        }
    }

    private func nextEvent(_ s: RunSession) async -> RunEvent? {
        await s.inbox.next()
    }

    /// Throws when something asked to end the run while it was starting.
    private func check(_ s: RunSession) throws {
        if s.abort != nil { throw RunAborted() }
    }

    private func setTimer(_ s: RunSession, _ event: RunEvent, after wait: Duration) {
        s.timer?.cancel()
        let inbox = s.inbox
        let sleep = parts.sleep
        s.timer = Task {
            guard (try? await sleep(wait)) != nil else { return }
            inbox.post(event)
        }
    }

    private func watchVM(_ s: RunSession, _ vm: VMID) {
        let id = s.id
        let host = parts.vms
        Task {
            await host.waitUntilStopped(vm)
            self.deliver(id, .vmStopped)
        }
    }

    private func startPump(_ s: RunSession, channels: any RunGuestChannels) {
        let id = s.id
        let inbox = s.inbox
        s.pump = Task {
            for await message in channels.inbound {
                guard inbox.postGuest(message) else {
                    self.deliver(id, .flood)
                    return
                }
            }
        }
    }

    private func relayHandlers(_ id: RunID) -> TerminalRelayHandlers {
        TerminalRelayHandlers(
            clientClosed: { [weak self] in
                Task { await self?.deliver(id, .clientClosed) }
            },
            failed: { [weak self] reason in
                Task { await self?.deliver(id, .relayFailed(reason)) }
            },
            exitDelivered: { [weak self] code, signal in
                Task { await self?.deliver(id, .exit(code: code, signal: signal)) }
            })
    }

    // MARK: One-shot results

    private func resolveStart(_ s: RunSession, _ result: Result<RunLaunch, AviaryError>) {
        guard !s.startResolved else { return }
        s.startResolved = true
        if let waiter = s.startWaiter {
            waiter.resume(returning: result)
            s.startWaiter = nil
        } else {
            s.startResult = result
        }
    }

    private func waitForEnd(_ s: RunSession) async -> RunEnd {
        if let end = s.end { return end }
        return await withCheckedContinuation { continuation in
            if let end = s.end {
                continuation.resume(returning: end)
            } else {
                s.endWaiters.append(continuation)
            }
        }
    }

    private func remember(_ id: RunID, _ report: Report) {
        reports[id] = report
        reportOrder.append(id)
        while reportOrder.count > Self.reportLimit {
            reports[reportOrder.removeFirst()] = nil
        }
    }

    // MARK: Request checks and the run row

    /// R2: what v1 refuses. The CLI refuses these first; the daemon does not trust it.
    private static func refuseUnsupported(_ request: StartRunRequest) throws(AviaryError) {
        if let mode = request.filesystemMode, mode != .isolated {
            throw notInThisVersion("filesystem mode \(mode.rawValue)")
        }
        if let user = request.guestUser, !user.isAgent {
            throw notInThisVersion("guest user \(user.name)")
        }
        if request.changeApply == .automatic {
            throw notInThisVersion("automatic apply")
        }
    }

    private static func refuseUnsupported(_ config: FrozenRunConfig) throws(AviaryError) {
        if config.filesystemMode != .isolated {
            throw notInThisVersion("filesystem mode \(config.filesystemMode.rawValue)")
        }
        if !config.guestUser.isAgent {
            throw notInThisVersion("guest user \(config.guestUser.name)")
        }
        if config.changeApply == .automatic {
            throw notInThisVersion("automatic apply")
        }
    }

    private static func notInThisVersion(_ what: String) -> AviaryError {
        AviaryError(.invalidState, message: "\(what): not in this version of Aviary.")
    }

    /// The working folder inside the guest: the request's folder, which must be the project
    /// root or below it, moved to the project's own path. Both are resolved to real paths and
    /// the relative part is taken against the resolved project root `mount` (M5), so a root
    /// found above the client's folder or reached through a link gives the right folder. A
    /// folder with a `..` component is refused before anything is resolved. A path that does
    /// not exist is taken as written.
    static func workingFolder(
        _ request: StartRunRequest, mount: String
    ) throws(AviaryError) -> String {
        let folder = request.workingFolder
        guard request.projectRoot.hasPrefix("/"), folder.hasPrefix("/"), mount.hasPrefix("/") else {
            throw AviaryError(.invalidState, message: "The folders of a run must be absolute.")
        }
        let text = folder.split(separator: "/", omittingEmptySubsequences: true)
        guard !text.contains(".."), !text.contains(".") else {
            throw outside(folder, mount)
        }
        let parts = real(folder).split(separator: "/", omittingEmptySubsequences: true)
        let base = real(mount).split(separator: "/", omittingEmptySubsequences: true)
        guard !base.contains(".."), parts.count >= base.count,
            Array(parts.prefix(base.count)) == base
        else {
            throw outside(folder, mount)
        }
        let rest = parts.dropFirst(base.count)
        return rest.isEmpty ? mount : mount + "/" + rest.joined(separator: "/")
    }

    private static func outside(_ folder: String, _ root: String) -> AviaryError {
        AviaryError(
            .invalidState,
            message: "The working folder \(folder) is not inside the project \(root).")
    }

    private static func real(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    private static func row(_ s: RunSession, state: RunState) -> Run {
        let config = s.config
        return Run(
            id: s.id, projectId: s.project.id, agentId: s.request.agentId, state: state,
            cwd: s.workingFolder,
            // Spec is silent on redaction: the arguments of the user are not stored until the
            // redaction rules exist (M3). The program of the agent's definition is.
            argv: Array(s.launch.argv.prefix(1)),
            profile: config.profile, filesystemMode: config.filesystemMode,
            guestUser: config.guestUser, guestUid: config.guestUser.isAgent ? 1000 : nil,
            guestPrivileged: config.guestUser.isRoot, networkMode: config.networkMode,
            changeApply: config.changeApply, effectiveConfig: config.effectiveConfig,
            configOrigins: config.configOrigins, configHash: config.configHash)
    }

    // MARK: The guest's messages

    private static let passedVariables: Set<String> = ["TERM", "COLORTERM", "LANG"]

    /// Only the variables of spec 3.3 step 2 pass from the client: `TERM`, `COLORTERM`, `LANG`
    /// and `LC_*`. The configuration's variables and the agent definition's come after them.
    static func environment(_ s: RunSession) -> [String: String] {
        var out: [String: String] = [:]
        for (key, value) in s.request.environment
        where passedVariables.contains(key) || key.hasPrefix("LC_") {
            out[key] = value
        }
        out["TERM"] = s.request.term
        out.merge(s.config.environment) { _, new in new }
        out.merge(s.launch.environment) { _, new in new }
        return out
    }

    private func configureRun(_ s: RunSession, _ workspace: RunWorkspaceOutcome) -> ConfigureRun {
        ConfigureRun(
            runId: s.id.rawValue, mountPath: s.project.path,
            // Spec is silent: the guest user's gid and home. `agent` is uid and gid 1000.
            guestUser: RunGuestUser(name: "agent", uid: 1000, gid: 1000, home: "/home/agent"),
            workingFolder: s.workingFolder, environment: Self.environment(s),
            argv: s.launch.argv + s.config.agentArguments + s.request.arguments,
            caCertificate: "", vmLocalFolders: workspace.vmLocalFolders, homeFiles: [])
    }

    private func startAgent(_ s: RunSession) -> StartAgent {
        StartAgent(
            columns: s.request.columns, rows: s.request.rows, term: s.request.term,
            stdin: AgentStream(rawValue: s.request.stdin.rawValue) ?? .tty,
            stdout: AgentStream(rawValue: s.request.stdout.rawValue) ?? .tty,
            stderr: AgentStream(rawValue: s.request.stderr.rawValue) ?? .tty)
    }
}
