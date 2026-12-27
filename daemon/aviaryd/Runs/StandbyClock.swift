import AviaryChanges
import AviaryGateway
import AviaryKit
import AviaryTelemetry
import Foundation
import Synchronization

// Standby. A Running run whose terminal has seen no input and no output for
// `idleLimit`, with no model exchange open and no checkpoint or live change set being taken,
// has its VM paused with the reason `standby`. Any frame to the guest, an attach and a Stop
// resume it first. Pause frees CPU, not memory.
//
// The daemon cannot see an exchange that is open: the gateway sends its records (connection,
// exchange, capture, event) to the daemon when they end or as they stream, never when a request
// starts. So every gateway record of the run's VM counts as activity, as terminal output does,
// and `Block.exchange` is there for a source that can tell an open exchange.
//
// Standby must never cut a model request. So the agent's turn blocks the
// clock: it begins with a line the person submits in a terminal or with a model request of the
// main thread (the proxy's request events), and ends only with the answer that ends the turn
// (`end_turn`, the signal that drives the live change set). A turn whose end is never seen
// (an interrupt, a failed request) stays open for the clock: the daemon cannot tell it from a
// long quiet request or tool, and a run frozen in its work has nothing to wake it. Only a
// Pause by hand may end such a turn, once no model request began for `tentativeLimit`.

/// One run's standby clock. It counts on an injectable clock and calls `fire` once when the run
/// has been idle for `limit`. After it fired it stays quiet until `woke()`.
public final class StandbyClock: Sendable {
    /// How long a run must be idle before it goes on standby.
    public static let idleLimit: Duration = .seconds(60)

    /// What keeps a run awake while it lasts.
    public enum Block: String, Sendable, Hashable {
        /// A model exchange is open.
        case exchange
        /// A checkpoint is being taken.
        case checkpoint
        /// A live change set is being made.
        case changeSet
        /// A shell terminal is open. A Pause by hand still puts the run on standby.
        case shell
        /// A connection to the SSH gate is open.
        case ssh
    }

    private struct State {
        var lastActivity: Duration
        var blocks: [Block: Int] = [:]
        /// The run is ending (Stop, exit, failure, delete): the clock never fires again.
        var ending = false
        /// True from the moment standby begins until the VM runs again.
        var standing = false
        /// The run is marked to keep running: the clock never fires.
        var held = false
        var fired = 0
        var task: Task<Void, Never>?
        /// The agent's turn.
        var turn = Turn.closed
        /// A terminal sent input to the agent that a later Enter has
        /// not yet submitted. The agent's input box stays live during a turn, so text typed then
        /// is still in the box after the turn ends: a turn end does not clear it. Only input
        /// whose last byte submits a line clears it. An escape or Ctrl-U that empties the box
        /// keeps it set until the next Enter (fail closed).
        var unsubmittedInput = false
        /// The open tentative turn is the daemon's own typing. A line, a request, a
        /// turn end or the turn's expiry clears it.
        var typingClaimOpen = false
        /// The turns that ended (tier 2: a live set's wait ends at the next).
        var turnsEnded = 0

        /// A tentative turn older than `tentativeLimit` closes. Its end counts as activity, so
        /// the idle time starts then. A firm turn never closes here.
        mutating func expireTurn(now: Duration, tentativeLimit: Duration) {
            guard case .tentative(let since) = turn, now - since >= tentativeLimit else { return }
            turn = .closed
            typingClaimOpen = false
            lastActivity = max(lastActivity, since + tentativeLimit)
        }

        /// True while a Pause by hand must wait: a tentative turn, or a firm turn whose
        /// last model request began less than `tentativeLimit` ago. Call after `expireTurn`.
        func turnIsBusy(now: Duration, tentativeLimit: Duration) -> Bool {
            switch turn {
            case .closed: false
            case .tentative: true
            case .firm(let lastRequest): now - lastRequest < tentativeLimit
            }
        }
    }

