import AviaryKit
import Synchronization

/// The turn gate of an apply during a run (amendment C68, changing ruling C21).
///
/// A live change set may be applied only while the agent is idle at the end of a turn, and the
/// next turn must not start while the apply writes. The gate follows the agent's turns from the
/// proxy's records, in the order they come (`turnBegan`, `turnEnded`), and learns the number of
/// the turn that ended from the sink's turn-end call (`turnNumbered`).
///
/// - `claim` refuses while a turn runs, for a turn that is not the newest one that ended, for a
///   run the gate has not heard end a turn (after a daemon restart, say), and while another
///   apply of the run holds the gate: never two writers.
/// - While an apply holds the gate, the run's terminal input waits (`admitInput`) and the
///   daemon does not type into the agent (`claimInput`). `release` lets them go; it is called on
///   every way out of an apply, also a failed or cancelled one.
/// - Input that submits a line, and the daemon's typing, mark the run working in the same step
///   as the check, before the proxy sees the request that begins the turn. A line that starts
///   no turn keeps Apply off until the next turn ends (fail closed).
///
/// Not covered: a turn the agent begins by itself, with no input, during an apply. The gateway
/// is not held, so the gate only records it. Every file the apply writes is checked against the
/// hash the person reviewed, before and after the write, so a write of the agent during the
/// apply makes the apply roll back; it never lands in the project unseen.
public final class LiveApplyGate: Sendable {
    struct RunState {
        /// True from a request of the main thread to the answer that ends the turn. A run the
        /// gate has not heard end a turn counts as working (fail closed).
        var working = true
        /// The number of the turn that ended last, when its event named one. Cleared when the
        /// next turn begins.
        var endedTurn: Int?
        var applying = false
        var waiters: [@Sendable () -> Void] = []
        /// Counts every change of `working` by a turn or by input, so an undo of the daemon's
        /// typing (`undoInput`) applies only when nothing happened since its claim.
        var epoch = 0
    }

    /// The state of a run before the daemon's typing marked it working (amendment C66, tier
    /// 2): `undoInput` puts it back when the typing started no turn.
    public struct InputClaim: Sendable, Equatable {
        let working: Bool
        let endedTurn: Int?
        let epoch: Int
    }

    /// The outcome of `claimTypedInput`.
    public enum InputClaimOutcome: Sendable, Equatable {
        /// An apply holds the gate: nothing changed.
        case refused
        /// The run counts as working from now; the claim undoes it, nil for a run the gate
        /// does not know.
        case claimed(InputClaim?)
    }

    private let state = Mutex<[RunID: RunState]>([:])

    public init() {}

    // MARK: Turns

    /// A request of the agent's main thread: a turn runs. Returns at once.
    public func turnBegan(run: RunID) {
        state.withLock { all in
            var s = all[run] ?? RunState()
            s.working = true
            s.endedTurn = nil
            s.epoch += 1
            all[run] = s
        }
    }

    /// The answer that ended the turn, in the order of the proxy's records. Returns at once. A
    /// run the gate does not know (one it forgot) is not made known again.
    public func turnEnded(run: RunID) {
        state.withLock { all in
            guard var s = all[run] else { return }
            s.working = false
            s.epoch += 1
            all[run] = s
        }
    }

    /// The sink's turn end, after its batch is written: the number of the turn that ended. A
    /// number that comes after the next turn began is dropped, so it never marks a running turn
    /// as ended.
    public func turnNumbered(run: RunID, turn: Int?) {
        state.withLock { all in
            guard var s = all[run], !s.working else { return }
            s.endedTurn = turn
            all[run] = s
        }
    }

    /// Forgets a run that ended. Input that waits goes on.
    public func forget(run: RunID) {
        let waiters = state.withLock { all in all.removeValue(forKey: run)?.waiters ?? [] }
        for waiter in waiters { waiter() }
    }

    // MARK: Applies

    /// True when the agent of `run` is idle at the end of turn `turn`.
    public func isIdle(run: RunID, turn: Int?) -> Bool {
        state.withLock { all in
            guard let s = all[run], !s.working, let ended = s.endedTurn, let turn else {
                return false
            }
            return ended == turn
        }
    }

    /// True while an apply of `run` holds the gate.
    public func isApplying(run: RunID) -> Bool {
        state.withLock { $0[run]?.applying ?? false }
    }

