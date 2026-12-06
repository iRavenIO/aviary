import AviaryKit
import Foundation
import Observation

/// What the Context tab gives the shared rules (`ContextAdvice.suggestions`): the run's own
/// settings rows, its `compactAt` and whether it ended. With the whole run read
/// (`ContextRuleEvents`) and `compactAt` from the start record, these are the values the daemon
/// reads; the daemon still checks each `shown` against its own rules.
public enum ContextAdviceInputs {
    /// `auto.context` of the run; `off` when the row is missing or holds another word.
    public static func level(rows: [RunSettingRow]) -> AdviceLevel {
        let value = rows.first { $0.key == RunSettingKey.autoContext.rawValue }?.value
        return value.flatMap { AdviceLevel(rawValue: $0) } ?? .off
    }

    /// Whether the Context tab lists suggestions at `level`: at `suggest` and at `apply`
    /// (amendment C50: `apply` also lists them). `off` shows one line instead.
    public static func showsSuggestions(_ level: AdviceLevel) -> Bool { level != .off }

    /// The settings of the rules for one run.
    public static func settings(rows: [RunSettingRow], compactAt: Int64?, runState: RunState)
        -> ContextAdviceSettings
    {
        let marks = ContextMarks(rows: rows)
        let sizeRow = rows.first { $0.key == RunSettingKey.contextSize.rawValue }
        let range: ClosedRange<Int>? = sizeRow.flatMap { ContextSettingRows.sizeRange($0) }
        let mark = compactAt.flatMap { $0 > 0 && $0 <= Int64(Int32.max) ? Int($0) : nil }
        return ContextAdviceSettings(
            size: sizeRow?.value, compactAt: mark, warnAt: marks.warnAt, actAt: marks.actAt,
            level: level(rows: rows), sizeRange: range,
            runEnded: !Formatting.isActive(runState))
    }
}

/// The events the suggestion rules read (review M3): every `context`, `user` and `lifecycle`
/// event of the run from id 0, paged as `aviary context` reads them, not the page's window of
/// newest events. New events are read after the last id on each `load`.
@MainActor @Observable
public final class ContextRuleEvents {
    /// The most events kept, as the daemon reads at most this many for the rules.
    public static let maxEvents = 200_000
    /// Spec is silent: the most pages one `load` reads.
    static let maxPagesPerLoad = 400

    public let runId: String
    public private(set) var events: [Event] = []
    /// The run's `advisor` events, kept apart from `events` so the rules never read them. The
    /// applied size and its undo are read from these (ruling B4).
    public private(set) var advisorEvents: [Event] = []
    public private(set) var hasLoaded = false
    public private(set) var loadFailed = false
    /// Where the agent compacts, from the run's first host `Run started` event, which copies
    /// `runs.stats.context.compactAt` of the run's record. The app has no call that returns the
    /// record's stats.
    public private(set) var compactAt: Int64?

    @ObservationIgnored private let client: any EventsClient
    @ObservationIgnored private var lastId = 0
    @ObservationIgnored private var loading = false
    @ObservationIgnored private var cache:
        (
            lastId: Int, settings: ContextAdviceSettings,
            suggestions: [ContextSuggestion]
        )?

    public init(runId: String, client: any EventsClient) {
        self.runId = runId
        self.client = client
    }

