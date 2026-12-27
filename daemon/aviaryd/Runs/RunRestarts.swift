import AviaryGateway
import AviaryKit
import AviaryStorage
import AviaryVM
import AviaryWorkspace
import Foundation
import Synchronization

/// What a restart must know about how a run was started and no other column says. It is the member `start` of `runs.stats`, written with the run's row.
struct RunStartFacts: Equatable {
    /// The project's root folder and its identity when the run started: the UUID of its volume,
    /// since macOS gives the device number at mount time, and its file id.
    var project: String
    var volumeUUID: String?
    var file: UInt64
    /// The person gave the agent arguments. They are never stored, so such a run can't come back
    /// as it was.
    var hasArguments = false
    var noSavedState = false
    /// A run of several folders.
    var hasRoots = false
    /// A task run, which is never kept.
    var isTask = false
    /// A run with nobody there: nobody answers its access requests.
    var hasNobody = false
    var imageTag: String?
    /// The kept run this one continues.
    var continues: RunID?
    /// What the run could reach outside its configuration.
    var access: KeptRunAccess

    init(_ s: RunSession) {
        project = s.project.path
        volumeUUID = s.project.volumeUUID
        file = s.project.fileID
        hasArguments = !s.request.arguments.isEmpty
        noSavedState = s.request.noSavedState == true
        hasRoots = s.request.directRoots != nil
        isTask = s.isTask
        hasNobody = s.isHeadless
        imageTag = s.request.imageTag?.rawValue
        continues = s.kept?.run.id
        access = KeptRunAccess(s)
    }

    private static func members(_ run: Run) -> [String: RecordJSON]? {
        guard case .object(let stats)? = run.stats, case .object(let start)? = stats["start"]
        else { return nil }
        return start
    }

    /// The kept run that `run` continues, as its row says.
    static func continues(_ run: Run) -> RunID? {
        guard case .string(let id)? = members(run)?["continues"] else { return nil }
        return RunID(rawValue: id)
    }

    /// Whether the run was started with the life `task`.
    static func isTask(_ run: Run) -> Bool { members(run)?["task"] == .bool(true) }

    /// Whether the run was started with the interaction `none`.
    static func hasNobody(_ run: Run) -> Bool { members(run)?["nobody"] == .bool(true) }

    /// Why a live run could never come back, whatever its mark says.
    static func neverComesBack(_ run: Run) -> String? {
        let start = members(run)
        if isTask(run) { return taskReason }
        if start?["arguments"] == .bool(true) { return argumentsReason }
        return start?["roots"] == .bool(true) ? rootsReason : nil
    }

    static let argumentsReason =
        "it was started with arguments for the agent, which Aviary does not store"
    static let rootsReason = "it has several folders"
    static let taskReason = "it is a task, which ends with its program"

    init?(_ run: Run) {
        guard let start = Self.members(run),
            case .string(let project)? = start["project"],
            case .string(let file)? = start["file"], let fileID = UInt64(file),
            let access = KeptRunAccess(start["access"])
        else { return nil }
        self.project = project
        self.file = fileID
        self.access = access
        if case .string(let uuid)? = start["volumeUUID"] { volumeUUID = uuid }
        continues = Self.continues(run)
        // Anything but a plain false counts as set.
        hasArguments = start["arguments"] != .bool(false)
        noSavedState = start["noSavedState"] != .bool(false)
        hasRoots = start["roots"] != .bool(false)
        if case .string(let tag)? = start["imageTag"] { imageTag = tag }
    }

    var stats: RecordJSON {
        var start: [String: RecordJSON] = [
            "project": .string(project), "file": .string("\(file)"),
            "arguments": .bool(hasArguments), "noSavedState": .bool(noSavedState),
            "roots": .bool(hasRoots),
        ]
        if let volumeUUID { start["volumeUUID"] = .string(volumeUUID) }
        if let continues { start["continues"] = .string(continues.rawValue) }
        if let access = access.record { start["access"] = access }
        if let imageTag { start["imageTag"] = .string(imageTag) }
        if isTask { start["task"] = .bool(true) }
        if hasNobody { start["nobody"] = .bool(true) }
        return .object(["start": .object(start)])
    }