    /// The agent's turn. A submitted line opens it tentatively: the line may never reach the
    /// model (a shell command, an empty line). A request of the agent's proxy makes it firm
    /// until `end_turn`. A firm turn remembers when its last model request began.
    private enum Turn {
        case closed
        case tentative(since: Duration)
        case firm(lastRequest: Duration)
    }

    /// How long a turn opened by a line waits for the agent's first request before it closes,
    /// and how long after a firm turn's last model request a Pause by hand is refused.
    public static let tentativeLimit: Duration = .seconds(300)

    private enum Step {
        case end
        case wait(Duration)
        case fire
    }

    private let clock: any TelemetryClock
    private let limit: Duration
    private let tentativeLimit: Duration
    private let fire: @Sendable () async -> Void
    private let wake: (@Sendable () async -> Void)?
    private let state: Mutex<State>

    /// - Parameters:
    ///   - clock: the clock idle time is counted on. The daemon's stands still while the Mac
    ///     sleeps, so a Mac's sleep is not idle time.
    ///   - limit: `idleLimit`; a test passes its own.
    ///   - fire: called once, on the clock's task, when the run goes on standby.
    ///   - wake: called on a task of its own when a turn begins while the run is on standby, or
    ///     going on it: a request sent just before the VM froze must not wait for a frame.
    public init(
        clock: any TelemetryClock, limit: Duration = StandbyClock.idleLimit,
        tentativeLimit: Duration = StandbyClock.tentativeLimit,
        wake: (@Sendable () async -> Void)? = nil,
        fire: @escaping @Sendable () async -> Void
    ) {
        self.clock = clock
        self.limit = limit
        self.tentativeLimit = tentativeLimit
        self.fire = fire
        self.wake = wake
        state = Mutex(State(lastActivity: clock.now()))
    }

    deinit {
        state.withLock { $0.task }?.cancel()
    }

    /// Starts counting from now. A second call does nothing.
    public func start() {
        state.withLock { state in
            guard state.task == nil, !state.ending else { return }
            state.lastActivity = clock.now()
            state.task = Task { [weak self] in await self?.run() }
        }
    }

    /// Ends the clock for good: it never fires again.
    public func end() {
        let task = state.withLock { state -> Task<Void, Never>? in
            state.ending = true
            defer { state.task = nil }
            return state.task
        }
        task?.cancel()
    }

    /// Input, output or network traffic: the idle time starts again.
    public func activity() {
        let now = clock.now()
        state.withLock { $0.lastActivity = now }
    }

    /// `block` begins. Calls nest; the clock waits until each one has ended.
    public func begin(_ block: Block) {
        state.withLock { $0.blocks[block, default: 0] += 1 }
    }

    /// `block` ended. It counts as activity, so the idle time starts again.
    public func end(_ block: Block) {
        let now = clock.now()
        state.withLock { state in
            guard let count = state.blocks[block] else { return }
            if count <= 1 { state.blocks[block] = nil } else { state.blocks[block] = count - 1 }
            state.lastActivity = now
        }
    }

    /// Holds the clock while the run is marked to keep running: it never fires,
    /// and a Pause by hand still works. When the hold ends the idle time starts again.
    public func hold(_ on: Bool) {
        let now = clock.now()
        state.withLock { state in
            guard state.held != on else { return }
            state.held = on
            if !on { state.lastActivity = now }
        }
    }

    /// True while `hold` keeps the clock from firing.
    public var isHeld: Bool { state.withLock { $0.held } }

    /// The person submitted a line: the agent's turn may begin. The turn is tentative: it
    /// closes after `tentativeLimit` unless a request of the agent makes it firm first.
    public func lineSubmitted() {
        let now = clock.now()
        state.withLock { state in
            state.lastActivity = now
            if case .firm = state.turn { return }
            state.turn = .tentative(since: now)
            state.typingClaimOpen = false
        }
    }