    /// Reads the events after the last one read, page by page, until the daemon has no more.
    public func load() async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        var after = lastId
        var added: [Event] = []
        do {
            for _ in 0..<Self.maxPagesPerLoad {
                let page = try await client.events(
                    EventsRequest(
                        runId: runId, afterId: after, limit: EventsRequest.maxLimit,
                        kinds: [.context, .user, .lifecycle, .advisor]))
                added += page.events
                let newest = page.events.map(\.id).max() ?? page.lastId
                guard page.hasMore, max(newest, page.lastId) > after else {
                    after = max(after, newest)
                    break
                }
                after = max(newest, page.lastId)
                if events.count + added.count >= Self.maxEvents { break }
            }
        } catch {
            loadFailed = true
            hasLoaded = true
            return
        }
        loadFailed = false
        let all = added.filter { $0.id > lastId }
        let fresh = all.filter { $0.kind != .advisor }
        let freshAdvisor = all.filter { $0.kind == .advisor }
        lastId = max(after, all.map(\.id).max() ?? lastId)
        if !freshAdvisor.isEmpty {
            // The daemon allows 200 advisor steps per run; keep that many.
            advisorEvents = Array((advisorEvents + freshAdvisor).suffix(200))
        }
        if !fresh.isEmpty {
            let room = max(0, Self.maxEvents - events.count)
            events += fresh.prefix(room)
            if compactAt == nil { compactAt = Self.compactAt(in: events) }
        }
        hasLoaded = true
    }

    /// The suggestions of the rules for these events; computed again only when new events came
    /// or the settings changed.
    public func suggestions(settings: ContextAdviceSettings) -> [ContextSuggestion] {
        if let cache, cache.lastId == lastId, cache.settings == settings {
            return cache.suggestions
        }
        let found = ContextAdvice.suggestions(events: events, settings: settings)
        cache = (lastId, settings, found)
        return found
    }

    static func compactAt(in events: [Event]) -> Int64? {
        let start = events.filter {
            $0.kind == .lifecycle && $0.trust == .host
                && EventRows.intAttr($0, "compactAt") != nil
        }.min { $0.id < $1.id }
        return start.flatMap { EventRows.intAttr($0, "compactAt") }.flatMap {
            $0 > 0 ? Int64($0) : nil
        }
    }
}

/// One suggestion as the Context tab draws it.
public struct ContextSuggestionRow: Sendable, Equatable, Identifiable {
    public var id: SuggestionID { suggestion.id }
    public let suggestion: ContextSuggestion
    /// What was measured, with the numbers of the signals.
    public let measured: String
    /// What Aviary proposes.
    public let proposal: String
    /// The title of Apply; nil when the suggestion has no action.
    public let applyTitle: String?
    /// True once the person chose Apply (one choice per suggestion).
    public let applied: Bool
}

/// The words of the suggestions (section 6 of the context plan).
public enum ContextSuggestionText {
    public static let off =
        "Suggestions are off. Turn them on with Advice on context, under Settings below."
    public static let none = "No suggestions for this run now."
    public static let readFailed = "The run's events could not be read for suggestions."
    public static let noSettings = "Suggestions need the run's settings from the daemon."
    public static let apply = "Apply"
    public static let dismiss = "Dismiss"
    public static let applied = "Applied."
    public static let exportTitle = "Export suggestions record"
    public static let exportEmpty = "No suggestions were recorded for this run."
    public static let exportFailed = "The record could not be read from the daemon."
    public static func exportSaved(_ name: String) -> String { "Saved to \(name)." }
    public static func reportFailed(_ reason: String) -> String {
        "The suggestion step was not recorded: \(reason)"
    }

    /// - Parameter result: the record's result of a daemon act (`passedActMark`).
    public static func row(
        _ s: ContextSuggestion, applied: Bool = false, result: AdviceResult? = nil
    ) -> ContextSuggestionRow {
        ContextSuggestionRow(
            suggestion: s, measured: measured(s, result: result), proposal: proposal(s),
            applyTitle: applyTitle(s.action), applied: applied)
    }

    private static func tokens(_ value: Int64?) -> String {
        SessionText.tokens(max(0, value ?? 0))
    }

    private static func count(_ value: Int64?, _ word: String) -> String {
        let n = max(0, value ?? 0)
        return "\(n) \(word)" + (n == 1 ? "" : "s")
    }