    /// The project must be the one the run had: the same record, on the same folder. A folder
    /// that was deleted and made again, or replaced, has another file id.
    func checkProject(
        _ found: ProjectRecord, volumeUUID now: String?, of run: Run
    ) throws(AviaryError) {
        guard let was = volumeUUID, let now else {
            throw AviaryError(
                .conflict,
                message: "the volume of the project folder \(project) has no UUID, so Aviary "
                    + "cannot tell that it is still the same folder.")
        }
        guard found.id == run.projectId, found.path == project, now == was, found.fileID == file
        else {
            throw AviaryError(
                .conflict, message: "the project folder \(project) is not the one the run had.")
        }
    }
}

/// The kept run that a new run continues.
struct KeptStart: Sendable {
    var run: Run
    var facts: RunStartFacts
    /// The disk to boot from; nil when none is left.
    var disk: KeptDisk?
    /// The new run's id, when the end of the old run named it already.
    var newRun: RunID?
}

/// The first answer of a restart: true when nothing is left to do, false when it must be tried
/// again. The turn also ends without an answer, so a start that hangs does not hold up the next.
private final class RestartTurn: Sendable {
    private struct State {
        var answer: Bool?
        var waiter: CheckedContinuation<Bool, Never>?
    }
    private let state = Mutex(State())

    /// False when the turn had ended already.
    @discardableResult
    func finish(_ answer: Bool) -> Bool {
        let (first, waiter) = state.withLock {
            state -> (Bool, CheckedContinuation<Bool, Never>?) in
            guard state.answer == nil else { return (false, nil) }
            state.answer = answer
            defer { state.waiter = nil }
            return (true, state.waiter)
        }
        waiter?.resume(returning: answer)
        return first
    }

    func wait() async -> Bool {
        await withCheckedContinuation { waiter in
            let answer = state.withLock { state -> Bool? in
                if state.answer == nil { state.waiter = waiter }
                return state.answer
            }
            if let answer { waiter.resume(returning: answer) }
        }
    }
}

/// What a try to bring a run back came to.
private enum RestartOutcome {
    /// Nothing is left to do for this run.
    case done
    /// It waits for disk space.
    case noSpace
    /// It failed for a reason that may pass.
    case again
}

/// Runs marked "Keep running" come back after the daemon or the Mac restarted, and with the rule
/// `always` also after the agent exited or the VM crashed.
///
/// A run waits for its restart while it has ended, has `keepRunning` and has `vmDiskKept`. Only
/// the ends that `endsForRestart` names and the recovery after a crash make that state; every
/// other end takes the mark off. A run that gives up keeps `vmDiskKept`, so a resume by hand
/// within the disk's 24 hours finds the newest conversation. The mark is on one run of a chain at
/// a time: it moves to the
/// new run in one
/// transaction, just before the new VM takes the disk.
extension RunCoordinator {
    static let restartLimit = 5
    static let restartWindow: EpochMicroseconds = 600_000_000
    /// How often a run that waits for disk space is tried again.
    static let restartDiskWait: Duration = .seconds(300)
    /// A start that takes longer goes on, and the next run has its turn: a start may wait for
    /// memory or for the guest without a limit.
    static let restartStartWait: Duration = .seconds(120)

    static let workNotSaved = "its workspace could not be saved"
    static let diskGone =
        "The VM disk of the run before is gone, so this run starts from its image with the saved "
        + "agent state."
    static let diskRefused =
        "The run starts from its image with the saved agent state, so the newest part of the "
        + "conversation may be missing."
    static let endingError = AviaryError(
        .invalidState, message: "Keep running was not changed: the run is ending.")
    static let waitsForDisk = "This run is waiting for disk space before it comes back."
    static let restartsStoppedError = AviaryError(
        .invalidState, message: "The daemon is stopping.")

    // MARK: The daemon's calls

    /// Starts every run that waits for its restart, one after the other, in a task of its own.
    /// Returns at once. Called after `recover`, and when a run that ended by itself must be tried
    /// again later.
    public func restartKept() {
        guard !restartsStopped else { return }
        guard restartTask == nil else {
            restartAgain = true
            return
        }
        restartTask = Task { await self.restartLoop() }
    }

    /// The daemon is stopping: no further run comes back. A start under way ends as a run the
    /// daemon stops.
    public func stopRestarts() {
        restartsStopped = true
        restartTask?.cancel()
        for task in comebacks.values { task.cancel() }
    }

    /// Returns when no restart is under way. Call `stopRestarts` first.
    public func restartsEnded() async {
        while let task = restartTask ?? comebacks.values.first ?? restartAttempts.values.first {
            await task.value
        }
    }

