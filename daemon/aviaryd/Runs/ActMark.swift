import AviaryKit
import Foundation
import Synchronization

// The act at the act mark (amendment C47, ruling X8 of `context-plan.md`, stage 2). When a turn
// of the agent ends, the daemon reads the run's frozen `run.context.atAct`, `actAt` and
// compaction size and the run's `context` events. When the act mark is passed and this crossing
// was not acted on, it acts once: `compact` types the compact command of the bundled agent
// definition, `pause` puts the run on standby as Pause does, `notify` does nothing new. Every
// act is an `advisor` event (`passedActMark`, `applied` or `fellBack`), counted under the cap
// of advisor events of the run; at the cap the daemon does not act.
//
// Fail closed (review of the turn-end signal): the sink's turn end skips only requests flagged
// `side`, the agent's own word. The act needs more: the newest `context` event of the run, of any
// class, must be the main answer that ended the turn (`origin` response, `stopReason`
// `end_turn`, no `side` key, class `main`; review N3: an absent class holds back). A request of any class that came after it,
// or a turn end of a subagent, holds the act back. The mark itself counts every class.

/// `run.context.atAct` (amendment C47).
public enum ActAtMark: String, Sendable, Equatable {
    case notify
    case compact
    case pause
}

/// What the act needs of one run, read when its turn ended.
public struct ActMarkInputs: Sendable {
    public var atAct: ActAtMark
    public var settings: ContextAdviceSettings
    /// The run's `context` and `user` events, oldest first.
    public var events: [Event]

    public init(atAct: ActAtMark, settings: ContextAdviceSettings, events: [Event]) {
        self.atAct = atAct
        self.settings = settings
        self.events = events
    }
}

/// The daemon's parts the act uses.
public protocol ActMarkParts: Sendable {
    /// The run's frozen settings and events; nil when the run is unknown or cannot be read.
    func inputs(_ run: RunID) async -> ActMarkInputs?
    /// Types the compact command, never the clear command. Nil when typed, else the reason.
    func typeCompact(_ run: RunID) async -> String?
    /// The Pause at the act mark. Nil when the run went on standby, else the reason.
    func pause(_ run: RunID) async -> String?
    /// Runs `act` under the run's cap of advisor events and records its result as an `advisor`
    /// event of `passedActMark`. Nil, with `act` not run, at the cap or for a run that is gone.
    /// When `recordFellBack` is false a held-back result is not recorded and does not count.
    func recordAct(
        _ run: RunID, mark: ContextActMark, recordFellBack: Bool,
        _ act: @escaping @Sendable () async -> AdviceResult
    ) async -> AdviceResult?
}

/// The act at the act mark, once per crossing for each run.
public final class ActMark: Sendable {
    /// What one turn end led to. For tests and the log.
    public enum Outcome: Sendable, Equatable {
        /// Nothing to do: `notify`, the mark not passed, not the main turn end, acted already,
        /// or a held-back act of a crossing that was recorded held back before (review N6).
        case none
        /// The daemon acted.
        case applied
        /// The daemon held back and recorded it.
        case fellBack
        /// The run holds its cap of advisor events: the daemon did not act.
        case atCap
    }

    private struct RunState {
        /// The id of the newest turn-end event handled. A turn end is handled once.
        var handledTurnEnd: Int64?
        /// The crossings acted on, or being acted on, by their first event id.
        var crossings: Set<Int64> = []
        /// Review N6: the crossings whose act was held back and recorded once already.
        var heldBack: Set<Int64> = []
    }

    private let parts: any ActMarkParts
    private let state = Mutex<[RunID: RunState]>([:])

    public init(parts: any ActMarkParts) {
        self.parts = parts
    }

    /// A turn of `run` ended (the sink's signal, after the batch is written). `turn` is the
    /// turn number the event names, when it names one.
    @discardableResult
    public func turnEnded(run: RunID, turn: Int?) async -> Outcome {
        guard let inputs = await parts.inputs(run), inputs.atAct != .notify else { return .none }
        guard let end = Self.mainTurnEnd(inputs.events, turn: turn) else { return .none }
        guard let mark = ContextAdvice.actMark(events: inputs.events, settings: inputs.settings)
        else { return .none }
        // The check and the claim in one hold of the lock: of calls at the same time for the
        // same turn end or the same crossing, only one acts.
        let claim = state.withLock { all -> (claimed: Bool, heldBefore: Bool) in
            var runState = all[run] ?? RunState()
            defer { all[run] = runState }
            if let handled = runState.handledTurnEnd, handled >= end { return (false, false) }
            runState.handledTurnEnd = end
            guard !runState.crossings.contains(mark.crossingStart) else { return (false, false) }
            runState.crossings.insert(mark.crossingStart)
            return (true, runState.heldBack.contains(mark.crossingStart))
        }
        guard claim.claimed else { return .none }
        let parts = parts
        let atAct = inputs.atAct
        // Review N6: a crossing's first held-back act is recorded; later ones are tried again
        // but not recorded, so they do not use up the run's cap of advisor events.
        let result = await parts.recordAct(run, mark: mark, recordFellBack: !claim.heldBefore) {
            () async -> AdviceResult in
            switch atAct {
            case .compact: await parts.typeCompact(run) == nil ? .applied : .fellBack
            case .pause: await parts.pause(run) == nil ? .applied : .fellBack
            case .notify: .fellBack
            }
        }
        if result != .applied {
            // A held-back act may be tried at the next turn end of the same crossing.
            state.withLock { all in
                all[run]?.crossings.remove(mark.crossingStart)
                if result == .fellBack { all[run]?.heldBack.insert(mark.crossingStart) }
            }
        }
        switch result {
        case .applied?: return .applied
        case .fellBack?: return claim.heldBefore ? .none : .fellBack
        case nil: return .atCap
        default: return .none
        }
    }

    /// Forgets a run that ended.
    public func forget(_ run: RunID) {
        _ = state.withLock { $0.removeValue(forKey: run) }
    }

    /// How many runs have act state kept. For tests (review F4).
    public var trackedRunCount: Int { state.withLock { $0.count } }

    /// The id of the newest `context` event when it is the main answer that ended the turn;
    /// nil when the newest `context` event, of any class, is anything else.
    public static func mainTurnEnd(_ events: [Event], turn: Int?) -> Int64? {
        guard let newest = events.filter({ $0.kind == .context }).max(by: { $0.id < $1.id }),
            case .object(let attrs)? = newest.attrs,
            attrs[TraceKeys.origin] == .string("response"),
            attrs[TraceKeys.stopReason] == .string("end_turn"),
            attrs[TraceKeys.side] == nil,
            // Review N3: only an answer labelled `main` (fail closed). The gateway leaves the
            // class out when the header is missing or not exactly one known value, and an
            // unlabelled answer may be a subagent's.
            attrs[TraceKeys.requestClass] == .string(RequestClass.main.rawValue)
        else { return nil }
        if let turn, case .int(let named)? = attrs["turn"], named != Int64(turn) { return nil }
        return Int64(newest.id)
    }
}

/// What the act needs of the runs: typing and the pause at the act mark. `RunCoordinator`
/// conforms; a test passes its own.
public protocol ActMarkRunControl: Sendable {
    func typeContextCommand(
        _ id: RunID, _ command: ContextCommand
    ) async throws(AviaryError) -> TypeContextCommandReply
    func pauseAtActMark(_ id: RunID) async throws(AviaryError)
}

extension RunCoordinator: ActMarkRunControl {}
