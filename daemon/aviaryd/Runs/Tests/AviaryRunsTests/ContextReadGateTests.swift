import AviaryKit
import Foundation
import Testing

@testable import AviaryRuns

/// Rulings S6, S7, S9 of the context plan: the gate takes only the answer it waits for.
@Suite struct ContextReadGateTests {
    private func listed(_ request: Int) -> GuestControlMessage {
        .contextListed(ContextListed(request: request, status: .ok, files: []))
    }

    private func data(_ request: Int) -> GuestControlMessage {
        .contextData(
            ContextData(request: request, status: .ok, size: 0, data: [], truncated: false))
    }

    @Test func theRightAnswerEndsTheRequest() throws {
        var gate = ContextReadGate()
        let v15 = gate.begin(.list)
        let first = try #require(v15)
        let v1 = gate.take(listed(first))
        #expect(v1 == .accepted)
        #expect(gate.pending == nil)
        let v16 = gate.begin(.read)
        let second = try #require(v16)
        #expect(second > first)
        let v2 = gate.take(data(second))
        #expect(v2 == .accepted)
    }

    /// Security negative test: an answer with another number is dropped and the request waits.
    @Test func anAnswerWithAnotherNumberIsDropped() throws {
        var gate = ContextReadGate()
        let v17 = gate.begin(.list)
        let number = try #require(v17)
        guard case .dropped(let why) = gate.take(listed(number + 1)) else {
            Issue.record("accepted another number")
            return
        }
        #expect(why.contains("another request number"))
        #expect(gate.pending?.request == number)
        let v3 = gate.take(listed(number))
        #expect(v3 == .accepted)
    }

    /// Security negative test: a `contextData` for a list request is dropped, and the other way.
    @Test func anAnswerOfTheWrongKindIsDropped() throws {
        var gate = ContextReadGate()
        let v18 = gate.begin(.list)
        let list = try #require(v18)
        let v4 = gate.take(data(list))
        #expect(v4 != .accepted)
        #expect(gate.pending?.kind == .list)
        gate.cancel()
        let v19 = gate.begin(.read)
        let read = try #require(v19)
        let v5 = gate.take(listed(read))
        #expect(v5 != .accepted)
        #expect(gate.pending?.kind == .read)
    }

    /// Security negative test: an answer while nothing is pending is dropped.
    @Test func anUnaskedAnswerIsDropped() {
        var gate = ContextReadGate()
        guard case .dropped(let why) = gate.take(listed(1)) else {
            Issue.record("accepted an unasked answer")
            return
        }
        #expect(why.contains("no request was pending"))
        let v6 = gate.take(.ready)
        #expect(v6 != .accepted)
    }

    /// Security negative test: once a request is over, its late answer is dropped, also after
    /// the next request has begun.
    @Test func aLateAnswerIsDropped() throws {
        var gate = ContextReadGate()
        let v20 = gate.begin(.list)
        let first = try #require(v20)
        let v7 = gate.take(listed(first))
        #expect(v7 == .accepted)
        let v8 = gate.take(listed(first))
        #expect(v8 != .accepted)
        let v21 = gate.begin(.list)
        let second = try #require(v21)
        let v9 = gate.take(listed(first))
        #expect(v9 != .accepted)
        let v10 = gate.take(listed(second))
        #expect(v10 == .accepted)
    }

    /// The time limit ends the request; the answer that comes after it is dropped. An expiry
    /// of an earlier request does not end a later one.
    @Test func theTimeLimitEndsTheRequest() throws {
        #expect(ContextReadGate.limit == .seconds(10))
        var gate = ContextReadGate()
        let v22 = gate.begin(.read)
        let first = try #require(v22)
        let v11 = gate.expire(first)
        #expect(v11)
        #expect(gate.pending == nil)
        let v12 = gate.take(data(first))
        #expect(v12 != .accepted)
        let v23 = gate.begin(.read)
        let second = try #require(v23)
        let v26 = gate.expire(first)
        #expect(!v26)
        #expect(gate.pending?.request == second)
    }

    /// One request per run: a second one while the first is pending is refused.
    @Test func aSecondRequestWhilePendingIsRefused() throws {
        var gate = ContextReadGate()
        let v24 = gate.begin(.list)
        let first = try #require(v24)
        let v13 = gate.begin(.list)
        #expect(v13 == nil)
        let v14 = gate.begin(.read)
        #expect(v14 == nil)
        #expect(gate.pending?.request == first)
    }

    /// The dropped lines hold nothing from the guest.
    @Test func noDroppedLineQuotesTheGuest() throws {
        var gate = ContextReadGate()
        let v25 = gate.begin(.list)
        let number = try #require(v25)
        let evil = GuestControlMessage.contextListed(
            ContextListed(
                request: number + 7, status: .ok,
                files: [ContextListedFile(name: "\u{1B}[31mEVIL", size: 1)]))
        guard case .dropped(let why) = gate.take(evil) else {
            Issue.record("accepted")
            return
        }
        #expect(!why.contains("EVIL"))
        #expect(!why.contains("\(number + 7)"))
    }
}
