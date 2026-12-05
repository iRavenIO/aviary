import AviaryKit
import AviaryRuns
import AviaryStorage
import AviaryTelemetry
import Foundation

/// The advice steps and records of the runs (amendment C45), over the database and the
/// `AdviceLedger` in the daemon's state folder.
///
/// The record's numbers are the daemon's own: a `shown` is stored only when the rules, run here
/// on the stored events and the run's frozen settings, give that suggestion now. A client names
/// only the run, the suggestion, the domain and the step.
struct LiveAdvice: AdviceReporting {
    let database: AviaryDatabase
    let ledger: AdviceLedger
    /// The agent's `context.sizeRange`, or nil when it has no size control.
    let sizeRange: @Sendable (_ agentId: String) -> ClosedRange<Int>?
    let now: @Sendable () -> EpochMicroseconds
    /// The model that orders the suggestions (ruling A2). The daemon passes
    /// `LocalModelRanker`; without one every call falls back to the rules.
    var ranker: any AdviceRanker = UnavailableRanker()
    /// The end of the wait for the model (ruling A4); a test injects its own.
    var deadline = AdviceRankDeadline.standard
    /// The model's picks per run and per id set, and the count of calls (ruling A6).
    var rankCache = AdviceRankCache()
    /// Ruling B5: the save of one project setting, the path a click in the Settings tab uses.
    /// Nil: undo is not available.
    var setProjectSetting: SaveProjectSetting?
    /// Review M4: what `auto.context` resolves to now for the run's project (the Global and
    /// Project levels, no run level). Nil when it cannot be resolved. Nil closure: unknown.
    var projectLevel: (@Sendable (Run) async -> AdviceLevel?)?

    typealias SaveProjectSetting =
        @Sendable (SetProjectSettingRequest, Run) async throws(AviaryError)
        -> SetProjectSettingReply

    /// The ledger's folder inside the daemon's data folder.
    static func folder(_ data: DataFolder) -> URL {
        data.root.appendingPathComponent("advice", isDirectory: true)
    }

    /// The most events read for the rules of one run.
    static let maxEventsRead = 200_000

    func report(_ request: ReportAdviceStepRequest) async throws(AviaryError)
        -> ReportAdviceStepReply
    {
        // The cheap refusals first (review L4); the ledger checks them again.
        guard AdviceResult.fromClient.contains(request.result) else {
            throw AviaryError(
                .invalidState,
                message: "The advice step was refused: a client may report only shown, accepted "
                    + "or dismissed.")
        }
        guard request.suggestionId.domain == request.domain else {
            throw AviaryError(
                .invalidState,
                message: "The advice step was refused: the suggestion is not of that domain.")
        }
        // Amendment C47: the act at the act mark is the daemon's own; the ledger checks again.
        guard !request.suggestionId.isDaemonAct else {
            throw AviaryError(
                .invalidState,
                message: "The advice step was refused: the daemon alone records its act at the "
                    + "act mark.")
        }
        let id = try Self.runID(request.runId)
        guard let run = try await runRow(id) else {
            throw AviaryError(.notFound, message: "The run does not exist.")
        }
        // Only a `shown` needs the rules; a choice needs only the stored record.
        var suggestion: ContextSuggestion?
        if request.result == .shown {
            let events = try await Self.ruleEvents(id, database)
            let settings = Self.settings(of: run, sizeRange: sizeRange(run.agentId))
            suggestion = ContextAdvice.suggestions(events: events, settings: settings)
                .first { $0.id == request.suggestionId }
        }
        let database = database
        let time = now()
        let recorded = try await ledger.report(
            run: id, suggestionId: request.suggestionId, domain: request.domain,
            result: request.result, suggestion: suggestion, at: time
        ) { (step: AdvisorStep) async throws(AviaryError) in
            guard let event = step.event(runId: id, at: time) else {
                throw AviaryError(.internal, message: "The advice step could not be written.")
            }
            do {
                // Review M3: the run is checked in the same transaction as the append. A
                // delete that commits first makes this refuse; one that commits after removes
                // the row with the run's other events.
                try await database.write { db in
                    guard try db.run(id: id) != nil else {
                        throw AviaryError(.notFound, message: "The run does not exist.")
                    }
                    _ = try db.appendEvent(event)
                }
            } catch {
                throw (error as? AviaryError)
                    ?? AviaryError(.internal, message: "The advice step could not be written.")
            }
        }
        return ReportAdviceStepReply(recorded: recorded)
    }