    /// What was measured, with the numbers of the suggestion's signals. `result` words the
    /// daemon's act at the act mark (amendment C47).
    public static func measured(_ s: ContextSuggestion, result: AdviceResult? = nil) -> String {
        switch s.id {
        case .fixedOverhead:
            return "The fixed overhead was at least \(s.signal(.fixedPercent) ?? 0)% of each of "
                + "the last \(count(s.signal(.requests), "request"))."
        case .compactsOften:
            var text =
                "The run compacted \(count(s.signal(.compactions), "time")) within "
                + "\(count(s.signal(.turnSpan), "turn"))"
            if let mark = s.signal(.compactAt) { text += ", at \(tokens(mark))" }
            return text + "."
        case .neverNearLimit:
            return "The peak was \(tokens(s.signal(.peakTokens))), "
                + "\(s.signal(.peakPercent) ?? 0)% of the compaction size of "
                + "\(tokens(s.signal(.compactAt)))."
        case .toolOutputFills:
            return "Tool results are \(s.signal(.toolResultsPercent) ?? 0)% of the newest request."
        case .lowCacheReuse:
            return "\(s.signal(.cacheReadPercent) ?? 0)% of the input was read from the cache "
                + "over \(count(s.signal(.requests), "request"))."
        case .passedWarnMark:
            return "\(tokens(s.signal(.usedTokens))) are in use, "
                + "\(s.signal(.usedPercent) ?? 0)% of \(tokens(s.signal(.markTokens))). "
                + "The warn mark is \(s.signal(.warnAt) ?? 0)%."
        case .passedActMark:
            // Amendment C47: no rule gives it; it names the daemon's act in the record only.
            return actMark(result ?? .applied, actAt: s.signal(.actAt))
        case .modelAtStart:
            // Amendment C69: the model pick at start; it is no context suggestion.
            return "Aviary chose the model at the start of the run."
        }
    }

    /// What Aviary proposes, in the words of section 6.
    public static func proposal(_ s: ContextSuggestion) -> String {
        switch s.id {
        case .fixedOverhead:
            return "Most of each request is fixed. Fewer MCP servers or tools would cut it."
        case .compactsOften:
            if case .setContextSize(let size)? = s.action {
                return "This run compacts often. A larger context size would keep more: "
                    + "\(SessionText.tokens(Int64(size))), from the next start."
            }
            return "This run compacts often. A larger context size would keep more."
        case .neverNearLimit:
            return "This project never comes near its limit."
        case .toolOutputFills:
            return "Tool output fills the context. Compact now, or cap long output."
        case .lowCacheReuse:
            return "Little of the context is reused between requests. A changing system prompt "
                + "or tool list is a likely cause."
        case .passedWarnMark:
            return
                "\(s.signal(.usedPercent) ?? 0)% of the full mark is used. Compact now to make room."
        case .passedActMark:
            return "What Aviary does at the act mark is set by At the act mark, under Settings."
        case .modelAtStart:
            return "The run asked for model Auto; the model holds for the whole run."
        }
    }

    /// The daemon's act at the act mark, from the record's result: `fellBack` when it held
    /// back, any other result as done.
    public static func actMark(_ result: AdviceResult, actAt: Int64?) -> String {
        let mark = actAt.map { " (\(max(0, $0))%)" } ?? ""
        switch result {
        case .fellBack:
            return
                "Aviary did not act at the act mark\(mark): somebody typed, or the turn was open."
        default:
            return "Aviary acted at the act mark\(mark)."
        }
    }

    public static func applyTitle(_ action: ContextAdviceAction?) -> String? {
        switch action {
        case .setContextSize(let size)?: "Set context size to \(SessionText.compact(Int64(size)))"
        case .compactNow?: "Compact now"
        case nil: nil
        }
    }

    /// The line after a size was written: it holds from the next start.
    public static func sizeSaved(_ size: Int) -> String {
        "Context size \(SessionText.tokens(Int64(size))) saved for the project. It holds from "
            + "the next start or Resume."
    }
}