    /// Takes the gate for an apply of the live set of turn `turn`, or throws why not.
    public func claim(run: RunID, turn: Int?) throws(AviaryError) {
        let refusal = state.withLock { all -> AviaryError? in
            guard var s = all[run], !s.working, let ended = s.endedTurn else {
                return Self.workingRefusal()
            }
            guard let turn, turn == ended else { return Self.staleRefusal() }
            guard !s.applying else { return Self.busyRefusal() }
            s.applying = true
            all[run] = s
            return nil
        }
        if let refusal { throw refusal }
    }

    /// Takes the gate for a Finish of an interrupted apply of the live set: the agent must be
    /// idle at the end of some turn, and no other apply may hold the gate.
    public func claimIdle(run: RunID) throws(AviaryError) {
        let refusal = state.withLock { all -> AviaryError? in
            guard var s = all[run], !s.working else { return Self.workingRefusal() }
            guard !s.applying else { return Self.busyRefusal() }
            s.applying = true
            all[run] = s
            return nil
        }
        if let refusal { throw refusal }
    }

    /// Ends the hold of an apply. Input that waited goes on.
    public func release(run: RunID) {
        let waiters = state.withLock { all -> [@Sendable () -> Void] in
            guard var s = all[run] else { return [] }
            s.applying = false
            let waiting = s.waiters
            s.waiters = []
            all[run] = s
            return waiting
        }
        for waiter in waiters { waiter() }
    }

    /// Returns when no apply of `run` holds the gate: at once when none does.
    public func waitForTurnStart(run: RunID) async {
        await admitInput(run: run, submitting: false)
    }

    /// Returns when input to the agent of `run` may go on: when no apply holds the gate. Input
    /// that submits a line may start a turn, so it marks the run working in the same step as
    /// the check: an apply that claims after it is refused, and one that claimed before it is
    /// waited for. The proxy's request that begins the turn may come much later.
    public func admitInput(run: RunID, submitting: Bool) async {
        while true {
            let go = await withCheckedContinuation { (waiter: CheckedContinuation<Bool, Never>) in
                let admitted = state.withLock { all -> Bool in
                    guard var s = all[run] else { return true }
                    if s.applying {
                        s.waiters.append { waiter.resume(returning: false) }
                        all[run] = s
                        return false
                    }
                    if submitting {
                        s.working = true
                        s.endedTurn = nil
                        s.epoch += 1
                        all[run] = s
                    }
                    return true
                }
                if admitted { waiter.resume(returning: true) }
            }
            if go { return }
        }
    }

    /// The number of inputs that wait for an apply of `run`. For tests.
    public func waitingCount(run: RunID) -> Int {
        state.withLock { $0[run]?.waiters.count ?? 0 }
    }

    static func workingRefusal() -> AviaryError {
        AviaryError(
            .invalidState, message: "The agent is working. Apply is possible when this turn ends.")
    }

    static func busyRefusal() -> AviaryError {
        AviaryError(
            .invalidState,
            message: "Another apply of this run is in progress. Try again when it ends.")
    }

    /// Input that submits a line, or the daemon's own typing, while no apply holds the gate:
    /// the run counts as working from now. Returns false, and changes nothing, while an apply
    /// holds the gate.
    public func claimInput(run: RunID) -> Bool {
        claimTypedInput(run: run) != .refused
    }

    /// As `claimInput`, and returns what `undoInput` needs to put the run back.
    public func claimTypedInput(run: RunID) -> InputClaimOutcome {
        state.withLock { all in
            guard var s = all[run] else { return .claimed(nil) }
            if s.applying { return .refused }
            let claim = InputClaim(working: s.working, endedTurn: s.endedTurn, epoch: s.epoch + 1)
            s.working = true
            s.endedTurn = nil
            s.epoch += 1
            all[run] = s
            return .claimed(claim)
        }
    }

    /// Amendment C66, tier 2 (review point 4): the daemon's typing started no turn (shift+tab,
    /// `/clear`, a failed send), so the run goes back to its state before `claim`: idle at the
    /// end of the same turn when it was. Nothing changes when a turn, an input or another
    /// typing came since the claim.
    public func undoInput(run: RunID, _ claim: InputClaim) {
        state.withLock { all in
            guard var s = all[run], s.epoch == claim.epoch, s.working, s.endedTurn == nil else {
                return
            }
            s.working = claim.working
            s.endedTurn = claim.endedTurn
            s.epoch += 1
            all[run] = s
        }
    }

    static func staleRefusal() -> AviaryError {
        AviaryError(
            .invalidState,
            message: "These changes are from an earlier turn. Open the newest changes and apply "
                + "again.")
    }
}
