import Foundation
import XCTest

@testable import AviaryKit

/// Rulings A2 to A4 of `context-stage4-plan.md`: the prompt, the answer check and the order,
/// and the types of protocol 23.
final class AdviceRankingTests: XCTestCase {
    private let two = [
        ContextSuggestion(
            id: .fixedOverhead,
            signals: [AdviceSignal(.fixedPercent, 45), AdviceSignal(.requests, 5)]),
        ContextSuggestion(id: .passedWarnMark, signals: [AdviceSignal(.usedPercent, 81)]),
    ]

    func testThePromptHoldsTheIdsAndSignals() throws {
        let prompt = try XCTUnwrap(AdviceRanking.prompt(two))
        XCTAssertTrue(prompt.hasPrefix(AdviceRanking.instruction))
        XCTAssertTrue(prompt.contains("- fixedOverhead: fixedPercent=45, requests=5"))
        XCTAssertTrue(prompt.contains("- passedWarnMark: usedPercent=81"))
    }

    /// Security negative test (ruling A3): after the fixed instruction the prompt holds only
    /// suggestion ids, signal names, digits and the fixed punctuation of a line.
    func testThePromptHoldsNoOtherText() throws {
        let all = SuggestionID.allCases.filter { !$0.isDaemonAct }.map { id in
            ContextSuggestion(
                id: id,
                signals: AdviceSignalName.allCases.enumerated().map {
                    AdviceSignal($0.element, Int64($0.offset) * 1_000_003 - 7)
                })
        }
        let prompt = try XCTUnwrap(AdviceRanking.prompt(Array(all.prefix(3))))
        let rest = String(prompt.dropFirst(AdviceRanking.instruction.count))
        let ids = Set(SuggestionID.allCases.map(\.rawValue))
        let names = Set(AdviceSignalName.allCases.map(\.rawValue))
        for line in rest.split(separator: "\n") {
            XCTAssertTrue(line.hasPrefix("- "), String(line))
            let body = line.dropFirst(2)
            let parts = body.split(separator: ":", maxSplits: 1)
            XCTAssertTrue(ids.contains(String(parts[0])), String(line))
            guard parts.count == 2 else { continue }
            for pair in parts[1].split(separator: ",") {
                let kv = pair.trimmingCharacters(in: .whitespaces).split(separator: "=")
                XCTAssertEqual(kv.count, 2, String(line))
                XCTAssertTrue(names.contains(String(kv[0])), String(line))
                XCTAssertNotNil(Int64(String(kv[1])), String(line))
            }
        }
        // The instruction itself is the fixed constant: no number of a run.
        XCTAssertNil(AdviceRanking.instruction.rangeOfCharacter(from: .decimalDigits))
    }

    /// Security negative test (ruling A3): a prompt over 2000 bytes is not made.
    func testAPromptOverTheLimitIsNil() {
        let signals = (0..<200).map { _ in AdviceSignal(.peakTokens, Int64.max) }
        let long = [ContextSuggestion(id: .fixedOverhead, signals: signals)] + two
        XCTAssertNil(AdviceRanking.prompt(long))
        // The bound itself: a prompt of exactly 2000 bytes is made, 2001 bytes is not.
        var found = false
        for count in 0..<200 where !found {
            for digits in 1...17 {
                let last = Int64(String(repeating: "1", count: digits))!
                let signals =
                    Array(repeating: AdviceSignal(.peakTokens, 0), count: count)
                    + [AdviceSignal(.usedTokens, last)]
                let suggestion = [ContextSuggestion(id: .fixedOverhead, signals: signals)]
                let bytes =
                    AdviceRanking.instruction.utf8.count + 1 + "- fixedOverhead: ".utf8.count
                    + signals.map { "\($0.name.rawValue)=\($0.value)" }
                    .joined(separator: ", ").utf8.count
                guard bytes == AdviceRanking.maxPromptBytes else { continue }
                XCTAssertEqual(AdviceRanking.prompt(suggestion)?.utf8.count, 2000)
                let over =
                    Array(repeating: AdviceSignal(.peakTokens, 0), count: count)
                    + [AdviceSignal(.usedTokens, last * 10 + 1)]
                XCTAssertNil(
                    AdviceRanking.prompt([ContextSuggestion(id: .fixedOverhead, signals: over)]))
                found = true
                break
            }
        }
        XCTAssertTrue(found)
    }