    /// The daemon's own stop of a run (an update, a logout, SIGTERM). It ends the run as `stop`
    /// does, but a run marked to keep running keeps its mark and its VM's disk.
    public func stopForShutdown(_ id: RunID) async throws(AviaryError) {
        if let session = sessions[id] {
            shutdownRuns.insert(id)
            // A stop the person asked for first stays theirs.
            if !stoppingRuns.contains(id) { session.stoppedByDaemon = true }
        }
        try await stopSession(id, by: .macSystem)
    }

    /// The mark of a live run was stored as `on` with `rule` (`setKeepRunning`): its standby clock
    /// is held or counts again from now. A run that went on standby by itself is woken; one paused
    /// by hand stays paused. Throws, and takes the mark off again, when the run's end had been
    /// decided already.
    public func keepRunningChanged(
        _ id: RunID, on: Bool, rule: RestartRule? = nil
    ) async throws(AviaryError) {
        guard let s = sessions[id], !s.isDesktop else { return }
        if s.markSettled {
            if on, let row = try? await parts.records.storedRun(id), row.keepRunning,
                !row.vmDiskKept
            {
                try? await parts.records.clearKept(id)
            }
            throw Self.endingError
        }
        s.keepRunningCalls += 1
        let call = s.keepRunningCalls
        var now = on
        if s.kept != nil {
            s.keepChoice = (on, rule ?? s.keepChoice?.rule)
            // The mark may have moved over the choice just after it was stored.
            if s.markMoved { try? await storeKeepChoice(s) }
        } else if let row = try? await parts.records.storedRun(id) {
            // The row says the last word.
            now = row.keepRunning
        }
        guard call == s.keepRunningCalls else { return }
        s.keepsRunning = now
        s.standby?.hold(now || s.isTask)
        guard now, !s.standbyByHand else { return }
        // A wake that fails is logged; the next input tries again.
        try? await wakeFromStandby(id, cause: .kept)
    }

    /// Writes what the person chose for a run that continues a kept one over the mark that moved.
    func storeKeepChoice(_ s: RunSession) async throws(AviaryError) {
        guard let choice = s.keepChoice else { return }
        if choice.on {
            try await parts.records.setKeepRunning(s.id, on: true, rule: choice.rule)
        } else {
            try await parts.records.clearKept(s.id)
        }
    }

    // MARK: The marks

    /// Whether the run's mark means that a restart brings it back.
    static func comesBack(_ run: Run) -> Bool {
        run.keepRunning && run.title != DesktopRun.label
            && run.restartRule.flatMap(RestartRule.init(rawValue:)).map { $0 != .never } == true
    }

    /// The runs a dead daemon left live that come back; their disk is marked before the VMs are
    /// swept. Every other marked run loses its mark.
    func markKeptAfterCrash(_ live: [Run]) async -> Set<RunID> {
        var kept: Set<RunID> = []
        for run in live where run.keepRunning && sessions[run.id] == nil {
            guard Self.comesBack(run) else {
                try? await parts.records.clearKept(run.id)
                continue
            }
            guard run.startedAt != nil || run.resumeOf != nil else {
                await giveUpKept(run.id, "it had not started yet")
                continue
            }
            if (try? await parts.records.setDiskKept(run.id, true)) != nil { kept.insert(run.id) }
        }
        return kept
    }

    /// At a run's end: true when it comes back, and then its disk is marked. Otherwise the mark
    /// goes. Two ends leave it: a stop by the daemon, and with `always` an end nobody asked for
    /// (`nobodyEnded`). With `after-restart` a run that came back and at once found no
    /// conversation to continue has one more try, with a fresh conversation. A failure of any
    /// other kind (a terminal or a guest that broke the protocol, the gateway) stays an end. A run
    /// that was coming back and failed before it was Running is tried again (`mayRetry`).
    func endsForRestart(_ s: RunSession, _ result: RunFinish) async -> Bool {
        s.markSettled = true
        guard !s.isDesktop, let row = try? await parts.records.storedRun(s.id), row.keepRunning
        else { return false }
        s.retryReason = mayRetry(s, result)
        var waits = s.retryReason != nil
        switch result {
        case _ where waits: break
        case .interrupted:
            waits = shutdownRuns.contains(s.id) && (s.reachedRunning || row.resumeOf != nil)
        case .failed(_, .capacity):
            waits = s.kept != nil && !s.reachedRunning && !hasDiskSpace
        case .completed, .failed:
            waits =
                nobodyEnded(s)
                && (row.restartRule == RestartRule.always.rawValue
                    || (s.failedContinue && s.kept != nil))
        }
        if waits, Self.comesBack(row),
            (try? await parts.records.setDiskKept(s.id, true)) != nil,
            // Read again: a Stop may have taken the mark off meanwhile.
            (try? await parts.records.storedRun(s.id))?.keepRunning == true
        {
            if !s.endedByItself && s.retryReason == nil || restartsStopped {
                keptNote(s.id, "This run comes back when Aviary starts again.")
            }
            return true
        }
        try? await parts.records.clearKept(s.id)
        return false
    }