/// The suggestions of one run: which were shown, chosen and dismissed, and the steps reported
/// to the daemon. A `shown` is reported on first show and again before a choice when it was not
/// recorded; a choice comes after it, once per suggestion. A failed report sets `reportNote`
/// and never blocks the page or the action.
@MainActor @Observable
public final class ContextSuggestionsModel {
    public let runId: String
    /// The suggestions the person dismissed: hidden for this run.
    public private(set) var dismissed: Set<SuggestionID> = []
    /// The suggestions whose action succeeded: the row says "Applied." (review L1).
    public private(set) var accepted: Set<SuggestionID> = []
    /// The last failed report, in plain words; nil when none failed.
    public private(set) var reportNote: String?
    /// The daemon's order of the suggestions and who gave it; nil before the reply or after a
    /// failed call (ruling A5).
    public private(set) var ranking: RankAdviceReply?
    /// Applied suggestions the person undid in this app (ruling B5).
    public private(set) var undone: Set<SuggestionID> = []
    /// The daemon's message after a failed undo, as text; nil when none failed.
    public private(set) var undoNote: String?
    /// The line after an action, for example "Context size ... saved".
    public var actionNote: String?

    @ObservationIgnored private let client: (any AdviceClient)?
    @ObservationIgnored private var shownAsked: Set<SuggestionID> = []
    @ObservationIgnored private var shownRecorded: Set<SuggestionID> = []
    /// The suggestions whose `accepted` was sent: the choice is reported once, even when the
    /// action failed and the person tries again. Dismiss is gone once Apply was chosen.
    public private(set) var choiceSent: Set<SuggestionID> = []
    /// An Apply in progress, so a second click does nothing.
    @ObservationIgnored private var applying: Set<SuggestionID> = []
    /// The sorted ids of the set `rankAdvice` was last asked for: one call per set.
    @ObservationIgnored private var rankedKey: [String]?
    @ObservationIgnored private var undoing = false

    public init(runId: String, client: (any AdviceClient)?) {
        self.runId = runId
        self.client = client
    }

    /// True when the app has a daemon to report to.
    public var hasDaemon: Bool { client != nil }

    /// The rows to draw: every suggestion that was not dismissed.
    public func rows(_ suggestions: [ContextSuggestion]) -> [ContextSuggestionRow] {
        let visible = suggestions.filter { !dismissed.contains($0.id) }
        return Self.ordered(visible, by: ranking?.order).map {
            ContextSuggestionText.row($0, applied: accepted.contains($0.id))
        }
    }

    /// `suggestions` in the order of `order`. Ids the reply does not hold keep the rules'
    /// order after the others; an id of the reply that `suggestions` does not hold is ignored.
    public static func ordered(_ suggestions: [ContextSuggestion], by order: [SuggestionID]?)
        -> [ContextSuggestion]
    {
        guard let order, !order.isEmpty else { return suggestions }
        var position: [SuggestionID: Int] = [:]
        for (index, id) in order.enumerated() where position[id] == nil { position[id] = index }
        return suggestions.enumerated().sorted { a, b in
            switch (position[a.element.id], position[b.element.id]) {
            case (let x?, let y?): x != y ? x < y : a.offset < b.offset
            case (_?, nil): true
            case (nil, _?): false
            case (nil, nil): a.offset < b.offset
            }
        }.map(\.element)
    }

    /// Asks the daemon for the order, once per set of ids. A failed call keeps the rules'
    /// order and shows nothing.
    public func rank(_ suggestions: [ContextSuggestion]) async {
        let key = suggestions.map(\.id.rawValue).sorted()
        guard let client, !key.isEmpty, rankedKey != key else { return }
        rankedKey = key
        ranking = nil
        do {
            let reply = try await client.rankAdvice(RankAdviceRequest(runId: runId))
            if rankedKey == key { ranking = reply }
        } catch {
            if rankedKey == key { ranking = nil }
        }
    }

    /// The line under the suggestions; nil for the rules, and before or without a reply.
    public var orderCaption: String? {
        guard let ranking, ranking.provider == .localModel else { return nil }
        return ranking.fellBack
            ? ContextSuggestionText.modelFellBack : ContextSuggestionText.modelOrdered
    }

