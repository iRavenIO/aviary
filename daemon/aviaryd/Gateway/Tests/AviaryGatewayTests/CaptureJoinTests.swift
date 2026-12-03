import Foundation
import Testing

@testable import AviaryGateway

/// The bounds of `CaptureJoin` with small limits, and with the real ones where they are cheap.
@Suite struct CaptureJoinTests {
    private func chunk(
        _ key: UInt64, _ part: String = "request-body", seq: Int, _ size: Int = 1,
        last: Bool = false, cut: Bool = false, byte: UInt8 = 7
    ) -> GatewayCapture {
        GatewayCapture(
            exchange: key, part: part, seq: seq, data: [UInt8](repeating: byte, count: size),
            last: last, cut: cut)
    }

    @Test func chunksJoinInOrderAndCutIsKept() {
        var join = CaptureJoin()
        join.add(chunk(1, seq: 0, byte: 1))
        join.add(chunk(1, seq: 1, byte: 2))
        join.add(chunk(1, seq: 2, last: true, cut: true, byte: 3))
        let taken = join.take(1)
        #expect(taken?.parts[.requestBody]?.bytes == Data([1, 2, 3]))
        #expect(taken?.parts[.requestBody]?.cut == true)
        #expect(join.openExchanges == 0)
        #expect(join.heldBytes == 3)
        join.release(3)
        #expect(join.heldBytes == 0)
    }

    @Test func anUnknownKeyAndAnUnfinishedPartGiveNothing() {
        var join = CaptureJoin()
        #expect(join.take(9) == nil)
        join.add(chunk(1, seq: 0))
        #expect(join.take(1) == nil)
        #expect(join.heldBytes == 0)
    }

    @Test func outOfOrderDuplicateAndLateChunksDropTheWholePart() {
        var join = CaptureJoin()
        join.add(chunk(1, seq: 1, last: true))
        join.add(chunk(2, seq: 0))
        join.add(chunk(2, seq: 0, last: true))
        join.add(chunk(3, seq: 0, last: true))
        join.add(chunk(3, seq: 1, last: true))
        join.add(chunk(4, seq: 0))
        join.add(chunk(4, seq: 2, last: true))
        // The part that was dropped stays dropped: a later well-formed chunk does not revive it.
        join.add(chunk(1, seq: 0, last: true))
        for key in UInt64(1)...4 { #expect(join.take(key) == nil, "key \(key)") }
        #expect(join.droppedParts == 4)
        #expect(join.heldBytes == 0)
    }

    @Test func aGoodPartSurvivesABadOneOfTheSameExchange() {
        var join = CaptureJoin()
        join.add(chunk(1, "request-body", seq: 3))
        join.add(chunk(1, "response-body", seq: 0, last: true))
        let taken = join.take(1)
        #expect(taken?.parts.keys.sorted { $0.rawValue < $1.rawValue } == [.responseBody])
    }

    @Test func aPartOverTheLimitIsDroppedAndItsBytesFreed() {
        var join = CaptureJoin(maxPartBytes: 10)
        join.add(chunk(1, seq: 0, 6))
        join.add(chunk(1, seq: 1, 5, last: true))
        #expect(join.take(1) == nil)
        #expect(join.droppedParts == 1 && join.heldBytes == 0)
        join.add(chunk(2, seq: 0, 5))
        join.add(chunk(2, seq: 1, 5, last: true))
        #expect(join.take(2)?.parts[.requestBody]?.bytes.count == 10)
    }

    @Test func theRealPartLimitIsOneMebibyte() {
        var join = CaptureJoin()
        for seq in 0..<4 { join.add(chunk(1, seq: seq, 256 << 10)) }
        join.add(chunk(1, seq: 4, 1, last: true))
        #expect(join.take(1) == nil)
        for seq in 0..<3 { join.add(chunk(2, seq: seq, 256 << 10)) }
        join.add(chunk(2, seq: 3, 256 << 10, last: true))
        #expect(join.take(2)?.parts[.requestBody]?.bytes.count == 1 << 20)
    }

    @Test func the33rdOpenExchangeDropsTheOldest() {
        var join = CaptureJoin()
        for key in UInt64(1)...33 { join.add(chunk(key, seq: 0, last: true)) }
        #expect(join.openExchanges == 32)
        #expect(join.droppedExchanges == 1)
        #expect(join.take(1) == nil)
        #expect(join.take(2) != nil)
        #expect(join.take(33) != nil)
    }

    @Test func theByteLimitDropsTheOldestOpenExchange() {
        var join = CaptureJoin(maxBytes: 10)
        join.add(chunk(1, seq: 0, 4, last: true))
        join.add(chunk(2, seq: 0, 4, last: true))
        join.add(chunk(3, seq: 0, 4, last: true))
        #expect(join.take(1) == nil)
        #expect(join.take(2) != nil)
        #expect(join.take(3) != nil)
        #expect(join.heldBytes == 8)
    }

    @Test func bytesWaitingToBeWrittenCountAgainstTheLimit() {
        var join = CaptureJoin(maxBytes: 10)
        join.add(chunk(1, seq: 0, 8, last: true))
        let taken = join.take(1)
        #expect(taken?.size == 8)
        // Nothing open to drop, and 8 + 4 is over: the new chunk is dropped, not stored.
        join.add(chunk(2, seq: 0, 4, last: true))
        #expect(join.take(2) == nil)
        join.release(8)
        join.add(chunk(3, seq: 0, 4, last: true))
        #expect(join.take(3) != nil)
    }

    @Test func aLoneExchangeThatCannotFitIsDropped() {
        var join = CaptureJoin(maxBytes: 5)
        join.add(chunk(1, seq: 0, 4))
        join.add(chunk(1, seq: 1, 4, last: true))
        #expect(join.take(1) == nil)
        #expect(join.heldBytes == 0)
    }

    @Test func clearDropsOpenExchangesButNotBytesAlreadyTaken() {
        var join = CaptureJoin()
        join.add(chunk(1, seq: 0, 3, last: true))
        let taken = join.take(1)
        join.add(chunk(2, seq: 0, 3, last: true))
        join.clear()
        #expect(join.take(2) == nil)
        #expect(join.heldBytes == taken?.size)
    }

    @Test func anUnknownPartNameIsIgnored() {
        var join = CaptureJoin()
        join.add(chunk(1, "trailers", seq: 0, last: true))
        #expect(join.openExchanges == 0)
    }
}