    /// Why the start of a run that continues a kept one failed, when the same start may work a
    /// moment later: not a refusal, not a Stop and not a full disk, which has a wait of its own.
    private func mayRetry(_ s: RunSession, _ result: RunFinish) -> String? {
        guard s.kept != nil, !s.reachedRunning, !stoppingRuns.contains(s.id) else { return nil }
        switch result {
        case .failed(let reason, let code):
            if Self.isRefusal(code) || code == .capacity && !hasDiskSpace { return nil }
            return reason
        case .interrupted(.gatewayStopped, _):
            return "its \(RunGateway.stoppedMessage)"
        case .interrupted, .completed: return nil
        }
    }

    /// The errors another try would only repeat.
    static func isRefusal(_ code: AviaryError.Code) -> Bool {
        [.configInvalid, .conflict, .notFound].contains(code)
    }

    /// The person ended the run: it and the run it continues lose the mark. The old run first,
    /// so a move of the mark under way either fails or is undone here. True when the run had
    /// ended and was waiting for its restart.
    func forgetKept(_ id: RunID) async throws(AviaryError) -> Bool {
        if let session = sessions[id] {
            personEnded.insert(id)
            if let old = session.kept?.run {
                if comebacks[old.id] != nil || restartAttempts[old.id] != nil {
                    personEnded.insert(old.id)
                }
                try? await parts.records.clearKept(old.id)
            }
            try? await parts.records.clearKept(id)
            return false
        }
        guard let run = try await parts.records.storedRun(id), run.keepRunning, run.vmDiskKept
        else { return false }
        let disks = await diskLine(of: run)
        try await parts.records.clearKept(id)
        waitingForDisk.remove(id)
        if comebacks[id] != nil || restartAttempts[id] != nil { personEnded.insert(id) }
        await forgetComeback(id)
        await dropDisks(disks.map(\.id))
        return true
    }

    /// The person is about to delete `id`: once its row is gone, nothing says which disks are its.
    public func willDelete(_ id: RunID) async {
        guard let run = try? await parts.records.storedRun(id), run.vmDiskKept else { return }
        disksOfDeleted[id] = await diskLine(of: run).map(\.id)
    }

    /// Stops the runs that go on from `id`, in the name of `actor`: the one that takes or took its
    /// mark, and the ones after it. False when there was none to stop. `startingOnly`: only a run
    /// that is still on its way up. A person who clears an old run from the history does not mean
    /// the run that works on since then.
    func stopSuccessors(
        of id: RunID, by actor: EventActor, startingOnly: Bool = false
    ) async throws(AviaryError) -> Bool {
        var stopped = false
        for next in await successors(of: id) {
            if startingOnly, sessions[next]?.reachedRunning != false { continue }
            if sessions[next] != nil {
                _ = try await forgetKept(next)
                try await stopSession(next, by: actor)
                await forgetComeback(next)
                stopped = true
            } else if try await forgetKept(next) {
                stopped = true
            }
        }
        return stopped
    }

    private func successors(of id: RunID) async -> [RunID] {
        var stored = (try? await parts.records.keptRuns()) ?? []
        if let run = try? await parts.records.storedRun(id) {
            stored += (try? await chainRuns(of: run).runs) ?? []
        } else {
            stored += (try? await parts.records.resumes(of: id)) ?? []
        }
        var out: [RunID] = []
        var next = [id]
        while let current = next.popLast() {
            let live = sessions.values.filter { $0.kept?.run.id == current }.map(\.id)
            let ended = stored.filter { RunStartFacts.continues($0) == current }.map(\.id)
            for run in Set(live + ended) where run != id && !out.contains(run) {
                out.append(run)
                next.append(run)
            }
        }
        return out
    }

    /// The person stopped or deleted the run: no try of it is left, and no disk.
    func forgetComeback(_ id: RunID) async {
        comebacks[id]?.cancel()
        promisedRuns[id] = nil
        await dropKeptDisk(id)
    }

