import Foundation
import Testing

@testable import AviaryChanges

@Suite struct JournalReaderTests {
    private func damageKind(_ result: JournalReadResult) -> JournalDamageKind? {
        if case .damaged(let d) = result { return d.kind }
        return nil
    }

    private func journal(plan: [JournalOperation], tail: [JournalRecord]) throws -> Data {
        try JournalFixture.lines(
            [.begin(JournalFixture.begin(count: plan.count))] + plan.map { .plan($0) } + tail)
    }

    /// A last line cut at every byte offset is dropped; the rest still reads.
    @Test func tornTailAtEveryOffset() throws {
        let plan = JournalFixture.mixedPlan()
        let head = try journal(plan: plan, tail: [.done(seq: 0)])
        for last in [JournalRecord.done(seq: 1), .end, .rollback] {
            let line = try last.encodedLine()
            for cut in 0..<line.count {
                let data = head + line.prefix(cut)
                let result = JournalReader.parse(data)
                guard case .interrupted(let c) = result else {
                    Issue.record("\(last) cut \(cut): \(result)")
                    continue
                }
                #expect(c.marked == [0])
                #expect(c.droppedTornTail == (cut > 0))
            }
            // A full line with its newline is read.
            #expect(damageKind(JournalReader.parse(head + line)) == nil)
        }
    }

    /// The plan block torn at every offset: either missing begin or plan incomplete, both
    /// cases in which the engine had not yet written anything.
    @Test func tornPlanAtEveryOffset() throws {
        let plan = JournalFixture.mixedPlan()
        let full = try journal(plan: plan, tail: [])
        for cut in 0..<full.count {
            let kind = damageKind(JournalReader.parse(full.prefix(cut)))
            #expect(kind == .missingBegin || kind == .planIncomplete, "cut \(cut)")
        }
        guard case .interrupted = JournalReader.parse(full) else {
            Issue.record("full plan must read as interrupted")
            return
        }
    }

