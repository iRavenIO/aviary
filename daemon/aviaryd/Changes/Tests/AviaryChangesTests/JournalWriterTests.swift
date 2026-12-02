import Foundation
import Testing

@testable import AviaryChanges

@Suite struct JournalWriterTests {
    @Test func roundTrip() throws {
        let dir = try JournalTempDir()
        let plan = JournalFixture.mixedPlan()
        let writer = try JournalWriter(
            folder: dir.url, begin: JournalFixture.begin(count: plan.count), operations: plan)
        try writer.markDone(0)
        try writer.markDone(2)
        guard case .interrupted(let mid) = try JournalReader.read(folder: dir.url) else {
            Issue.record("expected interrupted")
            return
        }
        #expect(mid.operations == plan)
        #expect(mid.begin == JournalFixture.begin(count: plan.count))
        #expect(mid.marked == [0, 2])
        try writer.finish()
        guard case .complete(let done) = try JournalReader.read(folder: dir.url) else {
            Issue.record("expected complete")
            return
        }
        #expect(done.operations == plan)
        #expect(done.marked == [0, 2])
        #expect(!done.droppedTornTail)
    }

    @Test func rollbackIsRead() throws {
        let dir = try JournalTempDir()
        let plan = JournalFixture.mixedPlan()
        let writer = try JournalWriter(
            folder: dir.url, begin: JournalFixture.begin(count: plan.count), operations: plan)
        try writer.markDone(0)
        try writer.rollback()
        guard case .rolledBack(let c) = try JournalReader.read(folder: dir.url) else {
            Issue.record("expected rolled back")
            return
        }
        #expect(c.marked == [0])
        #expect(throws: JournalError.writerClosed) { try writer.markDone(1) }
        #expect(throws: JournalError.writerClosed) { try writer.finish() }
    }