    // MARK: After an end nobody asked for

    /// The id of the run that will continue `id`, which has just ended by itself or whose start
    /// failed with `failure`; its last note names it. Nil when the run does not come back in this
    /// daemon's life: the person took the mark off, the daemon stops, or it came back too often.
    func planComeback(_ id: RunID, failure: String?) async -> RunID? {
        guard var row = try? await parts.records.storedRun(id) else { return nil }
        guard row.keepRunning else {
            if failure == nil { await dropDisks([id]) }
            return nil
        }
        guard Self.isWaiting(row), !restartsStopped else { return nil }
        await countOn(&row)
        guard row.restartCount < Self.restartLimit else {
            await giveUpKept(id, failure ?? Self.tooOften)
            return nil
        }
        let new = parts.newRunID()
        if let failure { keptNote(id, "It could not start: \(Self.sentence(failure))") }
        keptNote(id, "The run will be started again as \(new.rawValue).")
        return new
    }

    /// Runs that each lived less than `restartWindow` count together, however long all of them
    /// took. One that lived longer starts the count anew.
    private func countOn(_ run: inout Run) async {
        let now = parts.now()
        let lived = run.startedAt.map { (run.endedAt ?? now) - $0 } ?? 0
        if lived >= Self.restartWindow { run.restartCount = 0 }
        try? await parts.records.setRestarts(run.id, count: run.restartCount, windowStart: now)
    }

    /// Brings `id` back as `new`: at once the first time, then after 5, 10, 20 and 40 seconds.
    func scheduleComeback(_ id: RunID, _ new: RunID) {
        guard !restartsStopped else { return }
        promisedRuns[id] = new
        comebacks[id] = Task { await self.comeback(id) }
    }

    private func comeback(_ id: RunID) async {
        var again = true
        while again, let row = try? await parts.records.storedRun(id) {
            again = false
            let wait = Self.restartWait(after: restartWindow(of: row).tries)
            if wait > .zero, (try? await parts.sleep(wait)) == nil { break }
            guard !Task.isCancelled, !restartsStopped else { break }
            switch await restartOne(id) {
            case .done: break
            case .again: again = true
            case .noSpace:
                comebacks[id] = nil
                restartKept()
            }
        }
        comebacks[id] = nil
        personEnded.remove(id)
    }

    /// The wait before a try, after `tries` in the window.
    static func restartWait(after tries: Int) -> Duration {
        tries < 1 ? .zero : .seconds(5 << min(tries - 1, 3))
    }

    /// Deletes the kept disk of a run that will not come back. `search`: also a disk this daemon
    /// has not met yet, for a run that is known to have kept one. A stopped VM without that mark may
    /// hold work that could not be moved out, so it is never searched for.
    func dropKeptDisk(_ id: RunID, search: Bool = false) async {
        var vms = [keptVMs.removeValue(forKey: id)].compactMap { $0 }
        if search {
            for vm in (try? await parts.records.stoppedVMs(of: id)) ?? [] where !vms.contains(vm) {
                if await parts.vms.hasStoppedDisk(vm) { vms.append(vm) }
            }
        }
        for vm in vms { try? await parts.workspaces.discardVMFolder(vm) }
    }

    /// Deletes the disks of runs that kept one, for good.
    func dropDisks(_ runs: [RunID]) async {
        for id in runs {
            try? await parts.records.setDiskKept(id, false)
            await dropKeptDisk(id, search: true)
        }
    }

    /// The run stays ended, and says why. Its disk stays for its 24 hours, for a resume by hand,
    /// unless its folder holds work that must be moved out first.
    func giveUpKept(_ id: RunID, _ why: String, keepsDisk: Bool = true) async {
        let row = try? await parts.records.storedRun(id)
        try? await parts.records.clearKept(id)
        if keepsDisk, row?.vmDiskKept == true { try? await parts.records.setDiskKept(id, true) }
        waitingForDisk.remove(id)
        promisedRuns[id] = nil
        let text =
            "This run was marked to keep running and did not come back: " + Self.sentence(why)
        keptNote(id, text)
        await parts.records.recordRestart(id, text)
    }

    private static func sentence(_ text: String) -> String {
        text.hasSuffix(".") ? text : text + "."
    }