    /// Security negative test: a daemon act never goes into a prompt.
    func testADaemonActMakesNoPrompt() {
        XCTAssertNil(
            AdviceRanking.prompt(two + [ContextSuggestion(id: .passedActMark, signals: [])]))
    }

    func testPickUsesOnlyAnIdOfTheList() {
        let ids: [SuggestionID] = [.fixedOverhead, .passedWarnMark]
        XCTAssertEqual(AdviceRanking.pick(answer: "passedWarnMark", among: ids), .passedWarnMark)
        XCTAssertEqual(AdviceRanking.pick(answer: " fixedOverhead\n", among: ids), .fixedOverhead)
    }

    /// Security negative tests (ruling A4): an id outside the list, `none`, an empty answer, a
    /// daemon act, another case and free text are not used.
    func testPickRefusesEverythingElse() {
        let ids: [SuggestionID] = [.fixedOverhead, .passedWarnMark]
        for answer in [
            "lowCacheReuse", "none", "", "   ", "passedActMark", "PASSEDWARNMARK",
            "passedWarnMark fixedOverhead", "passedWarnMark.", "rm -rf /",
        ] {
            XCTAssertNil(AdviceRanking.pick(answer: answer, among: ids), answer)
        }
        // A daemon act is refused even when the list names it.
        XCTAssertNil(
            AdviceRanking.pick(answer: "passedActMark", among: [.passedActMark, .fixedOverhead]))
    }

    func testTheOrderMovesOnlyThePick() {
        let ids: [SuggestionID] = [.fixedOverhead, .compactsOften, .passedWarnMark]
        XCTAssertEqual(
            AdviceRanking.order(ids, first: .passedWarnMark),
            [.passedWarnMark, .fixedOverhead, .compactsOften])
        XCTAssertEqual(AdviceRanking.order(ids, first: nil), ids)
        // Negative: an id not in the list does not enter the order.
        XCTAssertEqual(AdviceRanking.order(ids, first: .lowCacheReuse), ids)
    }

    func testTheProtocol23TypesRoundTrip() throws {
        let rank = RankAdviceReply(
            order: [.passedWarnMark, .fixedOverhead], provider: .localModel, fellBack: true)
        XCTAssertEqual(
            try XPCEnvelope.decode(RankAdviceReply.self, from: XPCEnvelope.encode(rank)), rank)
        let undo = UndoAdviceRequest(runId: "run_1", suggestionId: .compactsOften, domain: .context)
        XCTAssertEqual(
            try XPCEnvelope.decode(UndoAdviceRequest.self, from: XPCEnvelope.encode(undo)), undo)
        // Negative: an unknown id in an order does not decode.
        let text = String(data: try XPCEnvelope.encode(rank), encoding: .utf8)!
            .replacingOccurrences(of: "passedWarnMark", with: "other")
        XCTAssertThrowsError(try XPCEnvelope.decode(RankAdviceReply.self, from: Data(text.utf8)))
    }

    func testBothCallsRoundTripOverXPC() async throws {
        let daemon = FakeDaemon()
        let listener = try DaemonListener(target: .anonymous, policy: .debug()) { daemon }
        listener.resume()
        let connection = DaemonConnection(endpoint: listener.endpoint, policy: .debug())
        defer {
            connection.close()
            listener.invalidate()
        }
        let rank = try await connection.rankAdvice(RankAdviceRequest(runId: "run_1"))
        XCTAssertEqual(rank.order, [.passedWarnMark, .fixedOverhead])
        XCTAssertEqual(rank.provider, .localModel)
        do {
            _ = try await connection.undoAdvice(
                UndoAdviceRequest(runId: "run_1", suggestionId: .compactsOften, domain: .context))
            XCTFail("undo answered")
        } catch let error as AviaryError {
            XCTAssertEqual(error.code, .invalidState)
        }
    }
}
