import Foundation
import GRDB

@testable import AviaryKit
@testable import AviaryStorage

// Sections 16.6 and 16.7 of the record contract: the seals and the installation log.

extension VectorWorld {
    private typealias Signature = [String: JSONValue]

    /// A seal in canonical form with its entries of `signatures` changed.
    private static func signatures(
        _ seal: Data, _ change: (inout [Signature]) throws -> Void
    ) throws -> Data {
        guard var m = try CanonicalJSON.parseStrict(seal).members,
            var list = m["signatures"]?.elements?.compactMap(\.members)
        else { throw NotThere(text: "signatures") }
        try change(&list)
        m["signatures"] = .array(list.map { .object($0) })
        return try CanonicalJSON.encode(.object(m))
    }

    private static func bytes(_ signature: Signature) throws -> Data {
        guard let data = (signature["sig"]?.text).flatMap({ Data(base64Encoded: $0) }) else {
            throw NotThere(text: "sig")
        }
        return data
    }

    /// Section 16.6. The seal that fails is the one at record 8.
    func sealGroup() throws -> VectorGroup {
        var group = VectorGroup("seals")
        let honest = base.seals[1]
        let head = CanonicalEvent.hash(base.records[7])
        let tail = VectorVerdict.Fault(.unsealedTail, 4)
        let refused = VectorVerdict([.init(.seal, 8), tail], sealed: 3, records: 8)
        let good = VectorVerdict(sealed: 8, records: 8)
        func file(_ seal: Data, keys: [LogKey] = []) throws -> Data {
            var log = base
            log.seals[1] = seal
            log.keys += keys
            return try log.file()
        }
        func bad(_ name: String, _ what: String, _ seal: Data, _ place: Int64? = 8) throws {
            group.add(
                name, what, try file(seal),
                .init([.init(.seal, place), tail], sealed: 3, records: 8))
        }

        // The policies. The seals at record 3 and of the installation log have both signatures.
        let path = "chain/base.jsonl"
        group.again("both-hybrid", "Both signatures", file: path, good)
        group.again("both-pq", "Both signatures", file: path, policy: .pq, good)
        for (name, keep, pq) in [
            ("only-ml-dsa", "ml-dsa-87", good), ("only-ecdsa", "ecdsa-p384-sha384", refused),
            ("no-signature", "", refused),
        ] {
            let seal = try Self.signatures(honest) {
                $0.removeAll { $0["alg"] != .string(keep) }
            }
            let what = keep.isEmpty ? "An empty list of signatures" : "Only the signature \(keep)"
            group.add(name, what, try file(seal), refused)
            group.again("\(name)-pq", what, file: "seals/\(name).jsonl", policy: .pq, pq)
        }
        try bad(
            "says-pq", "The seal says pq and has only the signature ml-dsa-87",
            try seal(head: head, seq: 8, policy: .pq, signers: [signers()[0]]))

        // Changed after it was signed.
        for (index, name) in ["ml-dsa", "ecdsa"].enumerated() {
            try bad(
                "bit-in-\(name)", "One bit changed in the \(name) signature",
                try Self.signatures(honest) { list in
                    var sig = try Self.bytes(list[index])
                    sig[sig.count - 1] ^= 1
                    list[index]["sig"] = .string(sig.base64EncodedString())
                })
        }
        try bad(
            "time-changed", "The ts one microsecond later",
            try Self.members { $0["ts"] = .number($0["ts"]!.whole.map { Double($0 + 1) }!) }(honest)
        )
        try bad(
            "signatures-exchanged", "The two signatures exchanged between their entries",
            try Self.signatures(honest) { list in
                (list[0]["sig"], list[1]["sig"]) = (list[1]["sig"], list[0]["sig"])
            })
        let other = try CanonicalJSON.parseStrict(base.seals[0]).members?["signatures"]
        try bad(
            "signatures-of-another-seal", "The signatures of the seal at record 3",
            try Self.set("signatures", other)(honest))

        // Honestly signed, for something else.
        try bad(
            "of-another-run", "A seal of another run over the same head, same keys",
            try seal(head: head, seq: 8, run: Self.otherRun))
        try bad(
            "of-another-device", "A seal of another device over the same head, same keys",
            try seal(head: head, seq: 8, device: Self.otherDevice))
        try bad(
            "head-of-another-record", "The head of record 5 with the seq 8",
            try seal(head: CanonicalEvent.hash(base.records[4]), seq: 8))
        try bad(
            "seq-of-another-record", "The head of record 8 with the seq 7",
            try seal(head: head, seq: 7), 7)

        // Signed over another message.
        func signed(_ change: @escaping @Sendable (Data) -> Data) throws -> Data {
            try seal(
                head: head, seq: 8,
                signers: signers().map {
                    var signer = $0
                    signer.change = change
                    return signer
                })
        }
        let domain = Seal.domain.count
        try bad(
            "prefix-of-a-receipt", "Signed with the prefix vor-receipt/v1 and a line feed",
            try signed { Data("vor-receipt/v1\n".utf8) + $0.dropFirst(domain) })
        try bad("no-prefix", "Signed with no prefix", try signed { Data($0.dropFirst(domain)) })
        try bad(
            "prefix-without-line-feed", "Signed with the prefix aviary-seal/v1 and no line feed",
            try signed { Data("aviary-seal/v1".utf8) + $0.dropFirst(domain) })
        var context = signers()
        context[0].context = "aviary"
        try bad(
            "ml-dsa-context", "The ML-DSA signature made with the context aviary",
            try seal(head: head, seq: 8, signers: context))

        // The form.
        try bad(
            "not-canonical", "A space after the first brace",
            try Self.replace("{", "{ ")(honest))
        // Both signatures are right and cover the member, so only the rule on members refuses it.
        guard var noted = try CanonicalJSON.parseStrict(honest).members else {
            throw NotThere(text: "a seal")
        }
        noted["signatures"] = nil
        noted["note"] = "x"
        let covered = Seal.message(members: noted)
        noted["signatures"] = .array(
            try signers().map {
                [
                    "alg": .string($0.algorithm.rawValue), "key_id": .string($0.keyId),
                    "sig": .string(try $0.sign(covered).base64EncodedString()),
                ]
            })
        try bad(
            "unknown-member", "A member note beside the known ones, which both signatures cover",
            try CanonicalJSON.encode(.object(noted)))

        // The two limits. An entry with an unknown alg is passed over, so it only fills the seal.
        func filled(_ entries: Int, _ text: Int = 0) throws -> Data {
            try Self.signatures(honest) { list in
                for index in 0..<entries {
                    list.append([
                        "alg": "future", "sig": "",
                        "key_id": .string(
                            index == 0 ? String(repeating: "k", count: text) : ""),
                    ])
                }
            }
        }
        group.add(
            "signatures-16", "16 entries in signatures, 14 of them with an unknown alg",
            try file(try filled(14)), good)
        try bad("signatures-17", "The same with 17 entries", try filled(15))
        let free = 65_536 - (try filled(1).count)
        group.add(
            "bytes-65536", "A seal of 65,536 bytes, filled with an entry of an unknown alg",
            try file(try filled(1, free)), good)
        try bad("bytes-65537", "The same with one byte more", try filled(1, free + 1))
        try bad(
            "name-twice", "The member policy twice",
            try Self.replace(
                "\"policy\":\"hybrid\"", "\"policy\":\"hybrid\",\"policy\":\"hybrid\"")(honest), nil
        )
        try bad(
            "schema-v2", "The schema aviary-seal/v2",
            try Self.set("schema", "aviary-seal/v2")(honest))
        group.add(
            "run-id-of-an-install-seal", "The scope install with a run_id",
            try file(try Self.set("scope", "install")(honest)),
            .init([.init(.seal, entry: 8), tail], sealed: 3, records: 8))
        try bad("not-json", "The bytes of the seal are no JSON", Data("a seal".utf8), nil)

        func sig(
            _ name: String, _ what: String, _ index: Int, _ change: (String) throws -> String
        ) throws {
            try bad(
                name, what,
                try Self.signatures(honest) { list in
                    list[index]["sig"] = .string(try change(list[index]["sig"]?.text ?? ""))
                })
        }
        try sig("base64-no-padding", "The ML-DSA signature with no padding", 0) {
            guard $0.hasSuffix("==") else { throw NotThere(text: "==") }
            return String($0.dropLast(2))
        }
        try sig("base64-spare-bits", "Spare bits set at the end of the ML-DSA signature", 0) {
            text in
            let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/")
            let body = Array(text.dropLast(2))
            guard text.hasSuffix("=="), let place = alphabet.firstIndex(of: body[body.count - 1])
            else { throw NotThere(text: "==") }
            return String(body.dropLast()) + String(alphabet[place + 1]) + "=="
        }
        try sig("base64-line-feed", "A line feed inside the ML-DSA signature", 0) {
            $0.prefix(76) + "\n" + $0.dropFirst(76)
        }

        func der(_ name: String, _ what: String, _ change: @escaping (Data, Data) -> [UInt8]) throws
        {
            try sig(name, what, 1) { text in
                let der = [UInt8](Data(base64Encoded: text) ?? Data())
                let r = Data(der[4..<(4 + Int(der[3]))])
                let s = Data(der[(6 + r.count)...])
                return Data(change(r, s)).base64EncodedString()
            }
        }
        func integers(_ r: Data, _ s: Data) -> [UInt8] {
            [0x02, UInt8(r.count)] + r + [0x02, UInt8(s.count)] + s
        }
        func sequence(_ body: [UInt8]) -> [UInt8] { [0x30, UInt8(body.count)] + body }
        try der("der-long-length", "The ECDSA signature with the long form of a length") {
            let body = integers($0, $1)
            return [0x30, 0x81, UInt8(body.count)] + body
        }
        try der("der-zero-in-front", "A needless zero byte in front of r") {
            sequence(integers(Data([0]) + $0, $1))
        }
        try der("der-r-zero", "r is 0") { sequence(integers(Data([0]), $1)) }
        try der("der-s-zero", "s is 0") { r, _ in sequence(integers(r, Data([0]))) }
        try der("der-byte-after", "One byte after the ECDSA signature") {
            sequence(integers($0, $1)) + [0]
        }

        // More than two signatures.
        let foreign = try seal(head: head, seq: 8, signers: self.signers(otherKeys))
        let theirs = try CanonicalJSON.parseStrict(foreign).members?["signatures"]?.elements ?? []
        group.add(
            "unknown-algorithm", "A signature of an unknown alg beside the two valid ones",
            try file(
                try Self.signatures(honest) {
                    $0.append(["alg": "slh-dsa-256s", "key_id": "x", "sig": "AAAA"])
                }), good)
        group.add(
            "unknown-key", "A third signature by a key that is not in the file",
            try file(try Self.signatures(honest) { $0.append(theirs[0].members ?? [:]) }), good)
        group.add(
            "two-ml-dsa-keys-one-invalid",
            "Two ml-dsa-87 signatures by two known keys, the second with one bit changed",
            try file(
                try Self.signatures(honest) { list in
                    var entry = theirs[0].members ?? [:]
                    var sig = try Self.bytes(entry)
                    sig[0] ^= 1
                    entry["sig"] = .string(sig.base64EncodedString())
                    list.append(entry)
                }, keys: [otherKeys.logKeys[0]]), refused)

        var early = base
        early.seals.remove(at: 1)
        group.add(
            "only-the-first", "Only the seal at record 3", try early.file(),
            .init([tail], sealed: 3, records: 8))
        return group
    }

