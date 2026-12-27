import Foundation
import Testing

@testable import AviaryKit

// Points of the record contract that two verifiers answered differently until a vector decided
// them: the origin of a marker, a record that lost its bytes, a loss with no name, and the gap of
// a run that started again.

extension LogVerifierTests {
    /// Every trace of the chain taken away, as in a run made before the local log.
    static func unchained(_ records: [LogVerifier.Record]) -> [LogVerifier.Record] {
        records.map {
            var columns = $0.columns
            columns?.hash = nil
            columns?.prevHash = nil
            return LogVerifier.Record(bytes: nil, hash: nil, columns: columns)
        }
    }

    /// A marker has the origin `host.vm`. Another one is `columns`, and it is no
    /// marker: a start is missing, a heartbeat fills no gap.
    @Test(arguments: [1, 3, 5])
    func aMarkerOfAnotherOriginIsNone(place: Int) throws {
        var events = Self.cleanEvents()
        events[place - 1].source = .hostGateway
        let faults = LogVerifier.verify(try finished(try Self.chain(events))).faults
        let more: [LogFaultKind] =
            switch place {
            case 1: [.noStart]
            case 5: [.notEnded]
            default: []
            }
        #expect(faults.map(\.kind) == [.columns] + more)
        #expect(faults.first?.seq == Int64(place))
    }

    /// A `lifecycle` record with no marker may have any origin, and so may a marker that is not
    /// the host's: that one counts for nothing anyway.
    @Test func onlyAMarkerOfTheHostIsHeldToItsOrigin() throws {
        var events = Self.cleanEvents()
        events[1] = Self.event(2, at: 10, attrs: ["state": .string("running")])
        events[1].source = .hostGateway
        #expect(LogVerifier.verify(try finished(try Self.chain(events))).faults == [])
        events[1] = Self.event(2, at: 10, trust: .agent, attrs: ["marker": .string("start")])
        events[1].source = .agentHook
        #expect(LogVerifier.verify(try finished(try Self.chain(events))).faults == [])
    }

    /// A run is legacy only when nothing of a chain is there. One hash or one link that stayed
    /// says that the bytes were taken away.
    @Test func aRunThatLostItsBytesIsNotLegacy() throws {
        let chained = try Self.chain(Self.cleanEvents())
        let clean = Self.unchained(chained)
        #expect(LogVerifier.verify(try input(clean, seals: [])).legacy)

        let hashes = chained.map { LogVerifier.Record(bytes: nil, hash: $0.hash) }
        var oneHash = clean
        oneHash[2].hash = chained[2].hash
        var oneLink = clean
        oneLink[4].columns?.prevHash = chained[3].hash
        for records in [hashes, oneHash, oneLink] {
            let result = LogVerifier.verify(try input(records, seals: []))
            #expect(!result.legacy)
            #expect(result.faults.first { $0.kind == .hash }?.seq == 1)
            #expect(result.faults.first { $0.kind == .hash }?.count == 5)
        }
        // An entry that says legacy is then a lie too.
        let log = try Self.installLog([
            (
                "run-head", Self.run,
                ["runId": .string(Self.run), "eventCount": .number(5), "legacy": .bool(true)]
            )
        ])
        let result = LogVerifier.verify(try input(oneLink, seals: [], installLog: log))
        #expect(result.faults.map(\.kind).contains(.chainHead))
    }

    @Test func aLossWithNoNameIsCounted() throws {
        var events = Self.cleanEvents()
        events[1] = Self.event(2, at: 10, kind: .loss, attrs: ["count": .int(1)])
        events[2] = Self.event(3, at: 60, kind: .loss, attrs: ["what": .int(5)])
        let result = LogVerifier.verify(try finished(try Self.chain(events)))
        #expect(result.lossCounts == ["": 2])
        #expect(result.faults == [])
    }

    /// The gap of a live run counts from its last marker, also when the run ended before and a
    /// new start marker followed. After the end alone nothing counts.
    @Test func theGapHoldsAgainAfterANewStart() throws {
        func gaps(_ events: [Event], _ after: Int64) throws -> [LogFault] {
            LogVerifier.verify(
                try input(try Self.chain(events), live: true, now: Self.t0 + after * Self.second)
            ).faults
        }
        let ended = Self.cleanEvents()
        let starting = ended + [Self.event(6, at: 9_000, kind: .system)]
        #expect(try gaps(ended, 90_000) == [])
        #expect(try gaps(starting, 90_000) == [])
        let again =
            starting + [Self.marker(7, at: 9_010, "start"), Self.marker(8, at: 9_070, "heartbeat")]
        #expect(try gaps(again, 9_220) == [])
        let late = try gaps(again, 9_221)
        #expect(late.map(\.kind) == [.heartbeatGap])
        #expect(late.first?.seq == 8)
        #expect(try gaps(again + [Self.marker(9, at: 9_080, "end")], 90_000) == [])
    }
}