    /// The new VM runs from the old disk: what is left of the old folder is of no more use. A disk
    /// the VM refused stays for its 24 hours.
    func releaseOldDisk(_ s: RunSession) async {
        guard s.tookDisk, let disk = s.disk else { return }
        for id in Set([disk.run] + (s.kept.map { [$0.run.id] } ?? [])) {
            try? await parts.records.setDiskKept(id, false)
            await dropKeptDisk(id)
        }
        // A disk that an earlier daemon left is not in `keptVMs`.
        try? await parts.workspaces.discardVMFolder(disk.vm)
    }

    // MARK: The restart

    private var hasDiskSpace: Bool {
        guard let free = try? parts.freeBytes() else { return false }
        do {
            try FreeSpace.checkRun(freeBytes: free)
            return true
        } catch {
            return false
        }
    }

    private static func isWaiting(_ run: Run) -> Bool {
        run.vmDiskKept && run.state.isEnded && comesBack(run)
    }

    private func restartLoop() async {
        defer { restartTask = nil }
        while !restartsStopped, !Task.isCancelled {
            restartAgain = false
            guard let runs = try? await parts.records.keptRuns() else { return }
            var again = false
            for run in runs where Self.isWaiting(run) {
                if restartsStopped { return }
                // Another task has it.
                if comebacks[run.id] != nil || restartAttempts[run.id] != nil { continue }
                if await !restartInTurn(run.id) { again = true }
            }
            guard again || restartAgain,
                (try? await parts.sleep(Self.restartDiskWait)) != nil
            else { return }
        }
    }

    /// Starts one run and waits for it, but no longer than `restartStartWait`. False when it must
    /// be tried again. A start that goes on after its turn asks for another pass itself.
    private func restartInTurn(_ id: RunID) async -> Bool {
        let turn = RestartTurn()
        restartAttempts[id] = Task { await self.attempt(id, turn) }
        let sleep = parts.sleep
        let timer = Task {
            guard (try? await sleep(Self.restartStartWait)) != nil else { return }
            turn.finish(true)
        }
        defer { timer.cancel() }
        return await withTaskCancellationHandler {
            await turn.wait()
        } onCancel: {
            turn.finish(true)
        }
    }

    private func attempt(_ id: RunID, _ turn: RestartTurn) async {
        let outcome = await restartOne(id)
        restartAttempts[id] = nil
        personEnded.remove(id)
        switch outcome {
        case .done: turn.finish(true)
        case .noSpace: if !turn.finish(false) { restartKept() }
        case .again:
            // The next tries have their own waits, so the next run has its turn.
            comebacks[id] = Task { await self.comeback(id) }
            turn.finish(true)
        }
    }

    /// Brings one run back, or says why not.
    private func restartOne(_ id: RunID) async -> RestartOutcome {
        // Read again: the person may have stopped or deleted it while others started.
        guard let read = try? await parts.records.storedRun(id), Self.isWaiting(read),
            sessions[id] == nil
        else { return .done }
        var run = read
        guard hasDiskSpace else {
            if waitingForDisk.insert(id).inserted {
                keptNote(id, Self.waitsForDisk)
                await parts.records.recordRestart(id, Self.waitsForDisk)
            }
            return .noSpace
        }
        waitingForDisk.remove(id)
        let new = promisedRuns.removeValue(forKey: id) ?? parts.newRunID()
        do throws(AviaryError) {
            try await countRestart(&run)
            guard let facts = RunStartFacts(run) else {
                throw AviaryError(.invalidState, message: "how it was started is not known.")
            }
            let request = try Self.restartRequest(run, facts: facts)
            let disk = await keptDisk(of: run)
            let started = try await start(
                request, desktop: false,
                kept: KeptStart(run: run, facts: facts, disk: disk, newRun: new),
                progress: { _ in })
            if started.liveRun {
                // The person resumed the chain by hand meanwhile.
                try? await parts.records.clearKept(id)
                return .done
            }
            keptNote(id, Self.continued(new))
            keptNote(new, "Continues run \(id.rawValue) after a restart.")
            if disk == nil { keptNote(new, Self.diskGone) }
            await parts.records.recordRestart(id, "Continued in run \(new.rawValue)")
            await parts.records.recordRestart(new, "Continues run \(id.rawValue) after a restart")
            return .done
        } catch {
            return await restartFailed(run, as: new, error)
        }
    }

    private static func continued(_ new: RunID) -> String {
        "Continued in run \(new.rawValue)."
    }