    func records(_ request: AdviceRecordsRequest) async throws(AviaryError) -> AdviceRecordsReply {
        var ids: [RunID]
        if let text = request.runId {
            guard let id = try? Self.runID(text) else { return AdviceRecordsReply(jsonLines: "") }
            ids = [id]
        } else {
            ids = await ledger.runs()
        }
        var all: [AdviceRecord] = []
        for id in ids {
            guard let run = try await runRow(id) else {
                // A deleted run has no records, also when a removal was cut short.
                try? await ledger.forget(id)
                continue
            }
            if Self.ended(run.state) {
                let events = try await Self.ruleEvents(id, database)
                try? await ledger.setOutcome(
                    id,
                    AdviceOutcome(
                        endState: run.state,
                        peakContextTokens: ContextAdvice.peakTokens(events: events),
                        compactions: ContextAdvice.compactionCount(events: events)))
            }
            // One file that cannot be read does not fail the export of the others (review L5).
            guard let records = try? await ledger.records(id) else { continue }
            all += records
        }
        return AdviceRecordsReply(jsonLines: try AdviceLedger.jsonLines(all))
    }

    /// Rulings A2 to A7: the rules' suggestions of the run in the order to show them. With
    /// `auto.provider = local-model` and two or more suggestions, the local model may pick the
    /// first. The reply always holds exactly the rules' ids. Any doubt keeps the rules' order.
    func rank(_ request: RankAdviceRequest) async throws(AviaryError) -> RankAdviceReply {
        let id = try Self.runID(request.runId)
        guard let run = try await runRow(id) else {
            throw AviaryError(.notFound, message: "The run does not exist.")
        }
        let settings = Self.settings(of: run, sizeRange: sizeRange(run.agentId))
        guard settings.level != .off else {
            return RankAdviceReply(order: [], provider: .rules, fellBack: false)
        }
        let suggestions = ContextAdvice.suggestions(
            events: try await Self.ruleEvents(id, database), settings: settings)
        let ids = suggestions.map(\.id)
        guard Self.provider(of: run) == .localModel, ids.count >= 2 else {
            return RankAdviceReply(order: ids, provider: .rules, fellBack: false)
        }
        // Ruling A3: a prompt over 2000 bytes is not sent.
        guard let prompt = AdviceRanking.prompt(suggestions) else {
            return RankAdviceReply(order: ids, provider: .localModel, fellBack: true)
        }
        let first = await rankCache.pick(id, ids: ids) { [self] in
            await callModel(id, prompt: prompt, ids: ids)
        }
        return RankAdviceReply(
            order: AdviceRanking.order(ids, first: first), provider: .localModel,
            fellBack: first == nil)
    }

