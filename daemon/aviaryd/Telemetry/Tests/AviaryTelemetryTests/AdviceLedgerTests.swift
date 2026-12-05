import AviaryKit
import Foundation
import Testing

@testable import AviaryTelemetry

/// The bounds of a client's advice report (amendment C45), in a temporary folder.
@Suite struct AdviceLedgerTests {
    private let run = RunID(generator: ULIDGenerator())
    private let warn = ContextSuggestion(
        id: .passedWarnMark, signals: [AdviceSignal(.usedTokens, 80)], action: .compactNow)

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

    private func report(
        _ ledger: AdviceLedger, _ written: Written, _ result: AdviceResult,
        id: SuggestionID = .passedWarnMark, domain: AdviceDomain = .context,
        suggestion: ContextSuggestion? = nil
    ) async throws(AviaryError) -> Bool {
        try await ledger.report(
            run: run, suggestionId: id, domain: domain, result: result,
            suggestion: suggestion ?? warn, at: 7
        ) { step in written.add(step) }
    }

    /// Negative: a client may not report `applied`, `undone` or `fellBack`.
    @Test func hostOnlyResultsAreRefused() async throws {
        let url = folder()
        defer { try? FileManager.default.removeItem(at: url) }
        let ledger = AdviceLedger(folder: url)
        let written = Written()
        #expect(try await report(ledger, written, .shown))
        for result in [AdviceResult.applied, .undone, .fellBack] {
            await #expect(throws: AviaryError.self) {
                try await report(ledger, written, result)
            }
        }
        #expect(written.all.count == 1)
        #expect(try await ledger.records(run).first?.choice == nil)
    }

    /// Negative (amendment C47): `passedActMark` names the daemon's own act; a client may not
    /// report it with any result, even with a suggestion of that id in hand.
    @Test func passedActMarkFromAClientIsRefused() async throws {
        let url = folder()
        defer { try? FileManager.default.removeItem(at: url) }
        let ledger = AdviceLedger(folder: url)
        let written = Written()
        let act = ContextSuggestion(id: .passedActMark, signals: [AdviceSignal(.actAt, 90)])
        for result in AdviceResult.allCases {
            await #expect(throws: AviaryError.self) {
                try await report(ledger, written, result, id: .passedActMark, suggestion: act)
            }
        }
        #expect(written.all.isEmpty)
        #expect(try await ledger.records(run).isEmpty)
    }

    /// Negative: the domain must be the suggestion's.
    @Test func aWrongDomainIsRefused() async throws {
        let url = folder()
        defer { try? FileManager.default.removeItem(at: url) }
        let ledger = AdviceLedger(folder: url)
        let written = Written()
        await #expect(throws: AviaryError.self) {
            try await report(ledger, written, .shown, domain: .memory)
        }
        #expect(written.all.isEmpty)
    }

    /// Negative: a second `shown` is accepted and ignored; one record, one event.
    @Test func aSecondShownIsIgnored() async throws {
        let url = folder()
        defer { try? FileManager.default.removeItem(at: url) }
        let ledger = AdviceLedger(folder: url)
        let written = Written()
        #expect(try await report(ledger, written, .shown))
        #expect(try await report(ledger, written, .shown) == false)
        #expect(written.all.count == 1)
        #expect(try await ledger.records(run).count == 1)
    }

    /// A run file that already holds `steps` steps and no records.
    private func preload(_ url: URL, steps: Int) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try Data("{\"records\":[],\"steps\":\(steps)}".utf8)
            .write(to: url.appendingPathComponent(run.rawValue + ".json"))
    }

    /// Negative: the 201st step is refused.
    @Test func theTwoHundredAndFirstStepIsRefused() async throws {
        let url = folder()
        defer { try? FileManager.default.removeItem(at: url) }
        try preload(url, steps: AdviceLedger.maxStepsPerRun - 1)
        let ledger = AdviceLedger(folder: url)
        let written = Written()
        #expect(try await report(ledger, written, .shown))
        await #expect(throws: AviaryError.self) {
            try await report(ledger, written, .accepted)
        }
        #expect(written.all.count == 1)
    }

    /// Review L2, negative: the first choice stays; a second one is accepted and ignored.
    @Test func aSecondChoiceIsIgnored() async throws {
        let url = folder()
        defer { try? FileManager.default.removeItem(at: url) }
        let ledger = AdviceLedger(folder: url)
        let written = Written()
        #expect(try await report(ledger, written, .shown))
        #expect(try await report(ledger, written, .dismissed))
        #expect(try await report(ledger, written, .accepted) == false)
        #expect(written.all.count == 2)
        #expect(try await ledger.records(run).first?.choice == .dismissed)
    }

    /// Review L1, negative: when the save keeps failing, the count in memory still holds the
    /// cap, so events cannot grow past it.
    @Test func aFailingSaveDoesNotLiftTheCap() async throws {
        let url = folder()
        defer { try? FileManager.default.removeItem(at: url) }
        try preload(url, steps: AdviceLedger.maxStepsPerRun - 1)
        let ledger = AdviceLedger(folder: url)
        let written = Written()
        // Read the file, then make the folder unwritable by putting a file in its place.
        #expect(try await ledger.records(run).isEmpty)
        try FileManager.default.removeItem(at: url)
        try Data("x".utf8).write(to: url)
        await #expect(throws: AviaryError.self) { try await report(ledger, written, .shown) }
        #expect(written.all.count == 1)
        for id in SuggestionID.allCases where id != .passedWarnMark {
            let suggestion = ContextSuggestion(id: id, signals: [])
            await #expect(throws: AviaryError.self) {
                try await report(ledger, written, .shown, id: id, suggestion: suggestion)
            }
        }
        #expect(written.all.count == 1)
    }

    /// Review H1, negative: 300 calls at once on one run keep one `shown` and one choice per
    /// suggestion, and the cap.
    @Test func concurrentCallsKeepTheBounds() async throws {
        let url = folder()
        defer { try? FileManager.default.removeItem(at: url) }
        try preload(url, steps: AdviceLedger.maxStepsPerRun - 8)
        let ledger = AdviceLedger(folder: url)
        let written = Written()
        let run = run
        await withTaskGroup(of: Void.self) { group in
            for index in 0..<300 {
                let id = SuggestionID.allCases[index % SuggestionID.allCases.count]
                let result: AdviceResult = [.shown, .accepted, .dismissed][index % 3]
                group.addTask {
                    _ = try? await ledger.report(
                        run: run, suggestionId: id, domain: id.domain, result: result,
                        suggestion: ContextSuggestion(id: id, signals: []), at: 1
                    ) { step in
                        await Task.yield()
                        written.add(step)
                    }
                }
            }
        }
        let steps = written.all
        #expect(steps.count <= 8)
        for id in SuggestionID.allCases {
            #expect(steps.filter { $0.suggestionId == id && $0.result == .shown }.count <= 1)
            #expect(steps.filter { $0.suggestionId == id && $0.result != .shown }.count <= 1)
        }
        let records = try await ledger.records(run)
        #expect(Set(records.map(\.suggestionId)).count == records.count)
        #expect(records.count == steps.filter { $0.result == .shown }.count)
        let saved = try JSONDecoder().decode(
            AdviceLedger.RunFile.self,
            from: Data(contentsOf: url.appendingPathComponent(run.rawValue + ".json")))
        #expect(saved.steps == AdviceLedger.maxStepsPerRun - 8 + steps.count)
    }

    /// Review H1 and M3, negative: a `forget` that comes while a report waits on its event
    /// wins: no file and no record afterwards, and no later step.
    @Test func forgetDuringAReportWins() async throws {
        let url = folder()
        defer { try? FileManager.default.removeItem(at: url) }
        let ledger = AdviceLedger(folder: url)
        let written = Written()
        let gate = Gate()
        let run = run
        let warn = warn
        let reporting = Task {
            try await ledger.report(
                run: run, suggestionId: .passedWarnMark, domain: .context, result: .shown,
                suggestion: warn, at: 1
            ) { step in
                await gate.enter()
                written.add(step)
            }
        }
        await gate.waitUntilEntered()
        let forgetting = Task { try await ledger.forget(run) }
        // Give the forget every chance to run first; no clock is involved.
        for _ in 0..<1000 { await Task.yield() }
        await gate.open()
        _ = try? await reporting.value
        try await forgetting.value
        #expect(
            !FileManager.default.fileExists(
                atPath: url.appendingPathComponent(run.rawValue + ".json").path))
        #expect(try await ledger.records(run).isEmpty)
        await #expect(throws: AviaryError.self) { try await report(ledger, written, .shown) }
    }

    /// Holds a write until the test opens it.
    private actor Gate {
        private var entered = false
        private var opened = false
        private var enterWaiters: [CheckedContinuation<Void, Never>] = []
        private var openWaiters: [CheckedContinuation<Void, Never>] = []

        func enter() async {
            entered = true
            for waiter in enterWaiters { waiter.resume() }
            enterWaiters = []
            if opened { return }
            await withCheckedContinuation { openWaiters.append($0) }
        }

        func waitUntilEntered() async {
            if entered { return }
            await withCheckedContinuation { enterWaiters.append($0) }
        }

        func open() {
            opened = true
            for waiter in openWaiters { waiter.resume() }
            openWaiters = []
        }
    }

    /// Negative: a choice needs a prior `shown`, and `shown` needs the rules' suggestion.
    @Test func aChoiceBeforeShownAndAShownTheRulesDoNotGiveAreRefused() async throws {
        let url = folder()
        defer { try? FileManager.default.removeItem(at: url) }
        let ledger = AdviceLedger(folder: url)
        let written = Written()
        await #expect(throws: AviaryError.self) {
            try await report(ledger, written, .accepted)
        }
        await #expect(throws: AviaryError.self) {
            try await ledger.report(
                run: run, suggestionId: .lowCacheReuse, domain: .context, result: .shown,
                suggestion: nil, at: 1
            ) { step in written.add(step) }
        }
        #expect(written.all.isEmpty)
    }

    @Test func aFailedWriteStoresNothing() async throws {
        let url = folder()
        defer { try? FileManager.default.removeItem(at: url) }
        let ledger = AdviceLedger(folder: url)
        await #expect(throws: AviaryError.self) {
            try await ledger.report(
                run: run, suggestionId: .passedWarnMark, domain: .context, result: .shown,
                suggestion: warn, at: 1
            ) { (_: AdvisorStep) async throws(AviaryError) in
                throw AviaryError(.internal, message: "no")
            }
        }
        #expect(try await ledger.records(run).isEmpty)
    }

    @Test func theChoiceOutcomeAndForget() async throws {
        let url = folder()
        defer { try? FileManager.default.removeItem(at: url) }
        let ledger = AdviceLedger(folder: url)
        let written = Written()
        _ = try await report(ledger, written, .shown)
        _ = try await report(ledger, written, .accepted)
        try await ledger.setOutcome(
            run, AdviceOutcome(endState: .completed, peakContextTokens: 80, compactions: 1))
        let records = try await ledger.records(run)
        #expect(records.first?.choice == .accepted)
        #expect(records.first?.outcome?.compactions == 1)
        #expect(await ledger.runs() == [run])
        let attributes = try FileManager.default.attributesOfItem(
            atPath: url.appendingPathComponent(run.rawValue + ".json").path)
        #expect((attributes[.posixPermissions] as? Int) == 0o600)
        let lines = try AdviceLedger.jsonLines(records)
        #expect(lines.split(separator: "\n").count == 1)
        try await ledger.forget(run)
        #expect(try await ledger.records(run).isEmpty)
        #expect(await ledger.runs().isEmpty)
    }

    // MARK: The daemon's act at the act mark (amendment C47)

    private final class Acts: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func add() { lock.withLock { count += 1 } }
        var all: Int { lock.withLock { count } }
    }

    private func recordAct(
        _ ledger: AdviceLedger, _ written: Written, _ acts: Acts, _ result: AdviceResult
    ) async -> AdviceResult? {
        await ledger.recordAct(
            run: run, signals: [AdviceSignal(.actAt, 90)], at: 9,
            act: {
                acts.add()
                return result
            },
            write: { step in written.add(step) })
    }

    @Test func theActIsRecordedAsAppliedOrFellBack() async throws {
        let url = folder()
        defer { try? FileManager.default.removeItem(at: url) }
        let ledger = AdviceLedger(folder: url)
        let written = Written()
        let acts = Acts()
        #expect(await recordAct(ledger, written, acts, .applied) == .applied)
        // Any other result of the act is a held-back act.
        #expect(await recordAct(ledger, written, acts, .shown) == .fellBack)
        #expect(acts.all == 2)
        #expect(written.all.map(\.result) == [.applied, .fellBack])
        #expect(written.all.allSatisfy { $0.suggestionId == .passedActMark })
        let records = try await ledger.records(run)
        #expect(records.map(\.choice) == [.applied, .fellBack])
    }

    /// Negative: at the cap of 200 the daemon does not act at all.
    @Test func atTheCapTheDaemonDoesNotAct() async throws {
        let url = folder()
        defer { try? FileManager.default.removeItem(at: url) }
        try preload(url, steps: AdviceLedger.maxStepsPerRun - 1)
        let ledger = AdviceLedger(folder: url)
        let written = Written()
        let acts = Acts()
        #expect(await recordAct(ledger, written, acts, .applied) == .applied)
        #expect(await recordAct(ledger, written, acts, .applied) == nil)
        // A client's step is refused at the cap too.
        await #expect(throws: AviaryError.self) {
            try await report(ledger, written, .shown)
        }
        #expect(acts.all == 1)
        #expect(written.all.count == 1)
    }

    /// Negative: a forgotten run is not acted on.
    @Test func aForgottenRunIsNotActedOn() async throws {
        let url = folder()
        defer { try? FileManager.default.removeItem(at: url) }
        let ledger = AdviceLedger(folder: url)
        let written = Written()
        let acts = Acts()
        try await ledger.forget(run)
        #expect(await recordAct(ledger, written, acts, .applied) == nil)
        #expect(acts.all == 0)
        #expect(written.all.isEmpty)
    }
}