    /// The agent's turn began: the clock does not fire until it ends. A second call
    /// only notes the time of the request. On standby, `wake` is called.
    public func turnBegan() {
        let now = clock.now()
        let standing = state.withLock { state -> Bool in
            state.turn = .firm(lastRequest: now)
            state.lastActivity = now
            state.typingClaimOpen = false
            return state.standing && !state.ending
        }
        if standing, let wake { Task { await wake() } }
    }

    /// The agent's turn ended: the idle time starts now. Unsubmitted input stays.
    public func turnEnded() {
        let now = clock.now()
        state.withLock { state in
            state.turn = .closed
            state.lastActivity = now
            state.typingClaimOpen = false
            state.turnsEnded += 1
        }
    }

    /// The number of turns that ended since the clock began.
    public var turnsEnded: Int { state.withLock { $0.turnsEnded } }

    /// A terminal client sent input to the agent's terminal.
    /// `submitted` is true only when the input ends with a line submission; any other input
    /// leaves text in the agent's input box, so the daemon must not type after it.
    public func inputArrived(submitted: Bool) {
        state.withLock { $0.unsubmittedInput = !submitted }
    }

    /// True when a terminal sent input that no Enter has submitted yet.
    public var hasUnsubmittedInput: Bool { state.withLock { $0.unsubmittedInput } }

    /// The daemon may type its context command now. In one hold of the clock's
    /// lock it checks that the clock has not ended (a Stop or the run's end), the run is not
    /// on standby, no turn is open (a busy turn is an open one) and no input waits unsubmitted
    /// in the agent's input box. When all hold, the typing counts at once as the start of work, as a
    /// submitted line does: the turn opens tentatively, so a second typing, a Pause and the
    /// idle clock all see it. Returns nil when the daemon may type, else the plain reason.
    /// It does not set the input flag: that is for the person's input only.
    public func claimTyping() -> String? {
        let now = clock.now()
        return state.withLock { state -> String? in
            state.expireTurn(now: now, tentativeLimit: tentativeLimit)
            if state.ending { return ClaimRefusal.ending }
            if state.standing { return ClaimRefusal.standby }
            if case .closed = state.turn {} else { return ClaimRefusal.turnOpen }
            if state.unsubmittedInput { return ClaimRefusal.input }
            state.turn = .tentative(since: now)
            state.lastActivity = now
            state.typingClaimOpen = true
            return nil
        }
    }

    /// The daemon's typing sent no model request (the send failed, or the command
    /// was `/clear`). When the open turn is still the tentative one that typing opened, it
    /// closes now, so Pause and a later typing are not refused for `tentativeLimit`. A line,
    /// a request or a turn end since the claim leaves the turn as it is.
    /// Returns true when it closed the turn of the typing.
    @discardableResult
    public func releaseTyping() -> Bool {
        let now = clock.now()
        return state.withLock { state in
            guard state.typingClaimOpen, case .tentative = state.turn else { return false }
            state.turn = .closed
            state.typingClaimOpen = false
            state.lastActivity = now
            return true
        }
    }

    /// The reasons `claimTyping` gives.
    public enum ClaimRefusal {
        public static let ending = "The run is ending."
        public static let standby = "The run is on standby."
        public static let turnOpen = "The agent's turn has not ended."
        public static let input = "Somebody typed into the agent's terminal and did not send it."
    }

    /// True from a turn's beginning until its end, or until a tentative turn closes. The clock
    /// does not fire while it is true. Reading it closes a tentative turn that is too old.
    public var isTurnOpen: Bool {
        let now = clock.now()
        return state.withLock { state in
            state.expireTurn(now: now, tentativeLimit: tentativeLimit)
            if case .closed = state.turn { return false }
            return true
        }
    }

