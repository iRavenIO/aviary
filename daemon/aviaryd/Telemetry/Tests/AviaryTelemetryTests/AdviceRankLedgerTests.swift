import AviaryKit
import Foundation
import Testing

@testable import AviaryTelemetry

/// Review M3 of stage 4: the model call of `recordRank` runs outside the run's hold, so the
/// other calls of the same run never wait for the model. The model is a closure that waits
/// for the test; no sleep and no clock.
@Suite struct AdviceRankLedgerTests {
    private let run = RunID(generator: ULIDGenerator())

    /// The model: it says when it was entered, then waits until the test opens it.
    private actor Gate {
        private var entered = false
        private var enteredWaiter: CheckedContinuation<Void, Never>?
        private var open = false
        private var openWaiter: CheckedContinuation<Void, Never>?

        func enter() async {
            entered = true
            enteredWaiter?.resume()
            enteredWaiter = nil
            guard !open else { return }
            await withCheckedContinuation { openWaiter = $0 }
        }

        func waitEntered() async {
            guard !entered else { return }
            await withCheckedContinuation { enteredWaiter = $0 }
        }

        func letGo() {
            open = true
            openWaiter?.resume()
            openWaiter = nil
        }
    }

    private final class Written: @unchecked Sendable {
        private let lock = NSLock()
        private var steps: [AdvisorStep] = []
        func add(_ step: AdvisorStep) { lock.withLock { steps.append(step) } }
        var all: [AdvisorStep] { lock.withLock { steps } }
    }

    private func folder() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("aviary-advice-\(UUID().uuidString)", isDirectory: true)
    }

    private func startRank(_ ledger: AdviceLedger, _ gate: Gate, _ written: Written)
        -> Task<ModelRankStep?, Never>
    {
        let run = run
        return Task {
            await ledger.recordRank(
                run: run, at: 1,
                rank: {
                    await gate.enter()
                    return ModelRankStep(
                        modelVersion: "test", inputBytes: 10, durationMs: 1,
                        suggestionId: .compactsOften, used: true)
                },
                write: { step throws(AviaryError) in written.add(step) })
        }
    }

    @Test func anActAndAReportOfTheRunCompleteWhileTheModelIsAsked() async throws {
        let url = folder()
        defer { try? FileManager.default.removeItem(at: url) }
        let ledger = AdviceLedger(folder: url)
        let written = Written()
        let gate = Gate()
        let ranking = startRank(ledger, gate, written)
        await gate.waitEntered()
        // Negative: before the fix the model call kept the hold, and the calls below would
        // wait for it. The check comes first so the test fails rather than waits.
        let held = await ledger.holds(run)
        #expect(held == false)
        if !held {
            let acted = await ledger.recordAct(
                run: run, signals: [], at: 2, act: { .applied },
                write: { step throws(AviaryError) in written.add(step) })
            #expect(acted == .applied)
            let suggestion = ContextSuggestion(
                id: .compactsOften, signals: [AdviceSignal(.compactions, 3)])
            let reported = try await ledger.report(
                run: run, suggestionId: .compactsOften, domain: .context, result: .shown,
                suggestion: suggestion, at: 3,
                write: { step throws(AviaryError) in written.add(step) })
            #expect(reported)
        }
        await gate.letGo()
        let ranked = await ranking.value
        #expect(ranked?.used == true)
        // The model call, the act and the report each count one step.
        let results = written.all.map(\.result)
        #expect(results.count == 3)
        #expect(results.last == .shown)
        #expect(written.all.last?.provider == .localModel)
    }

    @Test func aRunForgottenWhileTheModelIsAskedGetsNoEvent() async throws {
        let url = folder()
        defer { try? FileManager.default.removeItem(at: url) }
        let ledger = AdviceLedger(folder: url)
        let written = Written()
        let gate = Gate()
        let ranking = startRank(ledger, gate, written)
        await gate.waitEntered()
        let held = await ledger.holds(run)
        #expect(held == false)
        if !held { try await ledger.forget(run) }
        await gate.letGo()
        #expect(await ranking.value == nil)
        #expect(written.all.isEmpty)
        #expect(
            !FileManager.default.fileExists(
                atPath: url.appendingPathComponent(run.rawValue + ".json").path))
    }

    /// The step is counted before the model is asked: a run at the cap does not call it.
    @Test func aRunAtTheCapDoesNotAskTheModel() async throws {
        let url = folder()
        defer { try? FileManager.default.removeItem(at: url) }
        let ledger = AdviceLedger(folder: url)
        let written = Written()
        for _ in 0..<AdviceLedger.maxStepsPerRun {
            _ = await ledger.recordAct(
                run: run, signals: [], at: 1, act: { .applied },
                write: { step throws(AviaryError) in written.add(step) })
        }
        let asked = Asked()
        let ranked = await ledger.recordRank(
            run: run, at: 2,
            rank: {
                asked.mark()
                return ModelRankStep(
                    modelVersion: "test", inputBytes: 1, durationMs: 1,
                    suggestionId: .compactsOften, used: true)
            },
            write: { step throws(AviaryError) in written.add(step) })
        #expect(ranked == nil)
        #expect(asked.count == 0)
    }

    private final class Asked: @unchecked Sendable {
        private let lock = NSLock()
        private var calls = 0
        func mark() { lock.withLock { calls += 1 } }
        var count: Int { lock.withLock { calls } }
    }
}
