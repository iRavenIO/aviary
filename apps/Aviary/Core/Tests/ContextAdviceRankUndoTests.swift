import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

/// A daemon for the order and the undo; counts the calls and can fail them.
private actor RankDaemon: AdviceClient {
    private(set) var rankCalls = 0
    private(set) var undoRequests: [UndoAdviceRequest] = []
    var reply = RankAdviceReply(order: [], provider: .rules, fellBack: false)
    var failRank = false
    var undoOutcome: Result<Bool, AviaryError> = .success(true)

    func set(reply: RankAdviceReply) { self.reply = reply }
    func set(failRank: Bool) { self.failRank = failRank }
    func set(undo: Result<Bool, AviaryError>) { undoOutcome = undo }

    func reportAdviceStep(_ request: ReportAdviceStepRequest) async throws
        -> ReportAdviceStepReply
    { ReportAdviceStepReply(recorded: true) }

    func adviceRecords(_ request: AdviceRecordsRequest) async throws -> AdviceRecordsReply {
        AdviceRecordsReply(jsonLines: "")
    }

    func rankAdvice(_ request: RankAdviceRequest) async throws -> RankAdviceReply {
        rankCalls += 1
        if failRank { throw AviaryError(.internal, message: "no") }
        return reply
    }

    func undoAdvice(_ request: UndoAdviceRequest) async throws -> UndoAdviceReply {
        undoRequests.append(request)
        return UndoAdviceReply(undone: try undoOutcome.get())
    }
}

@MainActor
@Suite struct ContextAdviceRankUndoTests {
    private static let runId = RunID(rawValue: "run_01HZX3K5M7N9P2Q4R6S8T0V2W4")!

    private static func found(_ ids: [SuggestionID]) -> [ContextSuggestion] {
        ids.map { ContextSuggestion(id: $0, signals: []) }
    }

    private static func step(
        _ id: Int, _ suggestion: SuggestionID, _ result: AdviceResult
    ) -> Event {
        AdvisorStep(domain: .context, suggestionId: suggestion, result: result)
            .event(runId: runId, at: EpochMicroseconds(Double(id) * 1_000_000))
            .map { event in
                var e = event
                e.id = id
                return e
            }!
    }

    // MARK: Order

    @Test func orderFollowsTheReplyAndKeepsTheRestAfter() {
        let rules = Self.found([.passedWarnMark, .fixedOverhead, .compactsOften, .lowCacheReuse])
        let order: [SuggestionID] = [.compactsOften, .neverNearLimit, .passedWarnMark]
        let result = ContextSuggestionsModel.ordered(rules, by: order).map(\.id)
        #expect(result == [.compactsOften, .passedWarnMark, .fixedOverhead, .lowCacheReuse])
        #expect(ContextSuggestionsModel.ordered(rules, by: nil).map(\.id) == rules.map(\.id))
        #expect(ContextSuggestionsModel.ordered(rules, by: []).map(\.id) == rules.map(\.id))
    }

    @Test func rankIsAskedOncePerSetOfIds() async {
        let daemon = RankDaemon()
        await daemon.set(
            reply: RankAdviceReply(
                order: [.fixedOverhead, .passedWarnMark], provider: .localModel, fellBack: false))
        let model = ContextSuggestionsModel(runId: Self.runId.rawValue, client: daemon)
        let rules = Self.found([.passedWarnMark, .fixedOverhead])
        await model.rank(rules)
        await model.rank(rules.reversed())
        #expect(await daemon.rankCalls == 1)
        #expect(model.rows(rules).map(\.id) == [.fixedOverhead, .passedWarnMark])
        #expect(model.orderCaption == ContextSuggestionText.modelOrdered)
        await model.rank(Self.found([.passedWarnMark]))
        #expect(await daemon.rankCalls == 2)
        await model.rank([])
        #expect(await daemon.rankCalls == 2)
    }

    @Test func captionByProvider() async {
        let daemon = RankDaemon()
        let model = ContextSuggestionsModel(runId: Self.runId.rawValue, client: daemon)
        await daemon.set(
            reply: RankAdviceReply(order: [.fixedOverhead], provider: .rules, fellBack: false))
        await model.rank(Self.found([.fixedOverhead]))
        #expect(model.orderCaption == nil)
        await daemon.set(
            reply: RankAdviceReply(
                order: [.fixedOverhead, .passedWarnMark], provider: .localModel, fellBack: true))
        await model.rank(Self.found([.fixedOverhead, .passedWarnMark]))
        #expect(model.orderCaption == ContextSuggestionText.modelFellBack)
    }

