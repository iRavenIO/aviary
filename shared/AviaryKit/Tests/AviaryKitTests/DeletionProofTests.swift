import Foundation
import Testing

@testable import AviaryKit

// What a deletion proves (record contract, section 11): a tombstone counts as proof only when a
// valid seal of the installation log reaches it. An honest one that no seal reaches yet, or that
// has the oldest form, is a warning by name. A handmade one is refused in a file.

extension LogVerifierTests {
    private static let unproven = "unproven-deletion"

    /// One entry in the oldest form (no `prev_hash` in the body) or the present one.
    private static func made(
        id: Int, link: String, oldest: Bool, kind: String = "tombstone",
        extra: [String: JSONValue] = [:]
    ) throws -> LogVerifier.InstallEntry {
        var entry = try handmade(id: id, kind: kind, prevHash: link, extra: extra)
        guard oldest, case .object(var members) = try CanonicalJSON.parseStrict(entry.body) else {
            return entry
        }
        members["prev_hash"] = nil
        entry.body = try CanonicalJSON.encode(.object(members))
        entry.hash = CanonicalEvent.hash(entry.body)
        return entry
    }

    private static func warned(_ result: LogVerification) -> [LogFault] {
        result.warnings.filter { $0.kind.rawValue == unproven }
    }

    /// Every way to put a handmade tombstone into an emptied export of a run that was not
    /// deleted: nine ids, three links, two forms, every place, alone and twice, with the column of
    /// the next entry changed to fit or not.
    @Test func aHandmadeTombstoneIsRefusedInEveryForm() throws {
        let records = try Self.chain(Self.cleanEvents())
        let log = try Self.installLog([
            ("key-made", nil, [:]), Self.headEntry("run-head", records), ("key-made", nil, [:]),
        ])
        let seals = [try seal(records, at: 5), try installSeal(log, at: 3)]
        let claim: [String: JSONValue] = [
            "chainHead": .string(records[4].hash!), "headSeq": .number(5),
        ]
        var tried = 0
        for id in [0, 1, 2, 3, 4, 5, 6, 7, 99] {
            let below = log.first { $0.id == id - 1 }?.hash ?? log[0].hash
            let links = [
                LogVerifier.installGenesis, below, "sha384:" + String(repeating: "a", count: 96),
            ]
            for link in links {
                for oldest in [false, true] {
                    for extra in [[:], claim] {
                        let one = try Self.made(id: id, link: link, oldest: oldest, extra: extra)
                        var fitted = log
                        for index in fitted.indices where fitted[index].id == id + 1 {
                            fitted[index].prevHash = one.hash
                        }
                        let without = log.filter { $0.id != id }
                        let sorted = (fitted.filter { $0.id != id } + [one]).sorted {
                            $0.id < $1.id
                        }
                        for lines in [
                            [one], [one, one], [one] + log, log + [one], [one] + without, sorted,
                            [one] + fitted, (log + [one, one]).sorted { $0.id < $1.id },
                        ] {
                            for kept in [seals, [seals[1]], []] {
                                let result = LogVerifier.verify(
                                    fileInput([], seals: kept, installLog: lines))
                                #expect(
                                    Self.faults(result).contains(.noStart),
                                    "id \(id) oldest \(oldest): \(result.faults)")
                                #expect(!result.deleted)
                                tried += 1
                            }
                        }
                    }
                }
            }
        }
        #expect(tried == 9 * 3 * 2 * 2 * 8 * 3)
    }

    /// A run deleted by the preview that wrote no link into a body, as its export file looks.
    private func oldest(
        tombstone: [String: JSONValue] = [:]
    ) throws -> (
        log: [LogVerifier.InstallEntry], seals: [Data], records: [LogVerifier.Record]
    ) {
        let records = try Self.chain(Self.cleanEvents())
        let log = try Self.installLog(
            [
                ("key-made", nil, [:]), Self.runHead(Self.run, count: 5),
                ("tombstone", Self.run, tombstone), ("key-made", nil, [:]), ("loss", nil, [:]),
            ], linkedFrom: 4)
        return (log, [try seal(records, at: 5), try installSeal(log, at: 5)], records)
    }

    @Test func aFileOfARunDeletedInTheOldestFormIsUnproven() throws {
        let (log, seals, _) = try oldest()
        let result = LogVerifier.verify(fileInput([], seals: seals, installLog: Array(log[1...])))
        #expect(result.faults == [])
        #expect(result.deleted)
        #expect(Self.warned(result).map(\.installId) == [3])
        // A seal over the tombstone itself binds it.
        let bound = LogVerifier.verify(
            fileInput(
                [], seals: [seals[0], try installSeal(log, at: 3)], installLog: Array(log[1...2])))
        #expect(bound.faults == [] && bound.deleted)
        #expect(Self.warned(bound).isEmpty)
    }

    /// The warning is all that such an entry can get. A line that is missing or does not link, or a
    /// head that disagrees with a kept seal, is a fault, and a changed body stays unproven.
    @Test func theOldestFormExcusesNothingMore() throws {
        let (log, seals, _) = try oldest()
        let gap = LogVerifier.verify(
            fileInput([], seals: seals, installLog: [log[1], log[2], log[4]]))
        #expect(Self.faults(gap).contains(.noStart) && !gap.deleted)
        var broken = Array(log[1...])
        broken[2].prevHash = LogVerifier.installGenesis
        let loose = LogVerifier.verify(fileInput([], seals: seals, installLog: broken))
        #expect(Self.faults(loose).contains(.noStart) && !loose.deleted)
        var changed = Array(log[1...])
        changed[1] = try Self.made(id: 3, link: log[1].hash, oldest: true)
        changed[2].prevHash = changed[1].hash
        let other = LogVerifier.verify(fileInput([], seals: seals, installLog: changed))
        #expect(Self.warned(other).count == 1)
        let wrong = try oldest(tombstone: [
            "chainHead": .string("sha384:" + String(repeating: "b", count: 96)),
            "headSeq": .number(5),
        ])
        let head = LogVerifier.verify(
            fileInput([], seals: wrong.seals, installLog: Array(wrong.log[1...])))
        #expect(Self.faults(head) == [.chainHead])
        // Where the records are, a tombstone that nothing binds has no say.
        let there = LogVerifier.verify(
            fileInput(wrong.records, seals: wrong.seals, installLog: Array(wrong.log[1...])))
        #expect(
            there.faults == [] && there.warnings == [] && !there.deleted,
            "\(there.faults) \(there.warnings)")
    }

    /// In the database: a tombstone above the last install seal is a warning that names the run,
    /// for the run itself and for a check of the whole log. The next seal ends it.
    @Test func aTombstoneNoSealReachesIsAWarningByName() throws {
        let records = try Self.chain(Self.cleanEvents())
        let log = try Self.installLog([
            ("key-made", nil, [:]), Self.headEntry("run-head", records),
            Self.headEntry("tombstone", records),
        ])
        let kept = try seal(records, at: 5)
        var input = try input(
            [], seals: [kept, try installSeal(log, at: 2)], installLog: log, existingRuns: [])
        input.deviceId = Self.device
        for run in [Self.run, ""] {
            input.runId = run
            if run.isEmpty { input.seals.removeFirst() }
            let warning = try #require(Self.warned(LogVerifier.verify(input)).first, "\(run)")
            #expect(warning.installId == 3)
            #expect(warning.detail.contains(Self.run))
            #expect(warning.detail.contains("no seal"))
        }
        input.runId = Self.run
        input.seals = [kept, try installSeal(log, at: 2)]
        let result = LogVerifier.verify(input)
        #expect(result.faults == [] && result.deleted)
        // A seal that fails, or one of another device, is no cover.
        input.seals = [kept, try installSeal(log, at: 3, device: "other")]
        #expect(Self.warned(LogVerifier.verify(input)).count == 1)
        input.seals = [kept, try installSeal(log, at: 3)]
        #expect(LogVerifier.verify(input).warnings == [])
        input.runId = ""
        input.seals.removeFirst()
        #expect(LogVerifier.verify(input).warnings == [])
    }
}