    /// Review A-9: only a last part with no newline is a torn tail. A complete last line that
    /// does not parse is damage, so a damaged `end` or `rollback` is not read as an
    /// interrupted apply.
    @Test func unparsableLastLineWithNewlineIsDamage() throws {
        let plan = JournalFixture.mixedPlan()
        let head = try journal(plan: plan, tail: [.done(seq: 0)])
        for text in ["{\"seq\":1,", "{\"type\":\"end\",\"v\":1", "{\"type\":\"rollbak\",\"v\":1}"] {
            let result = JournalReader.parse(head + JournalFixture.line(text))
            #expect(
                result == .damaged(JournalDamage(kind: .badLine, line: plan.count + 3)), "\(text)")
        }
        // The same text with no newline is still a torn tail.
        guard case .interrupted(let c) = JournalReader.parse(head + Data("{\"seq\":1,".utf8))
        else {
            Issue.record("expected interrupted")
            return
        }
        #expect(c.droppedTornTail)
        #expect(c.marked == [0])
    }

    /// Review A-9: a record with a key the format does not know is damage, at any position.
    @Test func unknownKeysAreRefused() throws {
        let plan = JournalFixture.mixedPlan()
        let head = try journal(plan: plan, tail: [])
        let h = JournalFixture.hash(1)
        let extra = [
            #"{"seq":0,"type":"done","v":1,"x":1}"#,
            #"{"type":"end","v":1,"note":"hi"}"#,
            #"{"type":"rollback","v":1,"seq":0}"#,
        ]
        for json in extra {
            let result = JournalReader.parse(head + JournalFixture.line(json))
            #expect(
                result == .damaged(JournalDamage(kind: .badLine, line: plan.count + 2)), "\(json)")
        }
        let begin1 = try JournalRecord.begin(JournalFixture.begin(count: 1)).encodedLine()
        let badPlans = [
            #"{"after":{"hash":"\#(h)","kind":"file","mode":420,"uid":0},"op":"write","path":"a","seq":0,"type":"plan","v":1}"#,
            #"{"after":{"hash":"\#(h)","kind":"file","mode":420},"applyId":"x","op":"write","path":"a","seq":0,"type":"plan","v":1}"#,
            #"{"after":{"kind":"directory","mode":493},"op":"mkdir","path":"a","seq":0,"type":"plan","v":1}"#,
        ]
        for json in badPlans {
            #expect(
                JournalReader.parse(begin1 + JournalFixture.line(json))
                    == .damaged(JournalDamage(kind: .badLine, line: 2)), "\(json)")
        }
        let beginExtra = JournalFixture.line(
            #"{"applyId":"a","changeSetId":"c","count":0,"rootDevice":1,"rootInode":2,"type":"begin","v":1,"z":true}"#
        )
        #expect(JournalReader.parse(beginExtra) == .damaged(JournalDamage(kind: .badLine, line: 1)))
    }

    /// Review A-6: paths are checked on bytes, as `RelativePath` does. A `/` followed by a
    /// combining mark is still a slash.
    @Test func pathsAreCheckedOnBytes() throws {
        let begin1 = try JournalRecord.begin(JournalFixture.begin(count: 1)).encodedLine()
        func planLine(_ path: String) throws -> Data {
            try JournalRecord.plan(
                JournalOperation(
                    seq: 0, op: .mkdir, path: path, before: nil, after: .directory)
            ).encodedLine()
        }
        // Absolute, and an empty part hidden behind a combining mark.
        for path in ["/\u{301}etc/x", "a//\u{301}b", "a/\u{301}/"] {
            let result = JournalReader.parse(begin1 + (try planLine(path)))
            guard case .damaged(let d) = result, d.kind == .invalidRecord else {
                Issue.record("accepted \(Array(path.utf8)): \(result)")
                continue
            }
        }
        // Valid: three parts, each under 255 bytes, though `String.split` sees fewer.
        let long =
            String(repeating: "a", count: 200) + "/\u{301}" + String(repeating: "b", count: 100)
        for path in ["a/\u{301}b/c", long, "..\u{301}/x"] {
            let result = JournalReader.parse(begin1 + (try planLine(path)))
            guard case .interrupted(let c) = result else {
                Issue.record("refused \(Array(path.utf8)): \(result)")
                continue
            }
            #expect(c.operations[0].path == path)
        }
    }

    @Test func damageCases() throws {
        let plan = JournalFixture.mixedPlan()
        let begin = JournalRecord.begin(JournalFixture.begin(count: plan.count))
        let plans = plan.map { JournalRecord.plan($0) }
        let doneLine = try JournalRecord.done(seq: 0).encodedLine()
        var cases: [(String, Data, JournalDamageKind)] = []

        cases.append(
            (
                "bad line in the middle",
                try journal(plan: plan, tail: []) + JournalFixture.line("garbage") + doneLine,
                .badLine
            ))
        cases.append(
            (
                "torn line in the middle",
                try journal(plan: plan, tail: []) + doneLine.prefix(5) + Data([0x0A]) + doneLine,
                .badLine
            ))
        cases.append(
            (
                "unknown version",
                try journal(plan: plan, tail: [])
                    + JournalFixture.line(#"{"seq":0,"type":"done","v":2}"#),
                .unknownVersion
            ))
        cases.append(
            (
                "unknown version on begin",
                JournalFixture.line(
                    #"{"applyId":"a","changeSetId":"c","count":0,"rootDevice":1,"rootInode":2,"type":"begin","v":0}"#
                ),
                .unknownVersion
            ))
        cases.append(
            (
                "plan after done",
                try JournalFixture.lines([begin] + plans + [.done(seq: 0), plans[0]]),
                .planAfterDone
            ))
        cases.append(
            (
                "done out of range",
                try journal(plan: plan, tail: [.done(seq: plan.count)]), .sequenceOutOfRange
            ))
        cases.append(
            (
                "done far out of range",
                try journal(plan: plan, tail: [.done(seq: Int.max)]), .sequenceOutOfRange
            ))
        cases.append(
            (
                "done repeated",
                try journal(plan: plan, tail: [.done(seq: 2), .done(seq: 2)]), .repeatedSequence
            ))
        cases.append(
            (
                "plan repeated",
                try JournalFixture.lines([begin, plans[0], plans[0]] + plans.dropFirst()),
                .sequenceOutOfRange
            ))
        cases.append(
            (
                "plans out of order",
                try JournalFixture.lines([begin, plans[1], plans[0]] + plans.dropFirst(2)),
                .sequenceOutOfRange
            ))
        cases.append(
            ("missing begin", try JournalFixture.lines(plans + [.end]), .missingBegin))
        cases.append(("empty file", Data(), .missingBegin))
        cases.append(
            ("second begin", try JournalFixture.lines([begin] + plans + [begin]), .repeatedBegin))
        cases.append(
            (
                "fewer plans then done",
                try JournalFixture.lines([begin] + plans.dropLast() + [.done(seq: 0)]),
                .countMismatch
            ))
        cases.append(
            (
                "fewer plans then end",
                try JournalFixture.lines([begin] + plans.dropLast() + [.end]), .countMismatch
            ))
        cases.append(
            (
                "more plans than count",
                try JournalFixture.lines(
                    [.begin(JournalFixture.begin(count: plan.count - 1))] + plans + [.end]),
                .sequenceOutOfRange
            ))
        cases.append(
            (
                "record after end", try journal(plan: plan, tail: [.end, .done(seq: 0)]),
                .recordAfterEnd
            ))
        cases.append(
            (
                "end and rollback", try journal(plan: plan, tail: [.end, .rollback]),
                .recordAfterEnd
            ))
        cases.append(
            (
                "line too long",
                try journal(plan: plan, tail: [])
                    + Data(repeating: 0x20, count: JournalFormat.maxLineBytes + 1) + Data([0x0A])
                    + doneLine,
                .lineTooLong
            ))
        cases.append(
            (
                "torn tail too long",
                try journal(plan: plan, tail: [])
                    + Data(repeating: 0x20, count: JournalFormat.maxLineBytes + 1),
                .lineTooLong
            ))
        cases.append(
            (
                "file too large",
                Data(repeating: 0x0A, count: JournalFormat.maxFileBytes + 1), .fileTooLarge
            ))

        // Records that parse but break their own rules: the bypasses the checks exist for.
        let h = JournalFixture.hash(0xABC)
        let badPlans = [
            #"{"after":{"hash":"\#(h)","kind":"file","mode":420},"op":"write","path":"../x","seq":0,"type":"plan","v":1}"#,
            #"{"after":{"hash":"\#(h)","kind":"file","mode":420},"op":"write","path":"/etc/x","seq":0,"type":"plan","v":1}"#,
            #"{"after":{"hash":"\#(h)","kind":"file","mode":420},"op":"write","path":"a//b","seq":0,"type":"plan","v":1}"#,
            #"{"after":{"hash":"\#(h)","kind":"file","mode":420},"op":"write","path":"a/\u0000b","seq":0,"type":"plan","v":1}"#,
            #"{"after":{"hash":"\#(h)","kind":"file","mode":420},"op":"write","path":"a/./b","seq":0,"type":"plan","v":1}"#,
            #"{"after":{"hash":"\#(h)","kind":"file","mode":2541},"op":"write","path":"a","seq":0,"type":"plan","v":1}"#,
            #"{"after":{"hash":"\#(h.uppercased())","kind":"file","mode":420},"op":"write","path":"a","seq":0,"type":"plan","v":1}"#,
            #"{"after":{"hash":"abc","kind":"file","mode":420},"op":"write","path":"a","seq":0,"type":"plan","v":1}"#,
            #"{"before":{"kind":"directory"},"op":"delete","path":"a","seq":0,"type":"plan","v":1}"#,
            #"{"before":{"hash":"\#(h)","kind":"file","mode":420},"after":{"hash":"\#(h)","kind":"file","mode":420},"op":"chmod","path":"a","seq":0,"type":"plan","v":1}"#,
            #"{"after":{"hash":"\#(h)","kind":"file","mode":420},"op":"mkdir","path":"a","seq":0,"type":"plan","v":1}"#,
            #"{"op":"write","path":"a","seq":0,"type":"plan","v":1}"#,
        ]
        let begin1 = try JournalRecord.begin(JournalFixture.begin(count: 1)).encodedLine()
        for (i, json) in badPlans.enumerated() {
            cases.append(
                ("bad plan \(i)", begin1 + JournalFixture.line(json) + doneLine, .invalidRecord))
            // Also as the last line: a record that parses is never treated as torn.
            cases.append(("bad plan \(i) last", begin1 + JournalFixture.line(json), .invalidRecord))
        }
        cases.append(
            (
                "negative count",
                JournalFixture.line(
                    #"{"applyId":"a","changeSetId":"c","count":-1,"rootDevice":1,"rootInode":2,"type":"begin","v":1}"#
                ),
                .invalidRecord
            ))
        cases.append(
            (
                "negative done",
                try journal(plan: plan, tail: [])
                    + JournalFixture.line(#"{"seq":-1,"type":"done","v":1}"#),
                .invalidRecord
            ))

        for (name, data, expected) in cases {
            #expect(damageKind(JournalReader.parse(data)) == expected, "\(name)")
        }
    }

    /// Negative: the reader does not follow a symlink, and refuses what is not a regular file.
    @Test func readerRefusesLinksAndSpecialFiles() throws {
        let dir = try JournalTempDir()
        let real = dir.url.appendingPathComponent("real.jsonl")
        let plan = JournalFixture.mixedPlan()
        try journal(plan: plan, tail: [.end]).write(to: real)
        try FileManager.default.createSymbolicLink(at: dir.journal, withDestinationURL: real)
        #expect(throws: JournalError.io(call: "open", errno: ELOOP)) {
            _ = try JournalReader.read(folder: dir.url)
        }
        try FileManager.default.removeItem(at: dir.journal)
        try FileManager.default.createDirectory(at: dir.journal, withIntermediateDirectories: false)
        #expect(throws: JournalError.notRegularFile) {
            _ = try JournalReader.read(folder: dir.url)
        }
        try FileManager.default.removeItem(at: dir.journal)
        // A FIFO with no writer: O_NONBLOCK keeps the open from hanging.
        #expect(mkfifo(dir.journal.path, 0o600) == 0)
        #expect(throws: JournalError.notRegularFile) {
            _ = try JournalReader.read(folder: dir.url)
        }
    }

    @Test func oversizedFileOnDiskIsDamaged() throws {
        let dir = try JournalTempDir()
        FileManager.default.createFile(atPath: dir.journal.path, contents: nil)
        let handle = try FileHandle(forWritingTo: dir.journal)
        try handle.truncate(atOffset: UInt64(JournalFormat.maxFileBytes + 1))
        try handle.close()
        #expect(damageKind(try JournalReader.read(folder: dir.url)) == .fileTooLarge)
    }

    /// Random bytes, random cuts and random flips of a valid journal: the reader returns a
    /// result and never traps.
    @Test func fuzzNoCrash() throws {
        var rng = SplitMix64(seed: 0x5EED_A71A_4E5F)
        let plan = JournalFixture.mixedPlan()
        let valid = try journal(plan: plan, tail: [.done(seq: 1), .done(seq: 4), .end])
        var counts: [String: Int] = [:]
        for round in 0..<3000 {
            var data: Data
            switch round % 3 {
            case 0:
                let n = Int(rng.next() % 512)
                data = Data((0..<n).map { _ in UInt8(truncatingIfNeeded: rng.next()) })
            case 1:
                data = valid
                for _ in 0..<(1 + Int(rng.next() % 4)) {
                    let at = Int(rng.next() % UInt64(data.count))
                    data[at] = UInt8(truncatingIfNeeded: rng.next())
                }
            default:
                data = valid.prefix(Int(rng.next() % UInt64(valid.count)))
                // Lines of structural characters, which the decoder must survive.
                let alphabet = Array(#"{}[]":,0123456789-eE.\ntvx"#.utf8)
                for _ in 0..<Int(rng.next() % 64) {
                    data.append(alphabet[Int(rng.next() % UInt64(alphabet.count))])
                }
            }
            let result = JournalReader.parse(data)
            let key: String
            switch result {
            case .complete: key = "complete"
            case .rolledBack: key = "rolledBack"
            case .interrupted(let c):
                key = "interrupted"
                // Whatever the reader accepts must be self-consistent.
                #expect(c.operations.count == c.begin.count)
                #expect(c.marked.allSatisfy { $0 >= 0 && $0 < c.begin.count })
            case .damaged: key = "damaged"
            }
            counts[key, default: 0] += 1
        }
        #expect(counts["damaged", default: 0] > 0)
    }
}

/// A small seeded generator, so a failing fuzz round can be replayed.
struct SplitMix64: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