    /// True while a Pause by hand is refused: the turn is open and a model request began
    /// less than `tentativeLimit` ago, or a line was just submitted.
    public var isTurnBusy: Bool {
        let now = clock.now()
        return state.withLock { state in
            state.expireTurn(now: now, tentativeLimit: tentativeLimit)
            return state.turnIsBusy(now: now, tentativeLimit: tentativeLimit)
        }
    }

    /// Marks the run as on standby without waiting, for a Pause by hand. False when the
    /// clock has ended, the run is on standby already or the agent's turn is busy. A firm turn
    /// with no model request for `tentativeLimit` ends here: the person decided.
    public func markStanding() -> Bool {
        let now = clock.now()
        return state.withLock { state in
            state.expireTurn(now: now, tentativeLimit: tentativeLimit)
            guard !state.turnIsBusy(now: now, tentativeLimit: tentativeLimit) else { return false }
            guard !state.ending, !state.standing else { return false }
            state.turn = .closed
            state.standing = true
            return true
        }
    }

    /// The VM runs again, or standby did not happen: the clock counts from now.
    public func woke() {
        let now = clock.now()
        state.withLock { state in
            state.standing = false
            state.lastActivity = now
        }
    }

    /// True from the moment standby begins until `woke()`.
    public var isStanding: Bool { state.withLock { $0.standing } }

    /// True once `end()` was called.
    public var hasEnded: Bool { state.withLock { $0.ending } }

    /// How many times the clock fired. For tests.
    public var fireCount: Int { state.withLock { $0.fired } }

    private func run() async {
        while true {
            let step = next()
            switch step {
            case .end:
                return
            case .fire:
                await fire()
            case .wait(let wait):
                do {
                    try await clock.sleep(for: wait)
                } catch {
                    return
                }
            }
        }
    }

    private func next() -> Step {
        let now = clock.now()
        return state.withLock { state -> Step in
            if state.ending || Task.isCancelled { return .end }
            state.expireTurn(now: now, tentativeLimit: tentativeLimit)
            if case .tentative(let since) = state.turn {
                return .wait(min(limit, since + tentativeLimit - now))
            }
            // A firm turn, standing, held or blocked: look again after a full limit. The end of a
            // turn, the end of a block and a wake count as activity, so the run never goes on
            // standby early.
            if case .firm = state.turn { return .wait(limit) }
            if state.standing || state.held || !state.blocks.isEmpty { return .wait(limit) }
            let idle = now - state.lastActivity
            guard idle >= limit else { return .wait(limit - idle) }
            state.standing = true
            state.fired += 1
            return .fire
        }
    }
}

/// The standby clocks of the running runs, by run and by VM, so the gateway's records and the
/// live change sets reach the right clock. Every call returns at once.
public final class StandbyClocks: Sendable {
    private struct State {
        var byRun: [RunID: StandbyClock] = [:]
        var byVM: [VMID: StandbyClock] = [:]
        var vmOfRun: [RunID: VMID] = [:]
        var runOfVM: [VMID: RunID] = [:]
    }

    private let state = Mutex(State())
    /// The turn gate of applies during a run. It hears the agent's turns in the
    /// order the proxy's records come, and the run's terminal input waits on it.
    private let gate = Mutex<LiveApplyGate?>(nil)

    public init() {}

    /// Sets the turn gate the applies of the Changes service use.
    public func setApplyGate(_ applyGate: LiveApplyGate) {
        gate.withLock { $0 = applyGate }
    }

    /// The turn gate, nil when none is set.
    public var applyGate: LiveApplyGate? { gate.withLock { $0 } }

    func register(_ clock: StandbyClock, run: RunID, vm: VMID) {
        state.withLock { state in
            state.byRun[run] = clock
            state.byVM[vm] = clock
            state.vmOfRun[run] = vm
            state.runOfVM[vm] = run
        }
    }

    func remove(run: RunID) {
        state.withLock { state in
            state.byRun[run] = nil
            if let vm = state.vmOfRun.removeValue(forKey: run) {
                state.byVM[vm] = nil
                state.runOfVM[vm] = nil
            }
        }
        applyGate?.forget(run: run)
    }

