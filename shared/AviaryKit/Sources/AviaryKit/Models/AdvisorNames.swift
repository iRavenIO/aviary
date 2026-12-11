import Foundation

// The names an old `advisor` event holds. The advice feature is gone; these stay so a run's
// record that holds the event still reads (next version plan, A7).

/// A domain of advice (plan section 10 C).
public enum AdviceDomain: String, Sendable, Codable, CaseIterable {
    case context, memory, model
}

/// Who gave a suggestion: the rules, or the local model that ordered them (stage 4).
public enum AdviceProvider: String, Sendable, Codable, CaseIterable {
    case rules
    case localModel = "local-model"
}

/// A step of a suggestion, the `result` of an `advisor` event (amendment C45).
public enum AdviceResult: String, Sendable, Codable, CaseIterable {
    case shown, accepted, dismissed, applied, undone, fellBack

    /// The steps a client may report. The others are the daemon's own and are refused from a
    /// client.
    public static let fromClient: Set<AdviceResult> = [.shown, .accepted, .dismissed]
}

/// The closed list of suggestions, one per row of the table in `context-plan.md` section 6.
public enum SuggestionID: String, Sendable, Codable, CaseIterable {
    /// Fixed overhead above the mark for the newest requests.
    case fixedOverhead
    /// The run compacted often within a span of turns.
    case compactsOften
    /// The peak stayed under the mark over a whole run.
    case neverNearLimit
    /// Tool results fill most of the newest request.
    case toolOutputFills
    /// Little of the context is read from the cache.
    case lowCacheReuse
    /// The context passed the warn mark.
    case passedWarnMark
    /// The daemon acted at the act mark (amendment C47): it typed the compact command or put
    /// the run on standby (`applied`), or held back (`fellBack`). No rule gives it as a
    /// suggestion; it only names the daemon's own act in an `advisor` event, so a client may
    /// never report it.
    case passedActMark
    /// The daemon picked the model of a run with model `auto` at its start (amendment C69,
    /// domain `model`). No rule gives it as a suggestion; a client may never report it. The
    /// event names the model and the reason.
    case modelAtStart

    /// The domain of the suggestion: `model` for the model pick, `context` for the others.
    public var domain: AdviceDomain { self == .modelAtStart ? .model : .context }

    /// True for an id that names an act of the daemon, never a suggestion a client shows.
    /// `reportAdviceStep` refuses it.
    public var isDaemonAct: Bool { self == .passedActMark || self == .modelAtStart }
}