    @Test func aFailedRankKeepsTheRulesOrderAndShowsNothing() async {
        let daemon = RankDaemon()
        await daemon.set(failRank: true)
        let model = ContextSuggestionsModel(runId: Self.runId.rawValue, client: daemon)
        let rules = Self.found([.passedWarnMark, .fixedOverhead])
        await model.rank(rules)
        #expect(model.ranking == nil)
        #expect(model.orderCaption == nil)
        #expect(model.reportNote == nil)
        #expect(model.rows(rules).map(\.id) == [.passedWarnMark, .fixedOverhead])
        let none = ContextSuggestionsModel(runId: Self.runId.rawValue, client: nil)
        await none.rank(rules)
        #expect(none.orderCaption == nil)
    }

    // MARK: Applied and undone

    @Test func appliedStateFromTheEvents() {
        let applied = Self.step(5, .compactsOften, .applied)
        #expect(
            ContextAppliedSize.read(events: [applied], startSize: "600000")
                == ContextAppliedSize(suggestionId: .compactsOften, size: 600_000, undone: false))
        #expect(ContextAppliedSize.read(events: [], startSize: "600000") == nil)
        #expect(ContextAppliedSize.read(events: [applied], startSize: "auto") == nil)
        #expect(ContextAppliedSize.read(events: [applied], startSize: nil) == nil)
        let shown = Self.step(4, .compactsOften, .shown)
        #expect(ContextAppliedSize.read(events: [shown], startSize: "600000") == nil)
    }

    /// Review M1: the daemon's act at the act mark is `applied` too, but it is not a size.
    @Test func theActAtTheActMarkIsNotAnAppliedSize() {
        let act = Self.step(9, .passedActMark, .applied)
        #expect(ContextAppliedSize.read(events: [act], startSize: "600000") == nil)
        let applied = Self.step(5, .compactsOften, .applied)
        #expect(
            ContextAppliedSize.read(events: [applied, act], startSize: "600000")
                == ContextAppliedSize(suggestionId: .compactsOften, size: 600_000, undone: false))
    }

    @Test func aLaterUndoneEventOfTheSameSuggestionMeansUndone() {
        let applied = Self.step(5, .compactsOften, .applied)
        let undone = Self.step(9, .compactsOften, .undone)
        let other = Self.step(10, .fixedOverhead, .undone)
        let early = Self.step(2, .compactsOften, .undone)
        #expect(
            ContextAppliedSize.read(events: [applied, undone], startSize: "600000")?.undone == true)
        #expect(
            ContextAppliedSize.read(events: [applied, other, early], startSize: "600000")?.undone
                == false)
    }

    @Test func undoAsksTheDaemonOnceAndThenIsUndone() async throws {
        let daemon = RankDaemon()
        let model = ContextSuggestionsModel(runId: Self.runId.rawValue, client: daemon)
        let applied = ContextAppliedSize(suggestionId: .compactsOften, size: 600_000, undone: false)
        await model.undo(applied)
        await model.undo(applied)
        let requests = await daemon.undoRequests
        #expect(
            requests == [
                UndoAdviceRequest(
                    runId: Self.runId.rawValue, suggestionId: .compactsOften, domain: .context)
            ])
        #expect(model.isUndone(applied))
        #expect(model.undoNote == nil)
    }

    @Test func aFailedUndoShowsTheDaemonsMessage() async {
        let daemon = RankDaemon()
        await daemon.set(undo: .failure(AviaryError(.invalidState, message: "The run has ended.")))
        let model = ContextSuggestionsModel(runId: Self.runId.rawValue, client: daemon)
        let applied = ContextAppliedSize(suggestionId: .compactsOften, size: 600_000, undone: false)
        await model.undo(applied)
        #expect(model.undoNote == "The run has ended.")
        #expect(!model.isUndone(applied))
        await daemon.set(undo: .success(false))
        await model.undo(applied)
        #expect(model.undoNote == ContextSuggestionText.undoNotDone)
        #expect(!model.isUndone(applied))
    }

    @Test func undoWithoutADaemonDoesNothing() async {
        let model = ContextSuggestionsModel(runId: Self.runId.rawValue, client: nil)
        let applied = ContextAppliedSize(suggestionId: .compactsOften, size: 600_000, undone: false)
        await model.undo(applied)
        #expect(!model.isUndone(applied))
        #expect(model.undoNote == nil)
    }

    @Test func theWordsAreFixed() {
        #expect(
            ContextSuggestionText.appliedLine(size: 600_000)
                == "Aviary set the context size of this run to 600K tokens, from the numbers of "
                + "the last completed run.")
    }
}