    /// One model call under the ledger's cap, with its `advisor` event. Nil when the call did
    /// not run, its answer was not used, or its event was not written.
    private func callModel(_ run: RunID, prompt: String, ids: [SuggestionID]) async
        -> SuggestionID?
    {
        let database = database
        let time = now()
        let ranker = ranker
        let deadline = deadline
        let step = await ledger.recordRank(
            run: run, at: time,
            rank: { () async -> ModelRankStep in
                let clock = ContinuousClock()
                let start = clock.now
                let answer = await deadline.ask(ranker, prompt: prompt, ids: ids)
                let picked = answer.flatMap { AdviceRanking.pick(answer: $0.text, among: ids) }
                let ms: Int64
                if let answer {
                    ms = answer.durationMs
                } else {
                    let elapsed = start.duration(to: clock.now).components
                    ms = elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000
                }
                return ModelRankStep(
                    modelVersion: answer?.modelVersion ?? ranker.modelVersion,
                    inputBytes: Int64(prompt.utf8.count), durationMs: max(0, ms),
                    suggestionId: picked ?? ids[0], used: picked != nil)
            },
            write: { (step: AdvisorStep) async throws(AviaryError) in
                guard let event = step.event(runId: run, at: time) else {
                    throw AviaryError(.internal, message: "The advice step could not be written.")
                }
                do {
                    try await database.write { db in
                        guard try db.run(id: run) != nil else {
                            throw AviaryError(.notFound, message: "The run does not exist.")
                        }
                        _ = try db.appendEvent(event)
                    }
                } catch {
                    throw (error as? AviaryError)
                        ?? AviaryError(.internal, message: "The advice step could not be written.")
                }
            })
        guard let step, step.used else { return nil }
        return step.suggestionId
    }

    /// Ruling B5 of the stage 4 plan: undoes a context size the daemon applied at the run's
    /// start. Only a record of that suggestion in that run whose choice is `applied` can be
    /// undone. When the project resolves to `apply` now, `auto.context` is set to `suggest` for
    /// the run's project first, through the Settings tab's path; when that fails, the call
    /// fails and nothing is recorded. At any other level no setting is written. A second
    /// undo returns false and changes nothing. The running agent keeps its size.
    func undo(_ request: UndoAdviceRequest) async throws(AviaryError) -> UndoAdviceReply {
        guard request.suggestionId.domain == request.domain else {
            throw AviaryError(
                .invalidState,
                message: "The undo was refused: the suggestion is not of that domain.")
        }
        let id = try Self.runID(request.runId)
        guard let run = try await runRow(id) else {
            throw AviaryError(.notFound, message: "The run does not exist.")
        }
        guard let setProjectSetting else {
            throw AviaryError(.invalidState, message: "Undoing advice is not available.")
        }
        let database = database
        let time = now()
        let projectLevel = projectLevel
        let undone = try await ledger.recordUndo(
            run: id, suggestionId: request.suggestionId, domain: request.domain, at: time,
            setting: { () async throws(AviaryError) in
                // Review M4: an undo only lowers the level. It writes `suggest` only while the
                // project resolves to `apply` now; at `off`, `suggest` or an unknown level it
                // writes nothing, and the undo is still recorded.
                guard await projectLevel?(run) == .apply else { return }
                _ = try await setProjectSetting(
                    SetProjectSettingRequest(
                        runId: id.rawValue, key: RunSettingKey.autoContext.rawValue,
                        value: AdviceLevel.suggest.rawValue),
                    run)
            },
            write: { (step: AdvisorStep) async throws(AviaryError) in
                try await Self.appendStep(step, run: id, at: time, database)
            })
        return UndoAdviceReply(undone: undone)
    }

    /// Writes the `advisor` event of `step` in `run`, in the transaction that checks the run.
    static func appendStep(
        _ step: AdvisorStep, run: RunID, at time: EpochMicroseconds, _ database: AviaryDatabase
    ) async throws(AviaryError) {
        guard let event = step.event(runId: run, at: time) else {
            throw AviaryError(.internal, message: "The advice step could not be written.")
        }
        do {
            try await database.write { db in
                guard try db.run(id: run) != nil else {
                    throw AviaryError(.notFound, message: "The run does not exist.")
                }
                _ = try db.appendEvent(event)
            }
        } catch {
            throw (error as? AviaryError)
                ?? AviaryError(.internal, message: "The advice step could not be written.")
        }
    }

    func forget(_ run: RunID) async {
        await rankCache.forget(run)
        try? await ledger.forget(run)
    }

