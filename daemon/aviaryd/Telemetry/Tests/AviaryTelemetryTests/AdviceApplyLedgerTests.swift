import AviaryKit
import Foundation
import Testing

@testable import AviaryTelemetry

/// The ledger's record of a size the daemon applied at a run's start, and its undo (rulings B4
/// and B5 of `context-stage4-plan.md`), in a temporary folder.
@Suite struct AdviceApplyLedgerTests {
    private let run = RunID(generator: ULIDGenerator())
    private let often = ContextSuggestion(
        id: .compactsOften,
        signals: [AdviceSignal(.compactions, 2), AdviceSignal(.compactAt, 200_000)],
        action: .setContextSize(400_000))

    private final class Written: @unchecked Sendable {
        private let lock = NSLock()
        private var steps: [AdvisorStep] = []
        private var settings = 0
        var failSetting = false
        var failWrite = false
        func add(_ step: AdvisorStep) throws(AviaryError) {
            if lock.withLock({ failWrite }) { throw AviaryError(.internal, message: "no write") }
            lock.withLock { steps.append(step) }
        }
        func set() throws(AviaryError) {
            if lock.withLock({ failSetting }) {
                throw AviaryError(.configInvalid, message: "no save")
            }
            lock.withLock { settings += 1 }
        }
        var all: [AdvisorStep] { lock.withLock { steps } }
        var settingCount: Int { lock.withLock { settings } }
    }

