import AviaryKit
import AviaryRuns
import AviaryStorage
import AviaryTelemetry
import Foundation
import GRDB

/// The apply level of `auto.context` over the database and the advice ledger (rulings B1 to B4
/// of `docs/plans/context-stage4-plan.md`). The coordinator decides whether to ask; this reads
/// the earlier run and records what was applied. Nothing here throws to the run start.
struct LiveContextApply: RunContextApplying {
    let database: AviaryDatabase
    let ledger: AdviceLedger
    let now: @Sendable () -> EpochMicroseconds
    /// The most events read from the earlier run; a run that reaches it applies nothing.
    /// Lower than the Context tab's limit (review L4): the read comes before the run row
    /// exists, so a very long earlier run must not delay the start.
    var maxEvents = Self.maxEventsRead

    /// The most events read from the earlier run at a start (review L4).
    static let maxEventsRead = 20_000
    /// Reads the rules' events of a run; a test injects a failure. Nil: the database.
    var readEvents: (@Sendable (RunID) async throws(AviaryError) -> [Event])?

    func candidate(projectId: String, agentId: String, sizeRange: ClosedRange<Int>) async
        -> ContextApplyChoice?
    {
        guard let source = await newestCompleted(projectId: projectId, agentId: agentId) else {
            return nil
        }
        let events: [Event]
        do {
            if let readEvents {
                events = try await readEvents(source.id)
            } else {
                events = try await LiveAdvice.ruleEvents(source.id, database, max: maxEvents)
            }
        } catch {
            return nil
        }
        // As at the act mark (review F3): a cut list is not acted on.
        guard events.count < maxEvents else { return nil }
        // Ruling B6: the rules alone, whatever `auto.provider` says.
        // The level is the new run's (the coordinator asks only at `apply`): an earlier run
        // that was started at `off` or `suggest` still gives its numbers.
        var settings = LiveAdvice.settings(of: source, sizeRange: sizeRange)
        settings.level = .apply
        if let found = ContextAdvice.applyCandidate(events: events, settings: settings) {
            return ContextApplyChoice(
                suggestion: found.suggestion, tokens: found.tokens, sourceRun: source.id)
        }
        return await keptSize(of: source.id, sizeRange: sizeRange)
    }

    /// Review M2: an earlier run that started with an applied size and no longer compacts
    /// often gives no new size, so the size it ran well with is applied again: the same
    /// suggestion id, the same size, inside `sizeRange`. A record that was undone, or a run
    /// with no applied record, gives nothing.
    private func keptSize(of source: RunID, sizeRange: ClosedRange<Int>) async
        -> ContextApplyChoice?
    {
        let appliedRecords = (try? await ledger.records(source))?.filter {
            $0.signals.contains { $0.name == .appliedSize }
        }
        guard let appliedRecords, !appliedRecords.contains(where: { $0.choice == .undone }),
            let record = appliedRecords.first(where: { $0.choice == .applied }),
            !record.suggestionId.isDaemonAct,
            let value = record.signals.first(where: { $0.name == .appliedSize })?.value,
            let tokens = Int(exactly: value), sizeRange.contains(tokens)
        else { return nil }
        let suggestion = ContextSuggestion(
            id: record.suggestionId, signals: record.signals.filter { $0.name != .appliedSize },
            action: .setContextSize(tokens))
        return ContextApplyChoice(suggestion: suggestion, tokens: tokens, sourceRun: source)
    }

    func recordApplied(_ choice: ContextApplyChoice, run: RunID) async {
        let database = database
        let time = now()
        _ = await ledger.recordApplied(
            run: run, suggestion: choice.suggestion, tokens: choice.tokens, at: time
        ) { (step: AdvisorStep) async throws(AviaryError) in
            try await LiveAdvice.appendStep(step, run: run, at: time, database)
        }
    }

    /// Ruling B1: the newest run of the project and agent whose state is `completed`. A run
    /// id is a ULID, so the id order is the time order.
    private func newestCompleted(projectId: String, agentId: String) async -> Run? {
        let found = try? await database.read { db in
            try Run.fetchOne(
                db,
                sql: "SELECT * FROM runs WHERE projectId = ? AND agentId = ? AND state = ? "
                    + "ORDER BY id DESC LIMIT 1",
                arguments: [projectId, agentId, RunState.completed.rawValue])
        }
        guard let run = found ?? nil, run.projectId == projectId, run.agentId == agentId,
            run.state == .completed
        else { return nil }
        return run
    }
}