    /// The try to bring `run` back as `new` failed: says so, or has it tried again.
    private func restartFailed(
        _ run: Run, as new: RunID, _ error: AviaryError
    ) async -> RestartOutcome {
        let id = run.id
        // The person stopped or deleted it: there is nothing to explain.
        if personEnded.remove(id) != nil { return .done }
        // A stop of the daemon is no reason to lose the mark.
        if restartsStopped { return .done }
        if error.code == .capacity, !hasDiskSpace { return .noSpace }
        let made = try? await parts.records.storedRun(new)
        // Before the new run had a row, an `invalidState` is an answer about the old run.
        let refused = Self.isRefusal(error.code) || made == nil && error.code == .invalidState
        guard !refused, var row = try? await parts.records.storedRun(id) else {
            await giveUpKept(id, error.message)
            return .done
        }
        guard Self.isWaiting(row) else {
            // The mark moved to the new run, which is tried again, or gives up, by itself.
            if made != nil { keptNote(id, Self.continued(new)) }
            return .done
        }
        if made == nil { promisedRuns[id] = new }
        row.startedAt = nil
        await countOn(&row)
        guard row.restartCount < Self.restartLimit else {
            await giveUpKept(id, error.message)
            return .done
        }
        return .again
    }

    /// At most `restartLimit` tries in `restartWindow`. The try is counted before it is made, so
    /// one that takes the daemon down counts too.
    private func countRestart(_ run: inout Run) async throws(AviaryError) {
        let window = restartWindow(of: run)
        guard window.tries < Self.restartLimit else {
            throw AviaryError(.invalidState, message: Self.tooOften)
        }
        run.restartCount = window.tries + 1
        run.restartWindowStart = window.start
        try await parts.records.setRestarts(
            run.id, count: run.restartCount, windowStart: window.start)
    }

    static let tooOften = "restarted too often."
    static let asksNow =
        "The run before was switched away from Allow all, so this run asks for permission."

    /// The tries in the window that is open now, and its start.
    private func restartWindow(of run: Run) -> (tries: Int, start: EpochMicroseconds) {
        let now = parts.now()
        let start = run.restartWindowStart ?? now
        // A clock that was set back does not open a new window.
        let inWindow = now - start < Self.restartWindow
        return (inWindow ? run.restartCount : 0, inWindow ? min(start, now) : now)
    }

    /// The start request of a kept run, from its own row. The rest of its settings are held by
    /// `keptConfig`. Grants of a session, the SSH gate and the browser scope are not carried.
    private static func restartRequest(
        _ run: Run, facts: RunStartFacts
    ) throws(AviaryError) -> StartRunRequest {
        if facts.hasArguments {
            throw AviaryError(.invalidState, message: RunStartFacts.argumentsReason + ".")
        }
        if facts.hasRoots {
            throw AviaryError(.invalidState, message: "it had several folders.")
        }
        var request = StartRunRequest(
            agentId: run.agentId, projectRoot: facts.project, workingFolder: run.cwd,
            detached: true, resumeOf: run.id.rawValue)
        if facts.noSavedState { request.noSavedState = true }
        if let text = facts.imageTag {
            guard let tag = CustomImageTag(text) else {
                throw AviaryError(.invalidState, message: "its image is not known.")
            }
            request.imageTag = tag
        }
        for pin in KeptRunLimits.personal(run) where pin.path == ["run", "image", "version"] {
            if case .int(let version) = pin.value { request.imageVersion = Int(version) }
        }
        request.keepRunning = true
        request.restart = run.restartRule
        return request
    }