    private func folder() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("aviary-advice-\(UUID().uuidString)", isDirectory: true)
    }

    private func apply(_ ledger: AdviceLedger, _ written: Written, run: RunID? = nil) async
        -> Bool
    {
        await ledger.recordApplied(
            run: run ?? self.run, suggestion: often, tokens: 400_000, at: 5
        ) { step throws(AviaryError) in try written.add(step) }
    }

    private func undo(
        _ ledger: AdviceLedger, _ written: Written, run: RunID? = nil,
        id: SuggestionID = .compactsOften
    ) async throws(AviaryError) -> Bool {
        try await ledger.recordUndo(
            run: run ?? self.run, suggestionId: id, domain: .context, at: 9,
            setting: { () throws(AviaryError) in try written.set() },
            write: { step throws(AviaryError) in try written.add(step) })
    }

    @Test func theAppliedSizeIsRecordedWithItsSignals() async throws {
        let url = folder()
        defer { try? FileManager.default.removeItem(at: url) }
        let ledger = AdviceLedger(folder: url)
        let written = Written()
        #expect(await apply(ledger, written))
        #expect(
            written.all == [
                AdvisorStep(domain: .context, suggestionId: .compactsOften, result: .applied)
            ])
        let record = try #require(try await ledger.records(run).first)
        #expect(record.choice == .applied)
        #expect(record.provider == .rules)
        #expect(record.candidate == 400_000)
        #expect(record.action == .setContextSize)
        #expect(record.signals.first { $0.name == .appliedSize }?.value == 400_000)
        #expect(record.signals.first { $0.name == .compactions }?.value == 2)
        // Negative: a second apply of the same suggestion in the run is not recorded.
        #expect(await apply(ledger, written) == false)
        #expect(try await ledger.records(run).count == 1)
    }

    /// The size was applied, so the record is kept (and can be undone) when the event cannot
    /// be written.
    @Test func aFailedEventStillKeepsTheRecord() async throws {
        let url = folder()
        defer { try? FileManager.default.removeItem(at: url) }
        let ledger = AdviceLedger(folder: url)
        let written = Written()
        written.failWrite = true
        #expect(await apply(ledger, written))
        #expect(try await ledger.records(run).first?.choice == .applied)
    }

    /// Negative: a client can never report `applied` or `undone`, also for an applied
    /// suggestion, and a client's choice does not change the applied record.
    @Test func aClientCannotReportAppliedOrUndone() async throws {
        let url = folder()
        defer { try? FileManager.default.removeItem(at: url) }
        let ledger = AdviceLedger(folder: url)
        let written = Written()
        #expect(await apply(ledger, written))
        for result in [AdviceResult.applied, .undone] {
            await #expect(throws: AviaryError.self) {
                try await ledger.report(
                    run: run, suggestionId: .compactsOften, domain: .context, result: result,
                    suggestion: often, at: 7
                ) { step throws(AviaryError) in try written.add(step) }
            }
        }
        for result in [AdviceResult.accepted, .dismissed, .shown] {
            let stored = try await ledger.report(
                run: run, suggestionId: .compactsOften, domain: .context, result: result,
                suggestion: often, at: 7
            ) { step throws(AviaryError) in try written.add(step) }
            #expect(stored == false, "\(result)")
        }
        #expect(written.all.count == 1)
        #expect(try await ledger.records(run).first?.choice == .applied)
    }

    @Test func undoSetsTheSettingThenRecordsUndoneOnce() async throws {
        let url = folder()
        defer { try? FileManager.default.removeItem(at: url) }
        let ledger = AdviceLedger(folder: url)
        let written = Written()
        #expect(await apply(ledger, written))
        #expect(try await undo(ledger, written))
        #expect(written.settingCount == 1)
        #expect(written.all.map(\.result) == [.applied, .undone])
        #expect(try await ledger.records(run).first?.choice == .undone)
        #expect(try await ledger.records(run).first?.choiceAt == 9)
        // Negative: a second undo changes nothing.
        #expect(try await undo(ledger, written) == false)
        #expect(written.settingCount == 1)
        #expect(written.all.count == 2)
        // The undone state is read back from the file by a new ledger.
        let again = AdviceLedger(folder: url)
        #expect(try await again.records(run).first?.choice == .undone)
    }

    /// Negative: a suggestion that was only shown, never shown, or applied in another run.
    @Test func undoOfASuggestionNotAppliedHereIsRefused() async throws {
        let url = folder()
        defer { try? FileManager.default.removeItem(at: url) }
        let ledger = AdviceLedger(folder: url)
        let written = Written()
        // Never applied, nothing at all.
        await #expect(throws: AviaryError.self) { try await undo(ledger, written) }
        // Shown and accepted by a client.
        _ = try await ledger.report(
            run: run, suggestionId: .compactsOften, domain: .context, result: .shown,
            suggestion: often, at: 7
        ) { step throws(AviaryError) in try written.add(step) }
        _ = try await ledger.report(
            run: run, suggestionId: .compactsOften, domain: .context, result: .accepted,
            suggestion: nil, at: 8
        ) { step throws(AviaryError) in try written.add(step) }
        await #expect(throws: AviaryError.self) { try await undo(ledger, written) }
        // Applied in another run: this run's undo is refused, the other's record stays.
        let other = RunID(generator: ULIDGenerator())
        #expect(await apply(ledger, written, run: other))
        let third = RunID(generator: ULIDGenerator())
        await #expect(throws: AviaryError.self) { try await undo(ledger, written, run: third) }
        #expect(try await ledger.records(other).first?.choice == .applied)
        #expect(written.settingCount == 0)
        #expect(!written.all.contains { $0.result == .undone })
    }

    /// Negative: the act at the act mark has the choice `applied` but is never undone here.
    @Test func theActAtTheActMarkCannotBeUndone() async throws {
        let url = folder()
        defer { try? FileManager.default.removeItem(at: url) }
        let ledger = AdviceLedger(folder: url)
        let written = Written()
        let result = await ledger.recordAct(
            run: run, signals: [AdviceSignal(.actAt, 90)], at: 3, act: { .applied },
            write: { step throws(AviaryError) in try written.add(step) })
        #expect(result == .applied)
        await #expect(throws: AviaryError.self) {
            try await undo(ledger, written, id: .passedActMark)
        }
        #expect(written.settingCount == 0)
        #expect(try await ledger.records(run).first?.choice == .applied)
    }

    /// Negative: when the setting cannot be written, the undo fails and nothing is recorded
    /// as undone; a later undo that can write it succeeds.
    @Test func aFailedSettingWriteRecordsNothing() async throws {
        let url = folder()
        defer { try? FileManager.default.removeItem(at: url) }
        let ledger = AdviceLedger(folder: url)
        let written = Written()
        #expect(await apply(ledger, written))
        written.failSetting = true
        await #expect(throws: AviaryError.self) { try await undo(ledger, written) }
        #expect(try await ledger.records(run).first?.choice == .applied)
        #expect(written.all.map(\.result) == [.applied])
        written.failSetting = false
        #expect(try await undo(ledger, written))
        #expect(try await ledger.records(run).first?.choice == .undone)
    }
}
