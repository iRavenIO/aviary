import Foundation

@testable import AviaryKit
@testable import aviary

// Sections 16.8 and 16.9 of the record contract: the export files and the neutral envelope.

extension VectorWorld {
    /// The logs that the writers of 0.5.4 and 0.11.1 made, from the folder of the vectors.
    static let oldLogs = "../../../shared/AviaryKit/Tests/AviaryKitTests/Fixtures/"

    /// Section 16.8.
    func exportGroup() throws -> VectorGroup {
        var group = VectorGroup("exports")
        let good = VectorVerdict(sealed: 8, records: 8)
        let honest = try base.file()
        let lines = try base.lines()
        func file(_ lines: [Data]) -> Data { LogExportFile.file(lines) }
        /// The honest file with another text in its header.
        func header(_ old: String, _ new: String, _ lines: [Data]) throws -> Data {
            file([try Self.replace(old, new)(lines[0])] + lines.dropFirst())
        }
        let count = "\"records\":8"

        group.again(
            "whole", "A whole export as aviary run export writes it", file: "chain/base.jsonl", good
        )
        group.cases[0].keyIds = keys.logKeys.map(\.keyId)
        for version in ["0.5.4", "0.11.1"] {
            group.again(
                "old-log-\(version)", "An export of a log that version \(version) wrote",
                file: Self.oldLogs + "log-v\(version).jsonl",
                .init(losses: ["queue": 1], sealed: 11, records: 11))
        }

        // Cut.
        let upTo5 = file(Array(lines.prefix(6)))
        group.add(
            "cut-in-a-record", "The file ends in the middle of record 5", upTo5.dropLast(100), nil)
        group.add(
            "cut-after-a-record", "The file ends after record 5, the header unchanged", upTo5, nil)
        var short = base
        short.records = Array(base.records.prefix(3))
        short.seals = [base.seals[0]]
        short.entries = []
        let ends = VectorVerdict([.init(.notEnded, 3)], sealed: 3, records: 3)
        group.add(
            "cut-under-a-seal",
            "Cut after record 3, which a seal covers; records corrected, later seals and the installation lines removed",
            try short.file(), ends)
        short.live = true
        group.add("cut-and-called-live", "The same with live set to true", try short.file(), ends)

        // The header and its count.
        for (name, what, value) in [
            ("count-too-small", "records is 7", "7"), ("count-too-large", "records is 20", "20"),
            ("count-negative", "records is -1", "-1"), ("count-text", "records is a text", "\"8\""),
            ("count-fraction", "records is 8.5", "8.5"),
        ] {
            group.add(name, what, try header(count, "\"records\":\(value)", lines), nil)
        }
        group.add(
            "count-as-8.0", "records is 8.0", try header(count, "\"records\":8.0", lines), good)
        group.add(
            "count-over-a-key", "records is 9, so the first key line is read as a record",
            try header(count, "\"records\":9", lines),
            .init(
                [
                    .init(.seal, entry: 3, count: 3), .init(.link, 9), .init(.schema, 9),
                    .init(.unsealedTail, 1),
                ], sealed: nil, records: 9))
        group.add("no-header", "The file begins with record 1", file(Array(lines.dropFirst())), nil)
        group.add(
            "schema-v2", "The schema aviary-export/v2",
            try header("aviary-export/v1", "aviary-export/v2", lines), nil)
        group.add(
            "header-name-twice", "The member schema twice in the header",
            try header("{", "{\"schema\":\"aviary-export/v1\",", lines), nil)
        group.add(
            "unknown-line", "A line with the schema aviary-note/v1 at the end",
            file(lines + [Data("{\"schema\":\"aviary-note/v1\"}".utf8)]), nil)

        // Keys.
        let unknown = VectorVerdict(
            [.init(.seal, entry: 3, count: 3), .init(.unsealedTail, 1)], sealed: nil, records: 8)
        var log = base
        log.keys = []
        group.add("no-keys", "No key lines", try log.file(), unknown)
        log.keys = zip(base.keys, otherKeys.logKeys).map {
            LogKey(alg: $0.alg, keyId: $1.keyId, publicKey: $0.publicKey)
        }
        group.add(
            "keys-of-another-id", "Each key line has the key_id of another key", try log.file(),
            unknown)
        let foreign = try self.log(base.records, sealed: [3], by: otherKeys).file()
        group.add(
            "signed-by-somebody-else",
            "All records and seals made again with other keys, which are in the file. Valid; only the key ids tell",
            foreign, good)
        group.cases[group.cases.count - 1].keyIds = otherKeys.logKeys.map(\.keyId)
        let theirs = foreign.split(separator: 0x0A).map { Data($0) }
        let repeated = (0..<10).flatMap { _ in lines[9...10] }
        group.add(
            "signed-by-somebody-else-behind-repeated-keys",
            "The same with the two key lines of the sender ten times before its own. Valid; the other keys signed",
            file(theirs[...8] + repeated + theirs[9...]), good)
        group.cases[group.cases.count - 1].keyIds = (keys.logKeys + otherKeys.logKeys).map(\.keyId)

        // Nothing in it, and no run named.
        let nothing = VectorVerdict([.init(.noStart, nil)], sealed: nil, records: 0)
        let empty = Data(
            #"{"schema":"aviary-export/v1","run_id":"","device_id":"","records":0}"#.utf8)
        group.add(
            "empty-with-no-run", "One header with no run_id and no record", file([empty]), nothing)
        group.add(
            "empty-with-no-run-and-keys", "The same with the two key lines of the sender",
            file([empty] + lines[9...10]), nothing)
        group.cases[group.cases.count - 1].keyIds = keys.logKeys.map(\.keyId)

        // Lines.
        group.add(
            "missing-record", "aviary run export --force of a run whose record 5 lost its bytes",
            file(try exportedLines(base, entries: keyEntries + base.entries, lost: 5)),
            .init([.init(.link, 5, count: 2), .init(.columns, 5)], sealed: 8, records: 8))
        group.add(
            "carriage-returns", "Every line ends in 0D 0A", file(lines.map { $0 + Data([0x0D]) }),
            .init(
                [
                    .init(.link, 2, count: 7), .init(.seal, 3, count: 2), .init(.unsealedTail, 1),
                    .init(.chainHead, 8),
                ], sealed: nil, records: 8))
        var fed = base.records
        fed[4] = try Self.replace("{\"attrs\":", "{\n\"attrs\":")(fed[4])
        group.add(
            "line-feed-in-a-record", "A line feed between two tokens of record 5",
            file([lines[0]] + fed + lines.dropFirst(9)), nil)
        group.add("no-last-line-feed", "The last line has no line feed", honest.dropLast(), good)
        group.add(
            "empty-lines", "An empty line after each line", file(lines.flatMap { [$0, Data()] }),
            good)
        return group
    }

    /// Section 16.9. The daemon has no code for the envelope, so the refusals are the contract's
    /// word alone; the values of the honest cases come out of the product's reader.
    func envelope() throws -> Data {
        func text(_ data: Data) -> JSONValue { .string(String(decoding: data, as: UTF8.self)) }
        func sent(
            sender: String = Self.device, stream: String = Self.run, sequence: Int64,
            previous: String?, schema: String = "aviary-event/v1"
        ) -> [String: JSONValue] {
            var m: [String: JSONValue] = [
                "sender": .string(sender), "stream": .string(stream),
                "sequence": .number(Double(sequence)), "schema": .string(schema),
            ]
            if let previous { m["prev_hash"] = .string(previous) }
            return m
        }
        func item(
            _ name: String, _ what: String, _ body: Data, _ sent: [String: JSONValue],
            _ answer: String, seal: Data? = nil
        ) -> JSONValue {
            var m: [String: JSONValue] = [
                "name": .string(name), "what": .string(what), "body": text(body),
                "sent": .object(sent), "answer": .string(answer),
                "hash": .string(CanonicalEvent.hash(body)),
            ]
            if let seal { m["install_seal"] = text(seal) }
            return .object(m)
        }
        guard let m = CanonicalEvent.members(of: base.records[4]),
            let device = m["device_id"]?.text,
            let run = m["run_id"]?.text, let seq = m["seq"]?.whole,
            let entry = InstallLogBody(base.entries[0].body),
            let sealed = try? Seal.verify(
                base.seals[2], policy: .hybrid, keys: keys.keys.verifyingKeys)
        else { throw NotThere(text: "the members of the envelope") }
        let body = base.records[4]
        let link = m["prev_hash"]?.text
        let entrySent = sent(
            sender: sealed.deviceId, stream: "install", sequence: sealed.seq,
            previous: entry.prevHash, schema: LogExportFile.installSchema)
        let genesis = LogVerifier.installGenesis
        let install = try Self.replace(
            Self.run, "install")(body)
        let capitals = try Self.replace(Self.device, Self.device.uppercased())(body)
        let cases: [JSONValue] = [
            item(
                "record", "Record 5 of the base", body,
                sent(sender: device, stream: run, sequence: seq, previous: link), "accepted"),
            item(
                "first-record", "Record 1 of the base has no previous hash", base.records[0],
                sent(sequence: 1, previous: nil), "accepted"),
            item(
                "installation-entry",
                "Entry 3 of the base; the install seal gives sender and sequence",
                base.entries[0].body, entrySent, "accepted", seal: base.seals[2]),
            item(
                "another-sender", "Another sender beside the record", body,
                sent(sender: Self.otherDevice, sequence: 5, previous: link), "refused"),
            item(
                "another-stream", "Another stream beside it", body,
                sent(stream: Self.otherRun, sequence: 5, previous: link), "refused"),
            item(
                "another-sequence", "Another sequence beside it", body,
                sent(sequence: 6, previous: link), "refused"),
            item(
                "another-previous-hash", "Another previous hash beside it", body,
                sent(sequence: 5, previous: genesis), "refused"),
            item(
                "unknown-schema", "A schema that is not in the list",
                try Self.replace("aviary-event/v1", "aviary-event/v2")(body),
                sent(sequence: 5, previous: link, schema: "aviary-event/v2"), "unknown"),
            item(
                "run-id-install", "A record whose run_id is install", install,
                sent(stream: "install", sequence: 5, previous: link), "refused"),
            item(
                "device-id-in-capitals", "A record whose device_id has capitals", capitals,
                sent(sender: Self.device.uppercased(), sequence: 5, previous: link), "refused"),
            item(
                "record-as-an-entry", "An event record sent as the body of an installation entry",
                body,
                sent(
                    stream: "install", sequence: 5, previous: link,
                    schema: LogExportFile.installSchema), "refused"),
            item(
                "entry-with-no-seal", "Entry 3 with no install seal: it has no known sender",
                base.entries[0].body,
                entrySent.filter { $0.key != "sender" }, "kept-apart"),
        ]
        let prefixes: [(String, Bool)] = [
            ("aviary-seal/v1\n", true), ("aviary-run-key/v1\n", true),
            ("aviary-run-key/v2\n", true),
            ("forseti-policy/v1\n", true),
            ("vor-receipt/v1\n", true), ("aviary-key-change/v1\n", true),
            ("aviary-seal/v2\n", false), ("aviary-seal/v1", false), ("Aviary-seal/v1\n", false),
            ("", false),
        ]
        return try VectorJSON.file([
            "cases": .array(cases),
            "prefixes": .array(prefixes.map { ["prefix": .string($0), "known": .bool($1)] }),
        ])
    }
}