    @Test func stableBytes() throws {
        let plan = JournalFixture.mixedPlan()
        var outputs: [Data] = []
        for _ in 0..<2 {
            let dir = try JournalTempDir()
            let writer = try JournalWriter(
                folder: dir.url, begin: JournalFixture.begin(count: plan.count), operations: plan)
            try writer.markDone(3)
            try writer.finish()
            outputs.append(try dir.contents())
        }
        #expect(outputs[0] == outputs[1])
        let text = String(decoding: outputs[0], as: UTF8.self)
        let lines = text.split(separator: "\n")
        #expect(lines.count == 1 + plan.count + 2)
        #expect(
            lines[0]
                == #"{"applyId":"apply-1","changeSetId":"cs-1","count":6,"rootDevice":16777234,"rootInode":123456789,"type":"begin","v":1}"#
        )
        #expect(
            lines[6]
                == #"{"after":{"hash":"\#(JournalFixture.hash(5))","kind":"file","mode":493},"before":{"hash":"\#(JournalFixture.hash(5))","kind":"file","mode":420},"op":"chmod","path":"run.sh","seq":5,"type":"plan","v":1}"#
        )
        #expect(lines[7] == #"{"seq":3,"type":"done","v":1}"#)
        #expect(lines[8] == #"{"type":"end","v":1}"#)
    }

    @Test func fileIsPrivateAndExclusive() throws {
        let dir = try JournalTempDir()
        let plan = JournalFixture.mixedPlan()
        _ = try JournalWriter(
            folder: dir.url, begin: JournalFixture.begin(count: plan.count), operations: plan)
        let attrs = try FileManager.default.attributesOfItem(atPath: dir.journal.path)
        #expect((attrs[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        // O_EXCL: a second journal in the same folder is refused, the first is untouched.
        let before = try dir.contents()
        #expect(throws: JournalError.io(call: "openat", errno: EEXIST)) {
            _ = try JournalWriter(
                folder: dir.url, begin: JournalFixture.begin(count: plan.count), operations: plan)
        }
        #expect(try dir.contents() == before)
    }

    /// Negative: a symlink planted at the journal's name is not followed.
    @Test func symlinkAtJournalNameIsRefused() throws {
        let dir = try JournalTempDir()
        let target = dir.url.appendingPathComponent("target")
        try Data("keep".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: dir.journal, withDestinationURL: target)
        let plan = JournalFixture.mixedPlan()
        #expect(throws: JournalError.self) {
            _ = try JournalWriter(
                folder: dir.url, begin: JournalFixture.begin(count: plan.count), operations: plan)
        }
        #expect(try Data(contentsOf: target) == Data("keep".utf8))
    }

    /// Negative: a symlinked apply folder is not followed.
    @Test func symlinkedFolderIsRefused() throws {
        let dir = try JournalTempDir()
        let real = dir.url.appendingPathComponent("real")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: false)
        let link = dir.url.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        let plan = JournalFixture.mixedPlan()
        #expect(throws: JournalError.io(call: "open folder", errno: ENOTDIR)) {
            _ = try JournalWriter(
                folder: link, begin: JournalFixture.begin(count: plan.count), operations: plan)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: real.path).isEmpty)
    }

    /// Negative: the writer never writes a journal the reader would call damaged.
    @Test func invalidInputIsRefusedBeforeAnyWrite() throws {
        let dir = try JournalTempDir()
        let plan = JournalFixture.mixedPlan()
        var bad: [[JournalOperation]] = []
        var p = plan
        p[1].seq = 7
        bad.append(p)
        p = plan
        p[0].path = "../escape"
        bad.append(p)
        p = plan
        p[0].path = "/etc/passwd"
        bad.append(p)
        p = plan
        p[3].after = .file(hash: "ABC", mode: 0o644)
        bad.append(p)
        p = plan
        p[3].after = .file(hash: JournalFixture.hash(2), mode: 0o4755)
        bad.append(p)
        p = plan
        p[0].after = .file(hash: JournalFixture.hash(1), mode: 0o644)
        bad.append(p)
        // Review A-6: a slash followed by a combining mark is still a leading slash.
        p = plan
        p[0].path = "/\u{301}etc/passwd"
        bad.append(p)
        for ops in bad {
            #expect(throws: JournalError.self) {
                _ = try JournalWriter(
                    folder: dir.url, begin: JournalFixture.begin(count: ops.count), operations: ops)
            }
        }
        #expect(throws: JournalError.self) {
            _ = try JournalWriter(
                folder: dir.url, begin: JournalFixture.begin(count: 5), operations: plan)
        }
        #expect(!FileManager.default.fileExists(atPath: dir.journal.path))

        let writer = try JournalWriter(
            folder: dir.url, begin: JournalFixture.begin(count: plan.count), operations: plan)
        #expect(throws: JournalError.self) { try writer.markDone(plan.count) }
        #expect(throws: JournalError.self) { try writer.markDone(-1) }
        try writer.markDone(1)
        #expect(throws: JournalError.self) { try writer.markDone(1) }
    }

    @Test func marksAreSyncedAtLeastEvery64() throws {
        let dir = try JournalTempDir()
        let plan = JournalFixture.writePlan(count: 200)
        var steps: [JournalWriteStep] = []
        let writer = try JournalWriter(
            folder: dir.url, begin: JournalFixture.begin(count: plan.count), operations: plan,
            faultHook: { steps.append($0) })
        #expect(steps == [.plan, .sync])
        steps = []
        for seq in 0..<200 { try writer.markDone(seq) }
        var sinceSync = 0
        for step in steps {
            if step == .sync {
                sinceSync = 0
            } else {
                sinceSync += 1
                #expect(sinceSync <= 64)
            }
        }
        #expect(steps.filter { $0 == .sync }.count == 3)
        try writer.finish()
        #expect(steps.suffix(2) == [.end, .sync])
    }

    /// Fails each write and each sync in turn. The error must reach the caller, and the file
    /// must stay readable: never damaged except where no project write could have happened.
    @Test func writerFailingAtEachStep() throws {
        let plan = JournalFixture.mixedPlan()
        // Steps of a run: plan, sync, done 0..5 (no sync inside, 6 < 64), end, sync.
        let total = 2 + plan.count + 2
        for failAt in 0..<total {
            let dir = try JournalTempDir()
            var step = 0
            let hook: JournalWriter.FaultHook = { _ in
                defer { step += 1 }
                if step == failAt { throw InjectedFault() }
            }
            var threw = false
            do {
                let writer = try JournalWriter(
                    folder: dir.url, begin: JournalFixture.begin(count: plan.count),
                    operations: plan, faultHook: hook)
                for seq in 0..<plan.count { try writer.markDone(seq) }
                try writer.finish()
            } catch is InjectedFault {
                threw = true
            }
            #expect(threw, "step \(failAt)")
            if failAt < 2 {
                // The plan never became durable: no journal is left behind.
                #expect(!FileManager.default.fileExists(atPath: dir.journal.path))
                continue
            }
            let result = try JournalReader.read(folder: dir.url)
            if failAt == total - 1 {
                // `end` was written but its sync failed; the caller got the error.
                guard case .complete = result else {
                    Issue.record("step \(failAt): \(result)")
                    continue
                }
                continue
            }
            guard case .interrupted(let c) = result else {
                Issue.record("step \(failAt): \(result)")
                continue
            }
            #expect(c.operations == plan)
        }
    }

    /// A failed `done` write leaves the writer able to record `rollback` (ruling H22).
    @Test func rollbackAfterFailedMark() throws {
        let dir = try JournalTempDir()
        let plan = JournalFixture.mixedPlan()
        var failDone = false
        let writer = try JournalWriter(
            folder: dir.url, begin: JournalFixture.begin(count: plan.count), operations: plan,
            faultHook: { step in
                if failDone, case .done = step { throw InjectedFault() }
            })
        try writer.markDone(0)
        failDone = true
        #expect(throws: InjectedFault.self) { try writer.markDone(1) }
        try writer.rollback()
        guard case .rolledBack(let c) = try JournalReader.read(folder: dir.url) else {
            Issue.record("expected rolled back")
            return
        }
        #expect(c.marked == [0])
    }

    /// After a failed sync nothing more is written: what reached the disk is unknown.
    @Test func failedSyncStopsTheWriter() throws {
        let dir = try JournalTempDir()
        let plan = JournalFixture.mixedPlan()
        var failSync = false
        let writer = try JournalWriter(
            folder: dir.url, begin: JournalFixture.begin(count: plan.count), operations: plan,
            faultHook: { step in
                if failSync, step == .sync { throw InjectedFault() }
            })
        try writer.markDone(0)
        failSync = true
        #expect(throws: InjectedFault.self) { try writer.finish() }
        #expect(throws: JournalError.writerFailed) { try writer.rollback() }
        #expect(throws: JournalError.writerFailed) { try writer.markDone(1) }
    }

    /// Review A-7: a valid path of 4,096 bytes, all control bytes but the slashes, encodes to
    /// six bytes per byte. The writer takes it and the reader reads it back.
    @Test func longestControlBytePathFits() throws {
        let part = String(repeating: "\u{1}", count: 254)
        var path = Array(repeating: part, count: 16).joined(separator: "/")
        path +=
            "/"
            + String(repeating: "\u{1}", count: JournalFormat.maxPathBytes - path.utf8.count - 1)
        #expect(path.utf8.count == JournalFormat.maxPathBytes)
        let op = JournalOperation(
            seq: 0, op: .write, path: path,
            before: .file(hash: JournalFixture.hash(1), mode: 0o644),
            after: .file(hash: JournalFixture.hash(2), mode: 0o755))
        let line = try JournalRecord.plan(op).encodedLine()
        #expect(line.count > 6 * 4000)
        let dir = try JournalTempDir()
        let writer = try JournalWriter(
            folder: dir.url, begin: JournalFixture.begin(count: 1), operations: [op])
        try writer.markDone(0)
        try writer.finish()
        guard case .complete(let c) = try JournalReader.read(folder: dir.url) else {
            Issue.record("expected complete")
            return
        }
        #expect(c.operations == [op])
    }

    /// The reserve of review A-2 equals the bytes the marks and closing records really take,
    /// across the points where the sequence numbers gain a digit.
    @Test func tailBytesMatchEncoding() throws {
        var encoded = 0
        var checked: [Int: Int] = [:]
        for seq in 0...1_001 {
            if [0, 1, 9, 10, 11, 99, 100, 1_000, 1_001].contains(seq) {
                checked[seq] = encoded
            }
            encoded += try JournalRecord.done(seq: seq).encodedLine().count
        }
        let closing =
            try JournalRecord.end.encodedLine().count + JournalRecord.rollback.encodedLine().count
        for (count, bytes) in checked {
            #expect(
                try JournalWriter.tailBytes(operationCount: count) == bytes + closing, "\(count)")
        }
    }

    /// Review A-12: a `write` may carry the temporary name it will use. It is written, read
    /// back, and checked as one path part of the form `.aviary-tmp-` and 16 hex digits.
    @Test func tempNameRoundTripAndChecks() throws {
        let good = ".aviary-tmp-0123456789abcdef"
        var plan = JournalFixture.mixedPlan()
        plan[3].tempName = good
        plan[4].tempName = ".aviary-tmp-ffffffffffffffff"
        let dir = try JournalTempDir()
        let writer = try JournalWriter(
            folder: dir.url, begin: JournalFixture.begin(count: plan.count), operations: plan)
        try writer.finish()
        guard case .complete(let c) = try JournalReader.read(folder: dir.url) else {
            Issue.record("expected complete")
            return
        }
        #expect(c.operations == plan)
        #expect(c.operations[3].tempName == good)
        let text = String(decoding: try dir.contents(), as: UTF8.self)
        #expect(text.contains(#""tempName":".aviary-tmp-0123456789abcdef""#))

        // Negative: names recovery must never remove, and a temp name on another operation.
        let badNames = [
            "a/\(good)", "../\(good)", "/\(good)", "\(good)/", ".aviary-tmp-0123456789ABCDEF",
            ".aviary-tmp-0123456789abcde", ".aviary-tmp-0123456789abcdef0", "main.swift",
            ".aviary-tmp-0123456789abcde\u{0}", ".", "..", "", ".aviary-tmp-0123456789abcd\u{e9}",
        ]
        let refusedDir = try JournalTempDir()
        for name in badNames {
            var p = JournalFixture.mixedPlan()
            p[3].tempName = name
            #expect(throws: JournalError.self, "\(Array(name.utf8))") {
                _ = try JournalWriter(
                    folder: refusedDir.url, begin: JournalFixture.begin(count: p.count),
                    operations: p)
            }
        }
        for index in [1, 2, 5] {
            var p = JournalFixture.mixedPlan()
            p[index].tempName = good
            #expect(throws: JournalError.self, "op \(index)") {
                _ = try JournalWriter(
                    folder: refusedDir.url, begin: JournalFixture.begin(count: p.count),
                    operations: p)
            }
        }
        #expect(!FileManager.default.fileExists(atPath: refusedDir.journal.path))

        // The reader refuses the same names written by hand.
        let begin1 = try JournalRecord.begin(JournalFixture.begin(count: 1)).encodedLine()
        let h = JournalFixture.hash(2)
        for name in ["a/\(good)", "main.swift"] {
            let json =
                #"{"after":{"hash":"\#(h)","kind":"file","mode":420},"op":"write","path":"a","seq":0,"tempName":"\#(name)","type":"plan","v":1}"#
            let result = JournalReader.parse(begin1 + JournalFixture.line(json))
            guard case .damaged(let d) = result, d.kind == .invalidRecord, d.line == 2 else {
                Issue.record("\(name): \(result)")
                continue
            }
        }
    }

    /// A path of exactly `length` bytes, unique for `seq`, in parts of at most 200 bytes.
    private func sizedPath(seq: Int, length: Int) -> String {
        var bytes = Array("s\(seq)/".utf8)
        var run = 0
        while bytes.count < length {
            if run == 200, bytes.count < length - 1 {
                bytes.append(UInt8(ascii: "/"))
                run = 0
            } else {
                bytes.append(UInt8(ascii: "x"))
                run += 1
            }
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    private func sizedOp(seq: Int, length: Int) -> JournalOperation {
        JournalOperation(
            seq: seq, op: .write, path: sizedPath(seq: seq, length: length), before: nil,
            after: .file(hash: JournalFixture.hash(seq), mode: 0o644))
    }

    /// Bytes on disk for a plan once every mark and both closing records are written.
    private func fullSize(_ ops: [JournalOperation]) throws -> Int {
        var total = try JournalRecord.begin(JournalFixture.begin(count: ops.count)).encodedLine()
            .count
        for op in ops {
            total += try JournalRecord.plan(op).encodedLine().count
            total += try JournalRecord.done(seq: op.seq).encodedLine().count
        }
        total += try JournalRecord.end.encodedLine().count
        total += try JournalRecord.rollback.encodedLine().count
        return total
    }

    /// Review A-2: the writer's size guard counts one mark per operation plus `end` and
    /// `rollback`. A plan that fills the limit exactly is accepted, marked in full and read
    /// back; one byte more is refused before any byte is written.
    @Test func sizeGuardReservesRoomForMarks() throws {
        let limit = JournalFormat.maxFileBytes
        let base = 3800
        // Grow the plan with paths of `base` bytes while the next one still fits.
        var ops: [JournalOperation] = []
        let fixed = try fullSize([])
        var total = fixed + 8  // The count in `begin` gains digits; settled below.
        while true {
            let next = sizedOp(seq: ops.count, length: base)
            let size =
                try JournalRecord.plan(next).encodedLine().count
                + JournalRecord.done(seq: next.seq).encodedLine().count
            if total + size > limit { break }
            ops.append(next)
            total += size
        }
        total = try fullSize(ops)
        // Take up the slack: a last operation, or a longer path in the last one.
        var slack = limit - total
        let probe = sizedOp(seq: ops.count, length: 16)
        let probeSize =
            try JournalRecord.plan(probe).encodedLine().count
            + JournalRecord.done(seq: probe.seq).encodedLine().count
        // One more operation does not change the digits of the count (about 17,000).
        if slack >= probeSize {
            ops.append(sizedOp(seq: ops.count, length: 16 + slack - probeSize))
            slack = 0
        }
        if slack > 0 {
            let last = ops.count - 1
            ops[last] = sizedOp(seq: last, length: base + slack)
        }
        #expect(try fullSize(ops) == limit)
        #expect(ops.allSatisfy { $0.path.utf8.count <= JournalFormat.maxPathBytes })

        // One byte over: refused, and no journal file is made.
        var over = ops
        over[0] = sizedOp(seq: 0, length: base + 1)
        // One ASCII byte more in one path: one byte more in the file.
        #expect(over[0].path.utf8.count == ops[0].path.utf8.count + 1)
        let refusedDir = try JournalTempDir()
        #expect(throws: JournalError.self) {
            _ = try JournalWriter(
                folder: refusedDir.url, begin: JournalFixture.begin(count: over.count),
                operations: over)
        }
        #expect(!FileManager.default.fileExists(atPath: refusedDir.journal.path))

        // Exactly at the limit: accepted, marked in full, read back.
        let dir = try JournalTempDir()
        let writer = try JournalWriter(
            folder: dir.url, begin: JournalFixture.begin(count: ops.count), operations: ops)
        for seq in 0..<ops.count { try writer.markDone(seq) }
        try writer.finish()
        let attrs = try FileManager.default.attributesOfItem(atPath: dir.journal.path)
        #expect((attrs[.size] as? NSNumber)?.intValue ?? .max <= limit)
        guard case .complete(let c) = try JournalReader.read(folder: dir.url) else {
            Issue.record("expected complete")
            return
        }
        #expect(c.operations.count == ops.count)
        #expect(c.marked.count == ops.count)
    }

    /// Debug build, with the other tests running at the same time and syncing to the same
    /// disk: the best of three attempts must stay under five seconds.
    @Test func tenThousandOperationsInWellUnderFiveSeconds() throws {
        let plan = JournalFixture.writePlan(count: 10_000)
        let clock = ContinuousClock()
        var best = Duration.seconds(3600)
        for _ in 0..<3 {
            let dir = try JournalTempDir()
            let elapsed = try clock.measure {
                let writer = try JournalWriter(
                    folder: dir.url, begin: JournalFixture.begin(count: plan.count),
                    operations: plan)
                for seq in 0..<plan.count { try writer.markDone(seq) }
                try writer.finish()
                guard case .complete(let c) = try JournalReader.read(folder: dir.url) else {
                    Issue.record("expected complete")
                    return
                }
                #expect(c.operations.count == 10_000)
                #expect(c.marked.count == 10_000)
            }
            best = min(best, elapsed)
            if best < .milliseconds(500) { break }
        }
        #expect(best < .seconds(5), "best of three took \(best)")
    }
}
