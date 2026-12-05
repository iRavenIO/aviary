import AviaryKit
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

    func forget(_ run: RunID) async {
        try? await ledger.forget(run)
    }

    func forgetIfGone(_ run: RunID) async {
        guard (try? await runRow(run)) == .some(nil) else { return }
        try? await ledger.forget(run)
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

    /// The `context` and `user` events of a run, oldest first, at most `maxEventsRead`.
    static func ruleEvents(_ id: RunID, _ database: AviaryDatabase) async throws(AviaryError)
        -> [Event]
    {
        var out: [Event] = []
        var after = 0
        while out.count < maxEventsRead {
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

    private func runRow(_ id: RunID) async throws(AviaryError) -> Run? {
        do {
            return try await database.read { try $0.run(id: id) }
        } catch {
            throw AviaryError(.internal, message: "The run could not be read.")
        }
    }
}