    /// A gateway record of `vm` came: network activity.
    public func networkActivity(vm: VMID) {
        state.withLock { $0.byVM[vm] }?.activity()
    }

    /// `block` begins for run `run`. Returns the clock to end it on, nil for a run with none.
    public func begin(_ block: StandbyClock.Block, run: RunID) -> StandbyClock? {
        let clock = state.withLock { $0.byRun[run] }
        clock?.begin(block)
        return clock
    }

    /// An event of `vm` began or ended the agent's turn.
    public func turnSignal(vm: VMID, _ signal: RecordSink.TurnSignal) {
        let (clock, run) = state.withLock { ($0.byVM[vm], $0.runOfVM[vm]) }
        // The gate follows the turns in the same order as the clock.
        if let run, let applyGate {
            switch signal {
            case .began: applyGate.turnBegan(run: run)
            case .ended: applyGate.turnEnded(run: run)
            }
        }
        guard let clock else { return }
        switch signal {
        case .began: clock.turnBegan()
        case .ended: clock.turnEnded()
        }
    }

    /// The terminal gate's hold for `run`: input waits while an apply of the
    /// run's live changes holds the turn gate. Nil when no gate is set.
    func applyHold(run: RunID) -> StandbyTerminalGate.ApplyHold? {
        guard let applyGate else { return nil }
        return StandbyTerminalGate.ApplyHold(
            admit: { submitting in await applyGate.admitInput(run: run, submitting: submitting) },
            claimInput: { applyGate.claimTypedInput(run: run) },
            undoInput: { applyGate.undoInput(run: run, $0) })
    }

    /// Lets the gateway's records of `sink` reach the clocks: each record is activity, and the
    /// proxy's events begin and end the agent's turn.
    public func listen(to sink: RecordSink) {
        sink.setActivity { [weak self] vm in self?.networkActivity(vm: vm) }
        sink.setTurnSignal { [weak self] vm, signal in self?.turnSignal(vm: vm, signal) }
    }

    /// The clock of run `run`, for tests.
    public func clock(run: RunID) -> StandbyClock? { state.withLock { $0.byRun[run] } }
}

/// The gate a run's terminal fan-out asks before each frame to the guest.
struct StandbyTerminalGate: TerminalStandbyGate {
    /// The hold of an apply during the run.
    struct ApplyHold: Sendable {
        /// Returns when no apply holds the run. With true (the input submits a line) the run
        /// counts as working from then on, in the same step, so no apply can start between.
        let admit: @Sendable (Bool) async -> Void
        /// The daemon types into the agent: refused while an apply holds the run, else the run
        /// counts as working from now. Returns at once.
        let claimInput: @Sendable () -> LiveApplyGate.InputClaimOutcome
        /// The daemon's typing started no turn: the run goes back to its state before the
        /// claim.
        let undoInput: @Sendable (LiveApplyGate.InputClaim) -> Void
    }

    let clock: StandbyClock
    let wake: @Sendable () async throws(AviaryError) -> Void
    var applyHold: ApplyHold?
    /// The apply gate's claim of the daemon's open typing, shared by the copies of this gate.
    private let typingClaim = TypingClaim()

    /// A box, so the copies of this gate share one claim.
    final class TypingClaim: Sendable {
        let value = Mutex<LiveApplyGate.InputClaim?>(nil)
    }

    init(
        clock: StandbyClock, wake: @escaping @Sendable () async throws(AviaryError) -> Void,
        applyHold: ApplyHold? = nil
    ) {
        self.clock = clock
        self.wake = wake
        self.applyHold = applyHold
    }

