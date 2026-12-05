import AviaryKit
import Foundation

/// The settings of a run that `aviary context` reads: the marks, `auto.context` and the range
/// of the context size, from one `runSettings` call.
struct RunContextSettings: Sendable, Equatable {
    var warnAt = ContextReading.defaultWarnAt
    var actAt = ContextReading.defaultActAt
    /// `auto.context`; nil when the daemon could not say. A row without a value is `off`
    /// (the default of amendment C45).
    var level: AdviceLevel?
    /// The agent's size range from the limits of the `run.context.size` row; nil when the row
    /// offers no number (an agent without the control) or is missing.
    var sizeRange: ClosedRange<Int>?

    /// The run's settings, or the defaults with an unknown level when the daemon cannot say.
    /// The marks only colour the result; a missing level hides the suggestions.
    static func read(runId: String, connection: DaemonConnection) async -> RunContextSettings {
        guard let reply = try? await connection.runSettings(RunSettingsRequest(runId: runId))
        else { return RunContextSettings() }
        return RunContextSettings(rows: reply.rows)
    }

    init() {}

    init(rows: [RunSettingRow]) {
        level = .off
        for row in rows {
            switch row.key {
            case RunSettingKey.contextWarnAt.rawValue, RunSettingKey.contextActAt.rawValue:
                guard let text = row.value, let value = Int(text), (0...100).contains(value)
                else { continue }
                if row.key == RunSettingKey.contextWarnAt.rawValue {
                    warnAt = value
                } else {
                    actAt = value
                }
            case RunSettingKey.autoContext.rawValue:
                // A word this CLI does not know is read as off, as the daemon does.
                level = row.value.flatMap(AdviceLevel.init(rawValue:)) ?? .off
            case RunSettingKey.contextSize.rawValue:
                if let low = row.limits?.minimum, let high = row.limits?.maximum, low <= high {
                    sizeRange = low...high
                }
            default:
                continue
            }
        }
    }

    /// The settings of the shared rules, built as the daemon builds them (`LiveAdvice`): the
    /// size and compaction mark of the run's first "Run started" event, marks from 1 to 99
    /// else the defaults, and whether the run has ended.
    func adviceSettings(reading: ContextReading, state: RunState?) -> ContextAdviceSettings {
        let compactAt = reading.compactAt.flatMap { mark in
            mark > 0 && mark <= Int64(Int32.max) ? Int(mark) : nil
        }
        let ended = state == .completed || state == .failed || state == .interrupted
        return ContextAdviceSettings(
            size: reading.contextSize, compactAt: compactAt,
            warnAt: (1...99).contains(warnAt) ? warnAt : ContextReading.defaultWarnAt,
            actAt: (1...99).contains(actAt) ? actAt : ContextReading.defaultActAt,
            level: level ?? .off, sizeRange: sizeRange, runEnded: ended)
    }
}

/// The suggestions part of `aviary context <run>`: plain text, JSON entries and the `shown`
/// reports (plan `docs/plans/context-plan.md`, section 6 and ruling X9; amendment C45).
struct ContextAdviceView: Sendable, Equatable {
    /// `auto.context`; nil when not known.
    var level: AdviceLevel?
    var suggestions: [ContextSuggestion]

    static let unknown = ContextAdviceView(level: nil, suggestions: [])

    /// One suggestion in the JSON form. Every key is always present.
    struct Entry: Encodable, Equatable {
        struct Signal: Encodable, Equatable {
            var name: String
            var value: Int64
        }
        var id: String
        var signals: [Signal]
        /// `setContextSize`, `compactNow` or null, as in the records (`AdviceRecordAction`).
        var action: String?
        /// The tokens of `setContextSize`; null for any other action.
        var candidate: Int?

        enum CodingKeys: String, CodingKey { case id, signals, action, candidate }

        func encode(to encoder: any Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(id, forKey: .id)
            try c.encode(signals, forKey: .signals)
            try c.encode(action, forKey: .action)
            try c.encode(candidate, forKey: .candidate)
        }
    }

    static func entry(_ suggestion: ContextSuggestion) -> Entry {
        var action: String?
        var candidate: Int?
        switch suggestion.action {
        case .setContextSize(let size)?:
            action = AdviceRecordAction.setContextSize.rawValue
            candidate = size
        case .compactNow?: action = AdviceRecordAction.compactNow.rawValue
        case nil: break
        }
        return Entry(
            id: suggestion.id.rawValue,
            signals: suggestion.signals.map {
                Entry.Signal(name: $0.name.rawValue, value: $0.value)
            },
            action: action, candidate: candidate)
    }

    // MARK: Plain text