    /// The settings of the restarted run: today's files and policy, but no key more open than
    /// the old run had it. What can't be decided is refused.
    func keptConfig(
        _ request: StartRunRequest, projectFolder: String, old: Run
    ) async throws(AviaryError) -> FrozenRunConfig {
        func changed(_ keys: [String]) -> AviaryError {
            AviaryError(
                .configInvalid,
                message: "the settings changed since it started, and Aviary cannot keep the "
                    + "stricter value of \(keys.sorted().joined(separator: ", ")). Nothing of the "
                    + "run was deleted. Check the settings, then resume the run yourself: it starts "
                    + "with the settings of that moment, and keeps its own network mode unless you "
                    + "choose another for its next start.")
        }
        guard let hash = old.configHash else {
            throw AviaryError(.invalidState, message: "its settings are not known.")
        }
        // The person may have switched the network while the run lived: the stricter mode holds.
        let start = old
        var old = old
        if let last = try await parts.lastNetworkMode(old.id) {
            guard let held = KeptRunLimits.holding(last, on: old) else {
                throw changed(["run.network.mode"])
            }
            old = held
        }
        let mode = KeptRunLimits.modePin(old)
        let own = KeptRunLimits.personal(old) + (mode.map { [$0] } ?? [])
        var config = try await parts.config.resolve(
            request, projectFolder: projectFolder, pins: own)
        // Read again: what the person changed while this start was under way is in the files that
        // were just read, and noted here.
        if let now = try await parts.records.storedRun(old.id) { old.stats = now.stats }
        if config.configHash != hash || old.networkMode != start.networkMode {
            let first = KeptRunLimits.compare(old: old, new: config)
            guard first.undecided.isEmpty else { throw changed(first.undecided) }
            if !first.pins.isEmpty {
                config = try await parts.config.resolve(
                    request, projectFolder: projectFolder, pins: own + first.pins)
                // A policy, or a list that only grows, may not take the value.
                let second = KeptRunLimits.compare(old: old, new: config)
                guard second.holds else {
                    throw changed(
                        second.undecided + second.pins.map { $0.path.joined(separator: ".") })
                }
            }
        }
        // A policy may force Allow all; the run was switched away from it.
        guard mode == nil || !config.skipPermissions else {
            throw changed(["run.agent.skipPermissions"])
        }
        if mode != nil, KeptRunLimits.startedSkipping(old) { config.notices.append(Self.asksNow) }
        if let key = KeptRunLimits.columnProblem(old: old, new: config) { throw changed([key]) }
        guard config.keepRunning, config.restartRule != RestartRule.never.rawValue else {
            throw AviaryError(
                .configInvalid, message: "the policy no longer lets it keep running.")
        }
        // The project's `failClosed` is not in the effective configuration.
        var wasOpen = false
        if case .object(let stats)? = old.stats { wasOpen = stats["failClosed"] == .bool(false) }
        if !wasOpen { config.failClosed = true }
        return config
    }

    /// The run and, while a run never got to Running, the run before it: the newest work of
    /// such a run is still what the run before it left.
    private func diskLine(of run: Run) async -> [Run] {
        var out = [run]
        while out.count < 100, let last = out.last, last.startedAt == nil,
            let parent = RunStartFacts.continues(last) ?? last.resumeOf.flatMap(RunID.init),
            !out.contains(where: { $0.id == parent }),
            let row = try? await parts.records.storedRun(parent)
        {
            out.append(row)
        }
        return out.filter(\.vmDiskKept)
    }

    /// The disk to boot from: the oldest of the line that is still there. A disk that was taken
    /// over is no longer with the run before, so an older one left means that the VM of the later
    /// run started from the image.
    private func keptDisk(of run: Run) async -> KeptDisk? {
        for row in await diskLine(of: run).reversed() {
            if let vm = await stoppedDisk(of: row.id) {
                keptVMs[row.id] = vm
                return KeptDisk(vm: vm, run: row.id)
            }
        }
        return nil
    }

    private func stoppedDisk(of id: RunID) async -> VMID? {
        for vm in (try? await parts.records.stoppedVMs(of: id)) ?? [] {
            if await parts.vms.hasStoppedDisk(vm) { return vm }
        }
        return nil
    }

    /// The disk a resume by hand goes on from: the one `source`, the chain's newest run that was
    /// Running, or a start after it that failed, still keeps. Nil when the request asks for an
    /// image or no saved state, or when `config` gives the agent another mount or user than that
    /// disk was made for; the resume is then an ordinary one.
    func leftDisk(
        _ chain: [Run], from source: Run, request: StartRunRequest, config: FrozenRunConfig?
    ) async -> KeptDisk? {
        guard request.imageTag == nil, request.imageVersion == nil,
            request.noSavedState != true
        else { return nil }
        let left = chain.filter { run in
            run.vmDiskKept && run.state.isEnded && run.id.rawValue >= source.id.rawValue
                && config.map {
                    $0.filesystemMode == run.filesystemMode && $0.guestUser == run.guestUser
                } ?? true
        }
        for run in left.sorted(by: { $0.id.rawValue < $1.id.rawValue }) {
            if let vm = await stoppedDisk(of: run.id) { return KeptDisk(vm: vm, run: run.id) }
        }
        return nil
    }

    /// The image the disk was made of, while it is still there.
    func image(of disk: KeptDisk) async -> RunImage? {
        guard let id = (try? await parts.records.storedRun(disk.run))?.imageId else { return nil }
        return await parts.images.stored(id)
    }
}