    /// Undo of the size Aviary applied at the run's start. Sets `undone` on success and
    /// `undoNote` on failure.
    public func undo(_ applied: ContextAppliedSize) async {
        let id = applied.suggestionId
        guard let client, !undoing, !applied.undone, !undone.contains(id) else { return }
        undoing = true
        defer { undoing = false }
        undoNote = nil
        do {
            let reply = try await client.undoAdvice(
                UndoAdviceRequest(runId: runId, suggestionId: id, domain: id.domain))
            if reply.undone {
                undone.insert(id)
            } else {
                undoNote = ContextSuggestionText.undoNotDone
            }
        } catch {
            if let e = error as? AviaryError, !e.message.isEmpty {
                undoNote = EventRows.safe(e.message, limit: 200)
            } else {
                undoNote = ContextSuggestionText.undoNoAnswer
            }
        }
    }

    /// Whether the person undid `applied` here or the record already says so.
    public func isUndone(_ applied: ContextAppliedSize) -> Bool {
        applied.undone || undone.contains(applied.suggestionId)
    }

    /// Reports `shown` for each visible suggestion not reported before.
    public func show(_ suggestions: [ContextSuggestion]) async {
        for s in suggestions where !dismissed.contains(s.id) && !shownAsked.contains(s.id) {
            shownAsked.insert(s.id)
            await reportShown(s.id)
        }
    }

    /// Apply: reports `accepted` once, then does the action. `perform` gives true when the
    /// action succeeded; only then is the row "Applied.". After a failure Apply stays.
    public func apply(
        _ s: ContextSuggestion, perform: @MainActor (ContextAdviceAction) async -> Bool
    ) async {
        guard let action = s.action, !accepted.contains(s.id), !dismissed.contains(s.id),
            !applying.contains(s.id)
        else { return }
        applying.insert(s.id)
        defer { applying.remove(s.id) }
        if !choiceSent.contains(s.id) {
            choiceSent.insert(s.id)
            if !shownRecorded.contains(s.id) { await reportShown(s.id) }
            await report(s.id, .accepted)
        }
        if await perform(action) { accepted.insert(s.id) }
    }

    /// Dismiss: hides the row, then reports `dismissed`. Once per suggestion.
    public func dismiss(_ s: ContextSuggestion) async {
        guard !choiceSent.contains(s.id), !dismissed.contains(s.id) else { return }
        dismissed.insert(s.id)
        if !shownRecorded.contains(s.id) { await reportShown(s.id) }
        await report(s.id, .dismissed)
    }

    /// The run's suggestions record from the daemon, for the export.
    public func exportRecords() async -> ContextAdviceExport.Outcome {
        await ContextAdviceExport.records(runId: runId, client: client)
    }

    private func reportShown(_ id: SuggestionID) async {
        if await report(id, .shown) { shownRecorded.insert(id) }
    }

    @discardableResult
    private func report(_ id: SuggestionID, _ result: AdviceResult) async -> Bool {
        guard let client else { return false }
        let request = ReportAdviceStepRequest(
            runId: runId, suggestionId: id, domain: id.domain, result: result)
        do {
            _ = try await client.reportAdviceStep(request)
            return true
        } catch {
            reportNote = ContextSuggestionText.reportFailed(Self.describe(error))
            return false
        }
    }

    static func describe(_ error: any Error) -> String {
        if let e = error as? AviaryError, !e.message.isEmpty {
            return EventRows.safe(e.message, limit: 200)
        }
        return "the daemon did not answer."
    }
}

/// The marks a notice is about (ruling X8).
public enum ContextMark: Sendable, Equatable, Hashable {
    case warn, act
}

/// The notices of the warn and act marks: once per mark per run, while the app runs. A notice
/// stays until the person closes it or a later mark replaces it.
@MainActor @Observable
public final class ContextMarkNotices {
    /// The app's one store, so a run that is opened again does not repeat a notice.
    public static let shared = ContextMarkNotices()

    private var seen: [String: Set<ContextMark>] = [:]
    private var current: [String: ContextMark] = [:]

    public init() {}

    /// Notes the marks the run has passed. Only a live run raises a notice; a run that ended
    /// shows its marks in the Context tab only.
    public func update(runId: String, passedWarn: Bool, passedAct: Bool, active: Bool) {
        guard active else { return }
        var marks = seen[runId] ?? []
        if passedAct, !marks.contains(.act) {
            marks.insert(.act)
            marks.insert(.warn)
            current[runId] = .act
        } else if passedWarn, !marks.contains(.warn) {
            marks.insert(.warn)
            current[runId] = .warn
        }
        seen[runId] = marks
    }

