import Foundation

// Protocol 19 (amendment C45, plan `context-plan.md` section 10 E and F): a client reports a
// step of a suggestion, and the person exports the records.

/// `reportAdviceStep(ReportAdviceStepRequest) -> ReportAdviceStepReply`. Every field is a
/// closed list, so an unknown value does not decode and is refused. A client may send only
/// `shown`, `accepted` and `dismissed`.
public struct ReportAdviceStepRequest: Codable, Sendable, Equatable {
    public var runId: String
    public var suggestionId: SuggestionID
    public var domain: AdviceDomain
    public var result: AdviceResult

    public init(
        runId: String, suggestionId: SuggestionID, domain: AdviceDomain, result: AdviceResult
    ) {
        self.runId = runId
        self.suggestionId = suggestionId
        self.domain = domain
        self.result = result
    }
}

/// The reply of `reportAdviceStep`.
public struct ReportAdviceStepReply: Codable, Sendable, Equatable {
    /// False when the step was a repeat `shown` that was accepted and ignored.
    public var recorded: Bool

    public init(recorded: Bool) {
        self.recorded = recorded
    }
}

/// `adviceRecords(AdviceRecordsRequest) -> AdviceRecordsReply`: the records as JSON lines, for
/// an export the person starts. The daemon writes no file for it; the client saves the text.
public struct AdviceRecordsRequest: Codable, Sendable, Equatable {
    /// One run, or nil for every run that has records.
    public var runId: String?

    public init(runId: String? = nil) {
        self.runId = runId
    }
}

/// The reply of `adviceRecords`.
public struct AdviceRecordsReply: Codable, Sendable, Equatable {
    /// One `AdviceRecord` as JSON per line, each line ended by a newline; empty for none.
    public var jsonLines: String

    public init(jsonLines: String) {
        self.jsonLines = jsonLines
    }
}

// Protocol 23 (rulings A5 and B5 of `context-stage4-plan.md`): the order of a run's
// suggestions, and the undo of an applied one.

/// `rankAdvice(RankAdviceRequest) -> RankAdviceReply`. The client names only the run; the
/// daemon runs the rules itself.
public struct RankAdviceRequest: Codable, Sendable, Equatable {
    public var runId: String

    public init(runId: String) {
        self.runId = runId
    }
}

/// The reply of `rankAdvice`: the ids the rules give for the run now, in the order to show
/// them. It always holds exactly the rules' ids; a client orders only what its own rules gave.
public struct RankAdviceReply: Codable, Sendable, Equatable {
    public var order: [SuggestionID]
    /// `rules` when the run does not ask for the local model or there is nothing to rank;
    /// `local-model` when the run asks for it.
    public var provider: AdviceProvider
    /// True when the run asks for the local model and the order is the rules' own because
    /// the model's answer was not used.
    public var fellBack: Bool

    public init(order: [SuggestionID], provider: AdviceProvider, fellBack: Bool) {
        self.order = order
        self.provider = provider
        self.fellBack = fellBack
    }
}

/// `undoAdvice(UndoAdviceRequest) -> UndoAdviceReply`: undoes an applied suggestion of a run.
public struct UndoAdviceRequest: Codable, Sendable, Equatable {
    public var runId: String
    public var suggestionId: SuggestionID
    public var domain: AdviceDomain

    public init(runId: String, suggestionId: SuggestionID, domain: AdviceDomain) {
        self.runId = runId
        self.suggestionId = suggestionId
        self.domain = domain
    }
}

/// The reply of `undoAdvice`.
public struct UndoAdviceReply: Codable, Sendable, Equatable {
    public var undone: Bool

    public init(undone: Bool) {
        self.undone = undone
    }
}

/// What the button of a recorded suggestion does.
public enum AdviceRecordAction: String, Sendable, Codable, CaseIterable {
    case setContextSize, compactNow
    /// The model picked at start for a run with model `auto` (domain `model`, amendment C69).
    /// Protocol 32.
    case setModel
}

/// The run's outcome, added once the run has ended.
public struct AdviceOutcome: Sendable, Codable, Equatable {
    /// The keys an encoded outcome may hold.
    public static let allowedKeys: Set<String> = ["endState", "peakContextTokens", "compactions"]

    public var endState: RunState
    public var peakContextTokens: Int64?
    public var compactions: Int

    public init(endState: RunState, peakContextTokens: Int64?, compactions: Int) {
        self.endState = endState
        self.peakContextTokens = peakContextTokens
        self.compactions = compactions
    }
}

/// The record of one suggestion of one run (plan section 10 F): the signals as names and
/// numbers, the candidate, the provider, the person's choice and the run's outcome. Nothing
/// else: no task text, no answer text, no path.
public struct AdviceRecord: Sendable, Codable, Equatable {
    /// The keys an encoded record may hold.
    public static let allowedKeys: Set<String> = [
        "runId", "suggestionId", "domain", "provider", "signals", "action", "candidate",
        "choice", "shownAt", "choiceAt", "outcome", "candidateModel",
    ]
    /// The keys an encoded signal may hold.
    public static let allowedSignalKeys: Set<String> = ["name", "value"]

    public var runId: String
    public var suggestionId: SuggestionID
    public var domain: AdviceDomain
    public var provider: AdviceProvider
    public var signals: [AdviceSignal]
    public var action: AdviceRecordAction?
    /// The number of tokens of `setContextSize`.
    public var candidate: Int?
    /// The model name of `setModel` (domain `model`), one of the definition's models. Never
    /// task text. Nil for the other actions and in a record of an older daemon. Protocol 32.
    public var candidateModel: String?
    /// `accepted` or `dismissed`, or nil while the person has not chosen.
    public var choice: AdviceResult?
    public var shownAt: EpochMicroseconds
    public var choiceAt: EpochMicroseconds?
    public var outcome: AdviceOutcome?

    public init(
        runId: String, suggestionId: SuggestionID, domain: AdviceDomain,
        provider: AdviceProvider = .rules, signals: [AdviceSignal],
        action: AdviceRecordAction? = nil, candidate: Int? = nil, choice: AdviceResult? = nil,
        shownAt: EpochMicroseconds, choiceAt: EpochMicroseconds? = nil,
        outcome: AdviceOutcome? = nil, candidateModel: String? = nil
    ) {
        self.candidateModel = candidateModel
        self.runId = runId
        self.suggestionId = suggestionId
        self.domain = domain
        self.provider = provider
        self.signals = signals
        self.action = action
        self.candidate = candidate
        self.choice = choice
        self.shownAt = shownAt
        self.choiceAt = choiceAt
        self.outcome = outcome
    }

    /// The record of `suggestion` as the rules gave it.
    public init(runId: String, suggestion: ContextSuggestion, shownAt: EpochMicroseconds) {
        var action: AdviceRecordAction?
        var candidate: Int?
        switch suggestion.action {
        case .setContextSize(let size)?:
            action = .setContextSize
            candidate = size
        case .compactNow?: action = .compactNow
        case nil: break
        }
        self.init(
            runId: runId, suggestionId: suggestion.id, domain: suggestion.id.domain,
            signals: suggestion.signals, action: action, candidate: candidate, shownAt: shownAt)
    }
}