    func forgetIfGone(_ run: RunID) async {
        guard (try? await runRow(run)) == .some(nil) else { return }
        await rankCache.forget(run)
        try? await ledger.forget(run)
    }

    /// Review F1: true only when the newest `context` event of the run is the main agent's
    /// answer that ended its turn. A subagent's turn end, a request after the main turn end, or
    /// events that cannot be read give false (fail closed). A run that does not exist throws,
    /// as the coordinator does.
    func mainTurnEnded(_ run: RunID) async throws(AviaryError) -> Bool {
        guard try await runRow(run) != nil else {
            throw AviaryError(.notFound, message: "The run \(run.rawValue) does not exist.")
        }
        let database = database
        guard
            let events = try? await database.read({
                try $0.newestEvents(run: run, count: 1, kinds: [.context])
            })
        else { return false }
        return ActMark.mainTurnEnd(events, turn: nil) != nil
    }

    // MARK: Reading

    static func ended(_ state: RunState) -> Bool {
        state == .completed || state == .failed || state == .interrupted
    }

    /// Only the daemon's own form of a run id; any other text is an unknown run.
    static func runID(_ text: String) throws(AviaryError) -> RunID {
        let id = try DaemonAPI.runID(text)
        guard id.rawValue == RunIDPrefix.prefix + id.ulid.string else {
            throw AviaryError(.notFound, message: "The run does not exist.")
        }
        return id
    }

    /// The `context` and `user` events of a run, oldest first. The read stops once it holds
    /// `max` (default `maxEventsRead`) or more.
    static func ruleEvents(
        _ id: RunID, _ database: AviaryDatabase, max: Int = maxEventsRead
    ) async throws(AviaryError) -> [Event] {
        var out: [Event] = []
        var after = 0
        while out.count < max {
            let page: [Event]
            let from = after
            do {
                page = try await database.read { db in
                    try db.eventsAfter(
                        run: id, afterId: from, limit: EventsRequest.maxTail,
                        kinds: [.context, .user])
                }
            } catch {
                throw AviaryError(.internal, message: "The run's events could not be read.")
            }
            out += page
            guard let last = page.last, page.count >= EventsRequest.maxTail else { break }
            after = last.id
        }
        return out
    }

    /// The resolved settings of a run: the size and compaction mark of its record, and
    /// `run.context.warnAt`, `run.context.actAt` and `auto.context` of its frozen
    /// configuration, with the defaults of amendment C45 when a key is absent.
    static func settings(of run: Run, sizeRange: ClosedRange<Int>?) -> ContextAdviceSettings {
        var settings = ContextAdviceSettings(sizeRange: sizeRange, runEnded: ended(run.state))
        if case .object(let stats)? = run.stats, case .object(let context)? = stats["context"] {
            if case .string(let size)? = context["size"] { settings.size = size }
            if case .int(let mark)? = context["compactAt"], mark > 0, mark <= Int64(Int32.max) {
                settings.compactAt = Int(mark)
            }
        }
        guard case .object(let root)? = run.effectiveConfig else { return settings }
        if case .object(let runSection)? = root["run"],
            case .object(let context)? = runSection["context"]
        {
            if case .int(let warn)? = context["warnAt"], (1...99).contains(warn) {
                settings.warnAt = Int(warn)
            }
            if case .int(let act)? = context["actAt"], (1...99).contains(act) {
                settings.actAt = Int(act)
            }
        }
        if case .object(let auto)? = root["auto"], case .string(let level)? = auto["context"] {
            settings.level = AdviceLevel(rawValue: level) ?? .off
        }
        return settings
    }

    /// `auto.provider` of the run's frozen configuration; `rules` when absent or unknown.
    static func provider(of run: Run) -> AdviceProvider {
        guard case .object(let root)? = run.effectiveConfig,
            case .object(let auto)? = root["auto"],
            case .string(let text)? = auto["provider"]
        else { return .rules }
        return AdviceProvider(rawValue: text) ?? .rules
    }