    /// The lines after the reading. `run` is already cleaned for the terminal.
    func text(runId run: String) -> String {
        guard let level else {
            return "Suggestions: not shown, the run's auto.context could not be read."
        }
        if level == .off {
            return "Suggestions: off (auto.context is off). To see them: aviary settings set "
                + "\(run) auto.context suggest"
        }
        guard !suggestions.isEmpty else {
            return "Suggestions (auto.context is \(level.rawValue)): none."
        }
        var lines = ["Suggestions (auto.context is \(level.rawValue); nothing changes by itself):"]
        for (index, suggestion) in suggestions.enumerated() {
            let words = Self.words(suggestion, run: run)
            lines.append("  \(index + 1). " + words.title)
            lines.append("     Measured: " + words.measured)
            lines.append("     Proposed: " + words.proposed)
        }
        return lines.joined(separator: "\n")
    }

    /// The title, what was measured and what is proposed, from section 6 of the plan.
    /// `result` is the daemon's step of the record, for `passedActMark` only: `applied` or
    /// `fellBack`. The rules never give `passedActMark`, so the list of this view passes nil and
    /// the row keeps a neutral wording.
    static func words(
        _ suggestion: ContextSuggestion, run: String, result: AdviceResult? = nil
    ) -> (title: String, measured: String, proposed: String) {
        func value(_ name: AdviceSignalName) -> String {
            suggestion.signal(name).map(ContextUseCommand.number) ?? "?"
        }
        let compact =
            "compact now. Type the agent's own compact command in its terminal once its turn "
            + "has ended."
        switch suggestion.id {
        case .fixedOverhead:
            return (
                "Most of each request is fixed.",
                "the system prompt and the tool and MCP tool definitions were above "
                    + "\(value(.fixedPercent))% of each of the newest \(value(.requests)) "
                    + "requests.",
                "fewer MCP servers or tools would cut it."
            )
        case .compactsOften:
            var measured =
                "\(value(.compactions)) compactions, two of them within "
                + "\(value(.turnSpan)) turns"
            if suggestion.signal(.compactAt) != nil {
                measured += "; the compaction size is \(value(.compactAt)) tokens"
            }
            let proposed: String
            if case .setContextSize(let size)? = suggestion.action {
                proposed =
                    "a larger context size would keep more: \(ContextUseCommand.number(Int64(size))) "
                    + "tokens. To save it for the next runs: aviary settings set \(run) "
                    + "context.size \(size)"
            } else {
                proposed =
                    "a larger context size, or a model with a larger window, would keep more."
            }
            return ("This run compacts often.", measured + ".", proposed)
        case .neverNearLimit:
            return (
                "This project never comes near its limit.",
                "the peak was \(value(.peakTokens)) tokens, \(value(.peakPercent))% of the "
                    + "compaction size of \(value(.compactAt)) tokens, over the whole run.",
                "nothing to change; a note only."
            )
        case .toolOutputFills:
            return (
                "Tool output fills the context.",
                "tool results are \(value(.toolResultsPercent))% of the newest request.",
                compact + " Or cap long output."
            )
        case .lowCacheReuse:
            return (
                "Little of the context is reused between requests.",
                "\(value(.cacheReadPercent))% of the input was read from the cache over "
                    + "\(value(.requests)) requests.",
                "nothing to change; a note only. A likely cause is a start of each request "
                    + "that changes, such as tools or a system prompt."
            )
        case .passedWarnMark:
            return (
                "\(value(.usedPercent))% of the window is used.",
                "\(value(.usedTokens)) of \(value(.markTokens)) tokens; the warn mark is "
                    + "\(value(.warnAt))%.",
                compact
            )
        case .passedActMark:
            // Amendment C47: no rule gives it; it names the daemon's act in the record only.
            let title: String
            switch result {
            case .applied?: title = "Aviary acted at the act mark (\(value(.actAt))%)."
            case .fellBack?:
                title =
                    "Aviary did not act at the act mark (\(value(.actAt))%): somebody typed, or "
                    + "the turn was open."
            default: title = "The context passed the act mark."
            }
            return (
                title,
                "the act mark is \(value(.actAt))%.",
                "Aviary acts as run.context.atAct says."
            )
        }
    }

    // MARK: Reports

    /// Tells the daemon that each printed suggestion was shown, once each. A report that fails
    /// leaves the exit status as it is; one note on standard error says how many failed.
    func reportShown(runId: String, connection: DaemonConnection, context: CLIContext) async {
        var failed = 0
        for suggestion in suggestions {
            do {
                _ = try await connection.reportAdviceStep(
                    ReportAdviceStepRequest(
                        runId: runId, suggestionId: suggestion.id,
                        domain: suggestion.id.domain, result: .shown))
            } catch {
                failed += 1
            }
        }
        guard failed > 0 else { return }
        context.printError(
            RunText.prefix + "note: the daemon did not record that \(failed) of "
                + "\(suggestions.count) suggestions were shown.")
    }
}