    /// Section 16.7. A file unless the whole installation log is needed.
    func installLogGroup() async throws -> VectorGroup {
        var group = VectorGroup("install-log")
        typealias Entry = LogVerifier.InstallEntry
        let good = VectorVerdict(sealed: 8, records: 8)
        let runHead = base.entries[0]
        let runSeals = Array(base.seals.prefix(2))
        let headClaim = Self.claim(base.records[7], seq: 8)
        func with(
            _ entries: [Entry], records: [Data]? = nil, run: [Data]? = nil, sealed: Entry? = nil
        ) throws -> VectorLog {
            var log = base
            log.records = records ?? base.records
            log.entries = entries
            log.seals = (run ?? runSeals) + (try sealed.map { [try seal($0)] } ?? [])
            return log
        }
        /// A tombstone of the run, as the daemon writes it.
        func tombstone(
            _ claim: [String: JSONValue], after: Entry?, linked: Bool = true, id: Int? = nil
        ) throws -> Entry {
            var m = claim
            m["runId"] = .string(Self.run)
            m["eventCount"] = 8
            m["authorisedBy"] = "user"
            return try Self.entry(
                "tombstone", run: Self.run, m, after: after, linked: linked, id: id)
        }

        // The whole log, written by the store.
        let store = try VectorStore()
        let every: VectorStore.Written
        do {
            every = try await store.write(run: Self.baseEvents, keys: keys) { db in
                let at = Self.t0 + 200 * Self.second
                let other: [String: JSONValue] = ["runId": .string(Self.otherRun), "eventCount": 2]
                let claim: [String: JSONValue] = [
                    "chainHead": .string("sha384:" + String(repeating: "a", count: 96)),
                    "headSeq": 2,
                ]
                let more: [(InstallLogKind, String?, [String: JSONValue])] = [
                    (
                        .policy, nil,
                        [
                            "policy": "active", "id": "team", "version": "3", "source": "user",
                            "sha384": .string(String(repeating: "b", count: 96)),
                        ]
                    ),
                    (.policy, nil, ["policy": "none"]),
                    (
                        .runHead, Self.otherRun,
                        other.merging(claim) { $1 }.merging(["state": "failed", "ended": true]) {
                            $1
                        }
                    ),
                    (.sealUnavailable, Self.otherRun, ["reason": "a test"]),
                    (
                        .loss, nil,
                        [
                            "what": "unbound", "count": 1, "fromTs": .number(Double(at)),
                            "toTs": .number(Double(at)), "reason": "a test",
                        ]
                    ),
                    (
                        .export, Self.run,
                        ["file_sha384": .string("sha384:" + String(repeating: "c", count: 96))]
                    ),
                    (
                        .tombstone, Self.otherRun,
                        other.merging(claim) { $1 }.merging(["authorisedBy": "user"]) { $1 }
                    ),
                    (.keyRetired, nil, [:]),
                    // The first mark, and an older log that a person accepted.
                    (
                        .markMade, nil,
                        [
                            "markHead": .string("sha384:" + String(repeating: "a", count: 96)),
                            "markSeq": 1, "whole": .bool(true),
                        ]
                    ),
                    (
                        .restoreAccepted, Self.run,
                        [
                            "markHead": .string("sha384:" + String(repeating: "b", count: 96)),
                            "markSeq": 9,
                            "newHead": .string("sha384:" + String(repeating: "c", count: 96)),
                            "newSeq": 8,
                        ]
                    ),
                ]
                for (kind, run, body) in more {
                    try InstallLog.append(
                        kind: kind, runId: run, body: .object(body), ts: at, in: db)
                }
            }
        } catch {
            await store.remove()
            throw error
        }
        await store.remove()
        try group.add(
            "every-kind", "The whole log with an entry of each kind",
            store: try with(every.entries, sealed: every.entries.last).store(), good)

        // The form of the preview 0.5.4, with no link in the body.
        func keyMade(_ index: Int, after: Entry?, linked: Bool) throws -> Entry {
            let key = keys.logKeys[index]
            return try Self.entry(
                "key-made", at: Self.t0,
                [
                    "alg": .string(key.alg), "key_id": .string(key.keyId),
                    "public_key": .string(key.publicKey),
                ], after: after, linked: linked)
        }
        let old1 = try keyMade(0, after: nil, linked: false)
        let old2 = try keyMade(1, after: old1, linked: false)
        let old3 = try Self.runHead(base.records, seq: 8, after: old2, linked: false)
        let new4 = try Self.entry("policy", ["policy": "none"], after: old3)
        try group.add(
            "starts-with-old-form", "The whole log; entries 1 to 3 have no link in the body",
            store: try with([old1, old2, old3, new4], sealed: new4).store(), good)
        let old4 = try Self.entry("policy", ["policy": "none"], after: runHead, linked: false)
        func entryFault(_ id: Int, count: Int = 1) -> VectorVerdict {
            .init([.init(.installLog, entry: id, count: count)], sealed: 8, records: 8)
        }
        try group.add(
            "old-form-after-new", "The whole log; entry 4 has no link in its body, the others have",
            store: try with(keyEntries + [runHead, old4], sealed: old4).store(), entryFault(4))
        var changed = keyEntries
        changed[1].body = try Self.set("key_id", "sha384:0")(changed[1].body)
        try group.add(
            "body-changed", "The whole log; the body of entry 2 changed, its hash not",
            store: try with(changed + [runHead], sealed: runHead).store(), entryFault(2))
        changed = keyEntries
        changed[1].ts += 1
        try group.add(
            "copy-differs", "The whole log; the ts beside the body of entry 2 is another",
            store: try with(changed + [runHead], sealed: runHead).store(), entryFault(2))
        let genesis = try Self.entry(
            "policy",
            ["policy": "none", "prev_hash": .string(LogVerifier.installGenesis)], after: nil)
        let second = try Self.runHead(base.records, seq: 8, after: genesis)
        try group.add(
            "zero-hash-in-the-first", "The whole log; the first body has the zero hash as its link",
            store: try with([genesis, second], sealed: second).store(), good)

        // Head claims of the run-head.
        func claims(
            _ name: String, _ what: String, _ fault: VectorVerdict.Fault,
            _ change: (inout [String: JSONValue]) -> Void
        ) throws {
            let entry = try Self.runHead(base.records, seq: 8, after: keyEntries[1], change)
            group.add(
                name, what, try with([entry], sealed: entry).file(),
                .init([fault], sealed: 8, records: 8))
        }
        try claims(
            "half-a-claim", "The run-head has a chainHead and no headSeq",
            .init(.chainHead, entry: 3)
        ) { $0["headSeq"] = nil }
        try claims(
            "legacy-on-a-chained-run", "The run-head says legacy and the run has chained records",
            .init(.chainHead)
        ) {
            $0["headSeq"] = nil
            $0["chainHead"] = nil
            $0["legacy"] = true
        }
        try claims(
            "head-of-another-record",
            "The run-head names the hash of record 7 at 8, against the record and the seal",
            .init(.chainHead, 8, count: 2)
        ) { $0["chainHead"] = Self.claim(base.records[6], seq: 8)["chainHead"] }

        // A tombstone against the other entry and the seals. The records are gone.
        let older = try tombstone(Self.claim(base.records[6], seq: 7), after: runHead)
        group.add(
            "tombstone-with-an-older-head", "The tombstone names record 7, the run-head record 8",
            try with([runHead, older], records: [], run: [runSeals[0]], sealed: older).file(),
            .init([.init(.chainHead, 7, entry: 4)], sealed: 3, records: 0, deleted: true))
        let bare = try Self.runHead(base.records, seq: 8, after: keyEntries[1]) {
            $0["chainHead"] = nil
            $0["headSeq"] = nil
        }
        var wrong = headClaim
        wrong["chainHead"] = Self.claim(base.records[6], seq: 8)["chainHead"]
        let against = try tombstone(wrong, after: bare)
        group.add(
            "tombstone-against-a-seal",
            "The tombstone's head at 8 is not the one the kept seal at 8 names",
            try with([bare, against], records: [], sealed: against).file(),
            .init([.init(.chainHead, 8)], sealed: 8, records: 0, deleted: true))

        // The count of the run-head.
        let nine = try Self.runHead(base.records, seq: 8, after: keyEntries[1]) {
            $0["eventCount"] = 9
        }
        group.add(
            "counts-more", "The run-head counts 9 records, under a valid install seal",
            try with([nine], sealed: nine).file(), .init([.init(.seq, 8)], sealed: 8, records: 8))
        group.add(
            "counts-more-unsealed", "The same with no install seal: the entry counts for nothing",
            try with([nine]).file(), good)

        // Runs with no records.
        let deleted = try tombstone(headClaim, after: runHead)
        let whole = keyEntries + [runHead, deleted]
        let gone = VectorVerdict(sealed: 8, records: 0, deleted: true)
        try group.add(
            "whole-log-deleted", "The whole log; the run has no records and a tombstone",
            store: try with(whole, records: [], sealed: deleted).store(existing: []), gone)
        try group.add(
            "whole-log-vanished", "The whole log; the run has no records and no tombstone",
            store: try with(keyEntries + [runHead], records: [], sealed: runHead).store(existing: []
            ),
            .init(
                [.init(.seal, 3, count: 2), .init(.vanished, entry: 3)], sealed: nil, records: 0))
        let unproven = VectorVerdict(
            warnings: [.init(.unprovenDeletion, entry: 4)], sealed: 8, records: 0, deleted: true)
        try group.add(
            "whole-log-deletion-unproven", "The whole log; the last install seal is over entry 3",
            store: try with(whole, records: [], sealed: runHead).store(existing: []), unproven)
        group.add(
            "deleted", "The file of a deleted run: no records, run-head, tombstone, install seal",
            try with([runHead, deleted], records: [], sealed: deleted).file(), gone)
        group.add(
            "deleted-unsealed", "The same without the install seal",
            try with([runHead, deleted], records: []).file(),
            .init(
                [.init(.noStart), .init(.seal, 3, count: 2), .init(.vanished, entry: 3)],
                sealed: nil, records: 0))
        let oldTombstone = try tombstone(headClaim, after: old3, linked: false)
        let last = try Self.entry("policy", ["policy": "none"], after: oldTombstone, linked: false)
        group.add(
            "deleted-in-the-old-form",
            "Deleted by the preview 0.5.4: no body has its link, the install seal is over entry 5",
            try with([old3, oldTombstone, last], records: [], sealed: last).file(), unproven)

        // Emptied exports with a tombstone that somebody made.
        let handmade = try tombstone(headClaim, after: keyEntries[1])
        group.add(
            "emptied", "No records and no seals, and a handmade tombstone in place of entry 3",
            try with([handmade], records: [], run: []).file(),
            .init([.init(.noStart)], sealed: nil, records: 0))
        group.add(
            "emptied-with-run-seals", "The same with the two run seals kept",
            try with([handmade], records: []).file(),
            .init([.init(.noStart), .init(.seal, 3, count: 2)], sealed: nil, records: 0))
        let first = try tombstone(headClaim, after: nil, id: 1)
        group.add(
            "emptied-tombstone-1",
            "No records and no run seals, entry 3 with its seal, and a handmade tombstone as entry 1",
            try with([first, runHead], records: [], run: [], sealed: runHead).file(),
            .init([.init(.noStart), .init(.vanished, entry: 3)], sealed: nil, records: 0))
        let before = try tombstone(headClaim, after: keyEntries[0], id: 2)
        group.add(
            "emptied-tombstone-2", "The same with the handmade tombstone as entry 2",
            try with([before, runHead], records: [], run: [], sealed: runHead).file(),
            .init(
                [.init(.installLog, entry: 3), .init(.noStart), .init(.vanished, entry: 3)],
                sealed: nil, records: 0))

        // A seal that could not be made for a late record.
        let late = try Self.chain(
            Self.baseEvents + [
                Self.event(9, at: Self.t0 + 190 * Self.second, kind: .system, summary: "Late")
            ])
        let unavailable = try Self.entry(
            "seal-unavailable", run: Self.run, ["reason": "a test"], after: runHead)
        group.add(
            "seal-unavailable", "Record 9 has no seal, and a sealed entry says why",
            try with([runHead, unavailable], records: late, sealed: unavailable).file(),
            .init([.init(.sealUnavailable, 9)], sealed: 8, records: 9))
        group.add(
            "seal-unavailable-unsealed", "The same, and the install seal is over entry 3 only",
            try with([runHead, unavailable], records: late, sealed: runHead).file(),
            .init([.init(.unsealedTail, 9)], sealed: 8, records: 9))

        // Bodies that are no entries.
        let loss = try CanonicalEvent.bytes(
            of: Self.loss(9, at: Self.t0 + 190 * Self.second), deviceId: Self.device,
            eventId: Self.eventId(9), prevHash: runHead.hash, blobDigests: [:])
        group.add(
            "a-record-as-an-entry", "The body of entry 4 is an event record of kind loss",
            try with(
                [
                    runHead,
                    Entry(
                        id: 4, kind: "loss", runId: Self.run, ts: Self.t0 + 190 * Self.second,
                        body: loss, hash: CanonicalEvent.hash(loss), prevHash: runHead.hash),
                ], sealed: runHead
            ).file(), entryFault(4))
        func rebuiltBody(_ edit: Edit) throws -> Entry {
            var entry = runHead
            entry.body = try edit(entry.body)
            entry.hash = CanonicalEvent.hash(entry.body)
            return entry
        }
        let twice = try rebuiltBody(
            Self.replace("\"kind\":\"run-head\"", "\"kind\":\"run-head\",\"kind\":\"run-head\""))
        group.add(
            "name-twice", "The member kind twice in the body of entry 3, sealed",
            try with([twice], sealed: twice).file(), entryFault(3))
        let fraction = try rebuiltBody(Self.set("eventCount", 7.5))
        group.add(
            "count-with-a-fraction", "The run-head counts 7.5 records, sealed",
            try with([fraction], sealed: fraction).file(), entryFault(3))
        group.again(
            "run-head-of-an-earlier-record", "The run-head names record 8 of 9",
            file: "markers/late-record-sealed.jsonl", .init(sealed: 9, records: 9))
        return group
    }
}