    /// `run.context.atAct` of the run's frozen configuration; `notify` when absent or unknown.
    static func atAct(of run: Run) -> ActAtMark {
        guard case .object(let root)? = run.effectiveConfig,
            case .object(let runSection)? = root["run"],
            case .object(let context)? = runSection["context"],
            case .string(let text)? = context["atAct"]
        else { return .notify }
        return ActAtMark(rawValue: text) ?? .notify
    }

    private func runRow(_ id: RunID) async throws(AviaryError) -> Run? {
        do {
            return try await database.read { try $0.run(id: id) }
        } catch {
            throw AviaryError(.internal, message: "The run could not be read.")
        }
    }
}

/// The daemon's parts of the act at the act mark (amendment C47): the run's frozen settings and
/// events from the database, the coordinator's typing and pause, and the ledger's cap.
struct LiveActMarkParts: ActMarkParts {
    let database: AviaryDatabase
    let ledger: AdviceLedger
    let runs: any ActMarkRunControl
    let sizeRange: @Sendable (_ agentId: String) -> ClosedRange<Int>?
    let now: @Sendable () -> EpochMicroseconds
    /// The most events read for the act; a test lowers it.
    var maxEvents = LiveAdvice.maxEventsRead

    func inputs(_ run: RunID) async -> ActMarkInputs? {
        let database = database
        guard let row = try? await database.read({ try $0.run(id: run) }) ?? nil,
            !LiveAdvice.ended(row.state)
        else { return nil }
        let atAct = LiveAdvice.atAct(of: row)
        // `notify` reads no events.
        guard atAct != .notify else {
            return ActMarkInputs(atAct: .notify, settings: ContextAdviceSettings(), events: [])
        }
        // Review F3: the limit is `maxEvents` (200,000 `context` and `user` events). A run that
        // reached it is not acted on (fail closed): a cut list could start inside a crossing
        // and give the act a second crossing to act on.
        guard let events = try? await LiveAdvice.ruleEvents(run, database, max: maxEvents),
            events.count < maxEvents
        else { return nil }
        return ActMarkInputs(
            atAct: atAct,
            settings: LiveAdvice.settings(of: row, sizeRange: sizeRange(row.agentId)),
            events: events)
    }

    func typeCompact(_ run: RunID) async -> String? {
        // Only `compact`: the act mark never clears.
        do {
            let reply = try await runs.typeContextCommand(run, .compact)
            return reply.typed ? nil : (reply.reason ?? "The command was not typed.")
        } catch {
            return error.message
        }
    }

    func pause(_ run: RunID) async -> String? {
        do {
            try await runs.pauseAtActMark(run)
            return nil
        } catch {
            return error.message
        }
    }

    func recordAct(
        _ run: RunID, mark: ContextActMark, recordFellBack: Bool,
        _ act: @escaping @Sendable () async -> AdviceResult
    ) async -> AdviceResult? {
        let database = database
        let time = now()
        let signals = [
            AdviceSignal(.usedTokens, mark.highestTokens),
            AdviceSignal(.markTokens, mark.markTokens),
            AdviceSignal(.actAt, Int64(mark.actAt)),
        ]
        return await ledger.recordAct(
            run: run, signals: signals, at: time, recordFellBack: recordFellBack, act: act
        ) {
            (step: AdvisorStep) async throws(AviaryError) in
            guard let event = step.event(runId: run, at: time) else {
                throw AviaryError(.internal, message: "The advice step could not be written.")
            }
            do {
                try await database.write { db in
                    guard try db.run(id: run) != nil else {
                        throw AviaryError(.notFound, message: "The run does not exist.")
                    }
                    _ = try db.appendEvent(event)
                }
            } catch {
                throw (error as? AviaryError)
                    ?? AviaryError(.internal, message: "The advice step could not be written.")
            }
        }
    }
}