    func beforeFrame(_ frame: TerminalFrame) async throws(AviaryError) {
        // Input to the agent waits while an apply of its changes writes, so the
        // next turn does not start during the apply. A resize is not input and goes on.
        if Self.isInput(frame), let applyHold { await applyHold.admit(Self.submitsLine(frame)) }
        // Before any wait, so a typing of the daemon that comes later sees it.
        if Self.isInput(frame), Self.changesInputBox(frame) {
            clock.inputArrived(submitted: Self.endsWithSubmit(frame))
        }
        clock.activity()
        if clock.isStanding { try await wake() }
        if Self.submitsLine(frame) { clock.lineSubmitted() }
    }

    /// True for input that holds a carriage return or a line feed: the person submitted a
    /// line, so the agent's turn may begin. Keys typed before it, a terminal's own
    /// replies and focus reports hold none, so they do not keep the run awake for good.
    static func submitsLine(_ frame: TerminalFrame) -> Bool {
        guard case .data(let bytes) = frame else { return false }
        return bytes.contains(0x0D) || bytes.contains(0x0A)
    }

    /// Data whose last byte is a carriage return or a line feed.
    /// Text after the last return stays unsent in the agent's input box.
    static func endsWithSubmit(_ frame: TerminalFrame) -> Bool {
        guard case .data(let bytes) = frame, let last = bytes.last else { return false }
        return last == 0x0D || last == 0x0A
    }

    /// Whether data input can change the text in the agent's input box. Data made only of
    /// escape sequences (mouse reports of a click or a selection, focus reports, arrows, the
    /// terminal's own replies) leaves the box as it was, so it does not count as unsent text
    /// (a selection once kept refusing the live permission change).
    /// Any other byte counts, as do signals and the end of input.
    static func changesInputBox(_ frame: TerminalFrame) -> Bool {
        guard case .data(let bytes) = frame else { return true }
        var index = bytes.startIndex
        while index < bytes.endIndex {
            guard bytes[index] == 0x1B else { return true }
            index = bytes.index(after: index)
            guard index < bytes.endIndex else { return false }
            switch bytes[index] {
            case 0x5B:  // CSI: parameters and intermediates up to a final byte 0x40 to 0x7E.
                index = bytes.index(after: index)
                var parameters: [UInt8] = []
                while index < bytes.endIndex, !(0x40...0x7E).contains(bytes[index]) {
                    parameters.append(bytes[index])
                    index = bytes.index(after: index)
                }
                // Bracketed paste carries text: ESC [ 200 ~ opens it.
                if index < bytes.endIndex, bytes[index] == 0x7E, parameters == Array("200".utf8) {
                    return true
                }
            case 0x4F:  // SS3: one more byte (arrows and function keys in application mode).
                index = bytes.index(after: index)
            default:  // Option with a key types into the box.
                return true
            }
            if index < bytes.endIndex { index = bytes.index(after: index) }
        }
        return false
    }

    /// A frame that carries input to the agent: any data byte, a signal or the
    /// end of input. A resize carries none.
    static func isInput(_ frame: TerminalFrame) -> Bool {
        switch frame {
        case .data(let bytes): !bytes.isEmpty
        case .resize: false
        default: true
        }
    }

    func claimTyping() -> String? {
        if let refused = clock.claimTyping() { return refused }
        // The daemon does not type into the agent while an apply writes; typing
        // that goes on starts a turn, so an apply is refused from now.
        if let applyHold {
            guard case .claimed(let claim) = applyHold.claimInput() else {
                clock.releaseTyping()
                return "An apply of the agent's changes is in progress."
            }
            typingClaim.value.withLock { $0 = claim }
        }
        return nil
    }

    /// The release of the typing also undoes the apply
    /// gate's claim, so the gate is back to its earlier working state and its last ended turn.
    func releaseTyping() {
        let claim = typingClaim.value.withLock { claim in
            defer { claim = nil }
            return claim
        }
        guard clock.releaseTyping(), let claim, let applyHold else { return }
        applyHold.undoInput(claim)
    }

    func guestOutput() {
        clock.activity()
    }
}
