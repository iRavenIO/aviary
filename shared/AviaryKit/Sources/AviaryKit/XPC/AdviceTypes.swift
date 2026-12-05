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

/// What the button of a recorded suggestion does.
public enum AdviceRecordAction: String, Sendable, Codable, CaseIterable {
    case setContextSize, compactNow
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
        "choice", "shownAt", "choiceAt", "outcome",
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
        outcome: AdviceOutcome? = nil
    ) {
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