    /// The notice of the run now, or nil.
    public func notice(runId: String) -> ContextMark? { current[runId] }

    /// Closes the run's notice; it does not come back for the same mark.
    public func dismiss(runId: String) { current[runId] = nil }

    /// The words of a notice.
    public static func text(_ mark: ContextMark, marks: ContextMarks) -> String {
        switch mark {
        case .warn:
            "The context of this run passed the warn mark (\(marks.warnAt)%). The Context tab "
                + "shows what fills it."
        case .act:
            "The context of this run passed the act mark (\(marks.actAt)%). The agent compacts "
                + "soon; Compact now is in the Context tab."
        }
    }
}

public enum ContextNoticeText {
    public static let open = "Open Context"
    public static let close = "Close the notice"
}

/// The export of the suggestions record (section 10 F): the daemon gives the text, the person
/// chooses where it goes, and the app writes only there.
public enum ContextAdviceExport {
    public enum Outcome: Equatable, Sendable {
        case text(String)
        case empty
        case failed(String)
    }

    /// "aviary-suggestions-run_01H....jsonl".
    public static func fileName(runId: String) -> String {
        let safe = runId.filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }
        return "aviary-suggestions-\(safe.prefix(64)).jsonl"
    }

    public static func records(runId: String, client: (any AdviceClient)?) async -> Outcome {
        guard let client else { return .failed(ContextSuggestionText.exportFailed) }
        do {
            let reply = try await client.adviceRecords(AdviceRecordsRequest(runId: runId))
            return reply.jsonLines.isEmpty ? .empty : .text(reply.jsonLines)
        } catch {
            return .failed(ContextSuggestionText.exportFailed)
        }
    }

    /// Writes `text` to the place the person chose, replacing what is there.
    /// The file gets mode 0600, as the CLI's export (review L2).
    public static func write(_ text: String, to url: URL) throws {
        try Data(text.utf8).write(to: url, options: .atomic)
        try FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: Int16(0o600))], ofItemAtPath: url.path)
    }
}

/// The Advisor lane of the timeline (amendment C45): one mark per step, a glyph and a plain word
/// per result. Only the result is shown; a step carries no content.
public enum AdvisorLane {
    public static let name = "Advisor"

    /// The result of each well-formed step, by event id.
    public static func results(events: [Event]) -> [Int: AdviceResult] {
        var results: [Int: AdviceResult] = [:]
        for event in events where event.kind == .advisor {
            if let step = AdvisorStep(event: event) { results[event.id] = step.result }
        }
        return results
    }

    /// The row text of a step of the daemon's act at the act mark (amendment C47); nil for any
    /// other step, which keeps its fixed summary.
    public static func rowText(_ event: Event) -> String? {
        guard let step = AdvisorStep(event: event), step.suggestionId == .passedActMark else {
            return nil
        }
        return ContextSuggestionText.actMark(step.result, actAt: nil)
    }

    public static func word(_ result: AdviceResult) -> String {
        switch result {
        case .shown: "Shown"
        case .accepted: "Accepted"
        case .dismissed: "Dismissed"
        case .applied: "Applied"
        case .undone: "Undone"
        case .fellBack: "Fell back"
        }
    }

    /// An SF Symbol per result.
    public static func symbol(_ result: AdviceResult) -> String {
        switch result {
        case .shown: "lightbulb"
        case .accepted: "checkmark"
        case .dismissed: "xmark"
        case .applied: "checkmark.circle"
        case .undone: "arrow.uturn.backward"
        case .fellBack: "arrow.down.circle"
        }
    }

    /// The key of the lane for VoiceOver: "Advisor: Shown, Accepted."
    public static func label(_ results: [AdviceResult]) -> String {
        let words = AdviceResult.allCases.filter(results.contains).map(word)
        return "Advisor: " + words.joined(separator: ", ") + "."
    }
}
