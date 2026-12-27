import AviaryKit
import Foundation
import Synchronization
import Testing

@testable import AviaryWorkspace

/// The joining of an agent's state at a save.
@Suite struct AgentStateJoinTests {
    private static let folder = ".claude/projects/web/"
    private static let memory = folder + "memory/a.md"
    private static let talk = folder + "00000000-0000-4000-8000-000000000001.jsonl"

    /// One project and agent in a temporary data folder.
    private final class Place {
        let base: String
        var store: AgentStateStore
        static let persist = ["~/.claude/projects", "~/.claude/CLAUDE.md"]
        static let memoryPaths = [".claude/projects", ".claude/CLAUDE.md"]

        init(limits: AgentStateLimits = .standard) throws {
            base = NSTemporaryDirectory() + "aviary-join-\(UUID().uuidString)"
            try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
            store = AgentStateStore(storageRoot: base, limits: limits)
        }

        deinit { try? FileManager.default.removeItem(atPath: base) }

        var folder: String { base + "/projects/p/agent-state/a" }

        /// What a run that starts now is given: the files, and the base of its save.
        func start(_ store: AgentStateStore? = nil) throws -> (
            files: [String: String], base: AgentStateBase
        ) {
            switch try (store ?? self.store).load(
                projectID: "p", agentID: "a", persist: Self.persist, memoryPaths: Self.memoryPaths)
            {
            case .none: return ([:], AgentStateBase())
            case .damaged(let warning): throw AviaryError(.invalidState, message: warning)
            case .ready(let snapshot):
                defer { snapshot.close() }
                var files: [String: String] = [:]
                var path = ""
                try snapshot.send { event in
                    switch event {
                    case .file(let header):
                        path = header.path
                        files[path] = ""
                    case .bytes(let data):
                        files[path, default: ""] += String(decoding: data, as: UTF8.self)
                    case .end: break
                    }
                }
                return (files, snapshot.base)
            }
        }

        /// A run that was given `base` ends with `files`.
        @discardableResult
        func end(
            _ files: [String: String], base: AgentStateBase?, run: String = "run_x",
            skipped: Int = 0, now: Date = Date()
        ) throws -> AgentStateSave {
            let save = try store.beginSave(
                projectID: "p", agentID: "a", persist: Self.persist, now: now,
                base: base, memoryPaths: Self.memoryPaths, runID: run)
            var total = 0
            for (path, text) in files.sorted(by: { $0.key < $1.key }) {
                let data = Data(text.utf8)
                try save.file(.init(path: path, mode: 0o600, byteCount: UInt64(data.count)))
                try save.bytes(data)
                total += data.count
            }
            try save.finish(
                count: UInt64(files.count), totalBytes: UInt64(total), skipped: skipped)
            return save
        }

        /// Two runs begin with `base`. One ends with `now`, then the other with `run`.
        func twoRuns(
            base: [String: String], now: [String: String], run: [String: String]
        ) throws -> (files: [String: String], save: AgentStateSave) {
            try end(base, base: AgentStateBase(), run: "run_0")
            let given = try start().base
            try end(now, base: given, run: "run_1")
            let save = try end(run, base: given, run: "run_2")
            return (try start().files, save)
        }
    }

    // MARK: The table

    /// Each row of the table, in both columns: what another run made of the file, what this run
    /// made of it, and what is stored then. `nil` is no file.
    @Test(
        arguments: [
            // Unchanged by the run: stays as it is now.
            ("b", "b", "b", "b"), ("b", "n", "b", "n"), ("b", nil, "b", nil),
            // Changed by the run.
            ("b", "b", "r", "r"), ("b", nil, "r", "r"), ("b", "r", "r", "r"),
            // New in the run.
            (nil, nil, "r", "r"), (nil, "r", "r", "r"),
            // Removed by the run.
            ("b", "b", nil, nil), ("b", "n", nil, "n"), ("b", nil, nil, nil),
            // New in the other run.
            (nil, "n", nil, "n"),
        ] as [(String?, String?, String?, String?)])
    func eachRowOfTheTable(base: String?, now: String?, run: String?, stored: String?) throws {
        for path in [Self.memory, Self.talk, Self.folder + "todo.json"] {
            let place = try Place()
            func files(_ text: String?) -> [String: String] {
                var out = [Self.folder + "same.md": "same\n"]
                out[path] = text
                return out
            }
            let (got, save) = try place.twoRuns(
                base: files(base), now: files(now), run: files(run))
            #expect(got == files(stored), "\(path)")
            #expect(save.report == AgentStateJoinReport())
        }
    }

    /// Changed by both, another kind than memory: the later last change stays, and it is said.
    @Test(arguments: [("09", "10", "run"), ("10", "09", "now"), ("", "", "run")])
    func ofTwoChangedConversationsTheLaterStays(now: String, run: String, wins: String) throws {
        func talk(_ hour: String, _ who: String) -> String {
            hour.isEmpty
                ? "{\"by\":\"\(who)\"}\n"
                : "{\"by\":\"\(who)\",\"timestamp\":\"2026-12-24T\(hour):00:00.000Z\"}\n"
        }
        for base in [[:], [Self.talk: "{}\n"]] {
            let (got, save) = try Place().twoRuns(
                base: base, now: [Self.talk: talk(now, "now")], run: [Self.talk: talk(run, "run")])
            #expect(got == [Self.talk: wins == "now" ? talk(now, "now") : talk(run, "run")])
            #expect(save.report.replaced == 1)
            #expect(save.report.notes.count == 1)
        }
    }

    // MARK: Memory by lines

    @Test func changesAtDifferentPlacesAreBothTaken() throws {
        let (got, save) = try Place().twoRuns(
            base: [Self.memory: "1\n2\n3\n4\n5\n6\n"],
            now: [Self.memory: "0\n1\n2\n3\n4\n6\n"],
            run: [Self.memory: "1\nTWO\n3\n4\n5\n6\n7\n"])
        #expect(got == [Self.memory: "0\n1\nTWO\n3\n4\n6\n7\n"])
        #expect(save.report.joined == 1)
    }

    @Test func whereBothChangedTheSameLinesBothStayUnderTheNameOfTheirRun() throws {
        let (got, _) = try Place().twoRuns(
            base: [Self.memory: "head\nold\nfoot\n"], now: [Self.memory: "head\nfirst\nfoot\n"],
            run: [Self.memory: "head\nsecond\nfoot\n"])
        #expect(
            got[Self.memory] == """
                head
                <!-- Aviary: from run run_1 -->
                first
                <!-- Aviary: from run run_2 -->
                second
                foot

                """)
    }

    /// The name is that of the run that wrote the text, not of the last run that saved.
    @Test func theNameIsOfTheRunThatWroteTheText() throws {
        let place = try Place()
        try place.end([Self.memory: "old\n"], base: nil, run: "run_0")
        let given = try place.start().base
        try place.end([Self.memory: "first\n"], base: given, run: "run_1")
        try place.end([Self.memory: "old\n", Self.talk: "{}\n"], base: given, run: "run_2")
        try place.end([Self.memory: "third\n"], base: given, run: "run_3")
        let text = try #require(try place.start().files[Self.memory])
        #expect(text.contains("from run run_1 -->\nfirst\n"))
        #expect(text.contains("from run run_3 -->\nthird\n"))
    }

    /// Both runs made the file: no base, and no line is lost.
    @Test func aNewFileOfTheSameNameIsJoinedWithoutABase() throws {
        let (got, _) = try Place().twoRuns(
            base: [:], now: [Self.memory: "a\nx\n"], run: [Self.memory: "a\ny\n"])
        let lines = try #require(got[Self.memory]).split(separator: "\n")
        #expect(lines.filter { !$0.hasPrefix("<!--") } == ["a", "x", "y"])
    }

    @Test func aChangeOfTheRunOutlivesARemovalByAnother() throws {
        let (got, _) = try Place().twoRuns(
            base: [Self.memory: "a\n"], now: [:], run: [Self.memory: "a\nb\n"])
        #expect(got == [Self.memory: "a\nb\n"])
    }

    /// Any three texts: a line that one side added is in the result, whatever the other did.
    @Test func noAddedLineIsEverLost() {
        var random = SystemRandomNumberGenerator()
        for round in 0..<3_000 {
            func text(_ lines: [String]) -> Data {
                Data(
                    (lines.joined(separator: "\n") + (Bool.random(using: &random) ? "\n" : "")).utf8
                )
            }
            func changed(_ lines: [String], _ mark: String) -> [String] {
                var out: [String] = []
                for (index, line) in lines.enumerated() {
                    switch Int.random(in: 0..<6, using: &random) {
                    case 0: break
                    case 1: out.append("\(mark)\(index)")
                    case 2: out += [line, "\(mark)+\(index)"]
                    default: out.append(line)
                    }
                }
                return out
            }
            // Few different lines, so that the same line stands at several places.
            let base = (0..<Int.random(in: 0..<9, using: &random)).map { _ in
                "\(Int.random(in: 0..<4, using: &random))"
            }
            let now = changed(base, "n")
            let run = changed(base, "r")
            var join = AgentStateLineJoin()
            let out = join.join(
                base: text(base), now: text(now), run: text(run), nowLabel: "N", runLabel: "R")
            let lines = String(decoding: out, as: UTF8.self).split(separator: "\n").map(String.init)
            for line in now + run where line.first == "n" || line.first == "r" {
                #expect(lines.contains(line), "round \(round): \(base) \(now) \(run) \(lines)")
            }
            // One side alone is taken as it is.
            var one = AgentStateLineJoin()
            let alone = one.join(
                base: text(base), now: Data(text(base)), run: text(run), nowLabel: "N",
                runLabel: "R")
            #expect(
                String(decoding: alone, as: UTF8.self).split(separator: "\n").map(String.init)
                    == run)
        }
    }

    /// Texts too large for a table count as changed in one piece: nothing is dropped.
    @Test func hugeTextsAreJoinedWithoutATable() {
        let now = Data((0..<8_000).flatMap { "n\($0)\n".utf8 })
        let run = Data((0..<8_000).flatMap { "r\($0)\n".utf8 })
        let base = Data((0..<8_000).flatMap { "b\($0)\n".utf8 })
        var join = AgentStateLineJoin()
        let out = join.join(base: base, now: now, run: run, nowLabel: "N", runLabel: "R")
        #expect(out == Data("N\n".utf8) + now + Data("R\n".utf8) + run)
    }

    @Test(arguments: [(40_000, true), (20_000, false)])
    func aJoinedTextOver64KiBGoesBeside(size: Int, beside: Bool) throws {
        let now = "n\n" + String(repeating: "n", count: size)
        let run = "r\n" + String(repeating: "r", count: size)
        let place = try Place()
        let (got, save) = try place.twoRuns(
            base: [Self.memory: "b\n"], now: [Self.memory: now], run: [Self.memory: run])
        #expect(save.report.beside == (beside ? 1 : 0))
        #expect(got.count == (beside ? 2 : 1))
        if beside {
            #expect(got[Self.memory] == run)
            let other = try #require(got.first { $0.key != Self.memory })
            #expect(other.value == now)
            #expect(
                other.key.hasPrefix(Self.folder + "memory/a.other-") && other.key.hasSuffix(".md"))
        }
    }

    /// The same text beside the same file is not put there twice.
    @Test func theSameTextGoesBesideOnce() throws {
        let place = try Place()
        let large = String(repeating: "n", count: 70_000)
        try place.end([Self.memory: large], base: nil)
        try place.end([Self.memory: large + "1"], base: nil)
        let first = try place.start().files
        #expect(first.count == 2)
        try place.end([Self.memory: large], base: nil)
        try place.end([Self.memory: large + "1"], base: nil)
        #expect(try place.start().files.count == 3)
        try place.end([Self.memory: large], base: nil)
        #expect(try place.start().files.count == 3)
    }

    /// A memory file that is an entry by itself has no allowed name beside it: the stored text
    /// stays, too large to join or not.
    @Test(arguments: [70_000, 1])
    func aFileEntryWithoutAPlaceBesideKeepsTheStoredText(size: Int) throws {
        let path = ".claude/CLAUDE.md"
        let place = try Place()
        place.store.joinTime = .zero
        let stored = String(repeating: "n", count: size)
        let (got, save) = try place.twoRuns(base: [:], now: [path: stored], run: [path: "r\n"])
        #expect(got == [path: stored])
        #expect(save.report.runLeftOut == 1 && save.report.replaced == 0)
        #expect(save.report.notes.contains { $0.contains("no place for both") })
    }

    // MARK: Places, limits, the base

    /// A file where the other state has a folder can't be restored: the run's stays, memory moves.
    @Test func aFileAndAFolderOfOneNameDoNotStopTheSave() throws {
        let upper = Self.folder + "memory/x.md"
        for (now, run) in [(upper, upper + "/y.md"), (upper + "/y.md", upper)] {
            let (got, save) = try Place().twoRuns(base: [:], now: [now: "n\n"], run: [run: "r\n"])
            #expect(got[run] == "r\n")
            #expect(got.count == 2 && got.values.contains("n\n"))
            #expect(save.report.beside == 1)
        }
    }

    @Test func pastTheLimitsTheOldestConversationsAreLeftOutAndNeverMemory() throws {
        func talk(_ day: Int) -> String {
            "{\"timestamp\":\"2026-12-\(day)T00:00:00.000Z\"}" + String(repeating: " ", count: 50)
                + "\n"
        }
        let bytes = UInt64(talk(10).utf8.count)
        for limits in [
            AgentStateLimits(
                maxFiles: 100, maxFileBytes: 1_000, maxTotalBytes: bytes * 2 + 20,
                maxPathBytes: 1_024),
            AgentStateLimits(
                maxFiles: 4, maxFileBytes: 1_000, maxTotalBytes: 10_000, maxPathBytes: 1_024),
        ] {
            let (got, save) = try Place(limits: limits).twoRuns(
                base: [:],
                now: [
                    Self.memory: "n\n", Self.folder + "1.jsonl": talk(12),
                    Self.folder + "2.jsonl": talk(10),
                ],
                run: [
                    Self.folder + "memory/b.md": "r\n", Self.folder + "3.jsonl": talk(11),
                ])
            let left = got.keys.sorted()
            #expect(got[Self.memory] == "n\n" && got[Self.folder + "memory/b.md"] == "r\n")
            #expect(
                left.contains(Self.folder + "1.jsonl") && !left.contains(Self.folder + "2.jsonl"))
            // Down to three quarters of the limits, so one conversation is left.
            #expect(!left.contains(Self.folder + "3.jsonl") && save.report.leftOut == 2)
            #expect(save.report.notes.first?.contains("left out") == true)
        }
    }

    /// The guest refuses a whole save past a limit, so a joined state leaves room for the next run.
    @Test func aStateCutToItsLimitLeavesRoomForTheNextRun() throws {
        func talk(_ day: Int) -> String {
            "{\"timestamp\":\"2026-12-\(day)T00:00:00.000Z\"}\n"
        }
        let place = try Place(
            limits: AgentStateLimits(
                maxFiles: 8, maxFileBytes: 1_000, maxTotalBytes: 10_000, maxPathBytes: 1_024))
        func talks(_ days: ClosedRange<Int>) -> [String: String] {
            Dictionary(uniqueKeysWithValues: days.map { (Self.folder + "\($0).jsonl", talk($0)) })
        }
        _ = try place.end(talks(10...14), base: AgentStateBase())
        _ = try place.end(talks(15...19), base: AgentStateBase())
        let given = try place.start()
        #expect(given.files == talks(14...19))
        // The next run hands back what it was given and one file more.
        let more = given.files.merging([Self.memory: "m\n"]) { old, _ in old }
        try place.end(more, base: given.base)
        #expect(try place.start().files == more)
    }

    /// Memory of two runs past the limit: the stored one stays, the run's own comes in while it
    /// fits, and so does its conversation. The save does not fail.
    @Test func memoryPastTheLimitCostsNeitherTheStoredMemoryNorTheWholeSave() throws {
        let place = try Place(
            limits: AgentStateLimits(
                maxFiles: 100, maxFileBytes: 100, maxTotalBytes: 100, maxPathBytes: 1_024))
        let old = String(repeating: "n", count: 40)
        try place.end([Self.memory: old], base: AgentStateBase())
        let save = try place.end(
            [
                Self.folder + "memory/b.md": String(repeating: "r", count: 80),
                Self.folder + "memory/c.md": "c\n", Self.talk: "{\"a\":1}\n",
            ], base: AgentStateBase())
        #expect(
            try place.start().files
                == [Self.memory: old, Self.folder + "memory/c.md": "c\n", Self.talk: "{\"a\":1}\n"])
        #expect(save.report.memoryLeftOut == 1 && save.report.leftOut == 0)
        #expect(save.report.notes.contains { $0.contains("What was stored") })
    }

    /// A joined text that does not fit leaves the stored one.
    @Test func aJoinedMemoryPastTheLimitLeavesTheStoredOne() throws {
        let place = try Place(
            limits: AgentStateLimits(
                maxFiles: 100, maxFileBytes: 100, maxTotalBytes: 100, maxPathBytes: 1_024))
        let old = String(repeating: "n", count: 60) + "\n"
        try place.end([Self.memory: old], base: AgentStateBase())
        let save = try place.end(
            [Self.memory: String(repeating: "r", count: 60) + "\n"], base: AgentStateBase())
        #expect(try place.start().files == [Self.memory: old])
        #expect(save.report.memoryLeftOut == 1)
    }

    /// A long last line without a time does not make the conversation of today the oldest.
    @Test func aConversationWithALongLastLineKeepsItsTime() throws {
        func talk(_ day: Int, _ long: Int) -> String {
            "{\"timestamp\":\"2026-12-\(day)T00:00:00.000Z\"}\n{\"text\":\""
                + String(repeating: "x", count: long) + "\"}\n"
        }
        let place = try Place(
            limits: AgentStateLimits(
                maxFiles: 4, maxFileBytes: 1 << 20, maxTotalBytes: 1 << 20, maxPathBytes: 1_024))
        let (now, run) = (Self.folder + "now", Self.folder + "run")
        let (got, _) = try place.twoRuns(
            base: [:], now: [now + "1.jsonl": talk(12, 1), now + "2.jsonl": talk(11, 1)],
            run: [
                run + "1.jsonl": talk(20, 70_000), run + "2.jsonl": talk(10, 1),
                run + "3.jsonl": talk(13, 1),
            ])
        #expect(got.keys.sorted() == [now + "1.jsonl", run + "1.jsonl", run + "3.jsonl"])
    }

    /// A guest writes the times. One still to come wins over nothing.
    @Test func aTimeInTheFutureCountsAsNow() throws {
        func talk(_ month: String) -> String {
            "{\"timestamp\":\"2099-\(month)-01T00:00:00.000Z\"}\n"
        }
        let (got, save) = try Place().twoRuns(
            base: [Self.talk: "{}\n"], now: [Self.talk: talk("02")], run: [Self.talk: talk("01")])
        #expect(got == [Self.talk: talk("01")] && save.report.replaced == 1)
    }

    /// The guest leaves out a link or a file of another owner. Then a missing file may still be
    /// there, so none counts as deleted, also when no other run saved.
    @Test(arguments: [false, true])
    func aFileTheGuestLeftOutIsNotDeleted(another: Bool) throws {
        let kept = Self.folder + "memory/kept.md"
        for (skipped, stays) in [(1, true), (0, false)] {
            let place = try Place()
            try place.end([Self.memory: "a\n", kept: "k\n"], base: AgentStateBase())
            let given = try place.start().base
            if another {
                try place.end([Self.memory: "a\n", kept: "k\n", Self.talk: "{}\n"], base: given)
            }
            let save = try place.end([Self.memory: "a\n"], base: given, skipped: skipped)
            #expect((try place.start().files[kept] == "k\n") == stays)
            #expect(save.report.missingKept == (stays ? 1 : 0))
            #expect(save.report.notes.contains { $0.contains("does not count") } == stays)
        }
    }

    // MARK: A hostile guest

    /// Lines alike in their first bytes are told apart by all of them.
    @Test func linesAlikeAtTheirStartDoNotCollide() {
        let start = String(repeating: "x", count: 100)
        let one = AgentStateLineJoin.key(Data((start + "a").utf8))
        let two = AgentStateLineJoin.key(Data((start + "b").utf8))
        #expect(one.hashValue != two.hashValue)
    }

    /// Without time to compare, both texts stay whole. Past the most that go beside, the stored
    /// text stays and the run's is left out: a hostile run must not be able to push it away.
    @Test func pastTheDeadlineNoStoredTextIsLostAndTheNumberBesideIsBounded() throws {
        let place = try Place()
        place.store.joinTime = .zero
        let count = AgentStateJoin.mostBeside + 5
        func files(_ text: String) -> [String: String] {
            Dictionary(
                uniqueKeysWithValues: (0..<count).map { (Self.folder + "memory/\($0).md", text) })
        }
        let (got, save) = try place.twoRuns(
            base: files("1\n2\n3\n"), now: files("ONE\n2\n3\n"), run: files("1\n2\nTHREE\n"))
        #expect(got.values.count { $0 == "1\n2\nTHREE\n" } == AgentStateJoin.mostBeside)
        #expect(got.values.count { $0 == "ONE\n2\n3\n" } == count)
        #expect(save.report.joined == 0 && save.report.beside == AgentStateJoin.mostBeside)
        #expect(save.report.runLeftOut == 5 && save.report.replaced == 0)
    }

    /// The same where one state has files and the other has folders of their names.
    @Test(arguments: [false, true])
    func manyFilesWhereTheRunHasFoldersKeepEveryStoredText(turned: Bool) throws {
        let count = AgentStateJoin.mostBeside + 5
        func files(_ tail: String, _ text: String) -> [String: String] {
            Dictionary(
                uniqueKeysWithValues: (0..<count).map {
                    (Self.folder + "memory/\($0).md" + tail, text + "\($0)\n")
                })
        }
        let (got, save) = try Place().twoRuns(
            base: [:], now: files(turned ? "/y.md" : "", "n"),
            run: files(turned ? "" : "/y.md", "r"))
        #expect(got.values.count { $0.hasPrefix("n") } == count)
        #expect(got.values.count { $0.hasPrefix("r") } == AgentStateJoin.mostBeside)
        #expect(save.report.runLeftOut == 5)
    }

    /// Reading back for a time ends after 4 MiB: then the time of the save counts.
    @Test func aTimeFarFromTheEndIsNotLookedFor() throws {
        func talk(_ day: Int, _ long: Int) -> String {
            "{\"timestamp\":\"2026-12-\(day)T00:00:00.000Z\"}\n"
                + String(repeating: "x", count: long)
        }
        let place = try Place(
            limits: AgentStateLimits(
                maxFiles: 2, maxFileBytes: 8 << 20, maxTotalBytes: 32 << 20, maxPathBytes: 1_024))
        let far = Self.folder + "far.jsonl"
        let (got, _) = try place.twoRuns(
            base: [:], now: [Self.talk: talk(12, 1)],
            run: [far: talk(10, AgentStateJoin.maxTimeBytes + 1)])
        #expect(got.keys.sorted() == [far])
    }

    /// The deadline is asked at each line, not only between two reads.
    @Test func theSearchForATimeEndsAtTheDeadline() {
        let text = Data(("{\"timestamp\":\"2026-12-10T00:00:00Z\"}\n{\n{\n{\n{\n").utf8)
        #expect(AgentSessionFinder.lastTime(text) != nil)
        var lines = 0
        let time = AgentSessionFinder.lastTime(text) {
            lines += 1
            return lines > 3
        }
        #expect(time == nil && lines == 4)
    }

    /// A stored time of the year 2099 counts as the time of its own save, so a real later one wins.
    @Test func aStoredTimeInTheFutureLosesToARealLaterOne() throws {
        func talk(_ time: String) -> String { "{\"timestamp\":\"\(time)T00:00:00Z\"}\n" }
        func day(_ text: String) throws -> Date {
            try #require(AgentSessionFinder.parseTime(text + "T00:00:00Z"))
        }
        let place = try Place()
        try place.end([Self.talk: talk("2099-01-01")], base: nil, now: try day("2026-12-10"))
        try place.end([Self.talk: talk("2026-12-11")], base: nil, now: try day("2026-12-12"))
        #expect(try place.start().files == [Self.talk: talk("2026-12-11")])
    }

    /// Nearly full counts as full, and memory of the run leaves the same room as the rest.
    @Test func aNearlyFullStateIsCutAndTheRunsMemoryLeavesRoomToo() throws {
        let place = try Place(
            limits: AgentStateLimits(
                maxFiles: 100, maxFileBytes: 100, maxTotalBytes: 100, maxPathBytes: 1_024))
        let old = String(repeating: "n", count: 70)
        try place.end([Self.memory: old], base: AgentStateBase())
        let save = try place.end(
            [
                Self.folder + "memory/b.md": String(repeating: "r", count: 25),
                Self.folder + "memory/c.md": "c\n",
            ], base: AgentStateBase())
        #expect(
            try place.start().files == [Self.memory: old, Self.folder + "memory/c.md": "c\n"])
        #expect(save.report.memoryLeftOut == 1)
    }

    /// Each line is looked up by its SHA-256.
    @Test func everyLineIsLookedUpByItsHash() {
        var join = AgentStateLineJoin()
        var seen = 0
        join.keyOf = {
            seen += 1
            return AgentStateLineJoin.key($0)
        }
        _ = join.join(
            base: Data("1\n2\n".utf8), now: Data("1\n3\n".utf8), run: Data("1\n2\n4\n".utf8),
            nowLabel: "n", runLabel: "r")
        #expect(seen == 7)
    }

    /// A leftover whose lock cannot be tried is not deleted.
    @Test func anOldFileThatCannotBeOpenedStays() throws {
        let place = try Place()
        try place.end([Self.memory: "a\n"], base: AgentStateBase())
        let name = place.folder + "/" + AgentStateStore.temporaryPrefix + "shut"
        #expect(FileManager.default.createFile(atPath: name, contents: Data("t".utf8)))
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-3_600), .posixPermissions: 0],
            ofItemAtPath: name)
        _ = try place.start()
        #expect(FileManager.default.fileExists(atPath: name))
    }

    /// The file of a save that waits long is no leftover, however old it is.
    @Test func theFileOfASaveThatStillLivesIsNotRemoved() throws {
        let place = try Place()
        let save = try place.store.beginSave(
            projectID: "p", agentID: "a", persist: Place.persist, base: AgentStateBase(),
            memoryPaths: Place.memoryPaths)
        try save.file(.init(path: Self.memory, mode: 0o600, byteCount: 2))
        try save.bytes(Data("a\n".utf8))
        let names = try FileManager.default.contentsOfDirectory(atPath: place.folder)
        #expect(names.count == 1)
        for name in names {
            try FileManager.default.setAttributes(
                [.modificationDate: Date().addingTimeInterval(-3_600)],
                ofItemAtPath: place.folder + "/" + name)
        }
        // A run that starts meanwhile clears the leftovers.
        #expect(try place.start().files.isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: place.folder) == names)
        try save.finish(count: 1, totalBytes: 2)
        #expect(try place.start().files == [Self.memory: "a\n"])
    }

    /// A damaged state that cannot be kept is not written over: the save stops.
    @Test func aDamagedStateThatCannotBeKeptStopsTheSave() throws {
        let place = try Place()
        try place.end([Self.memory: "a\n"], base: AgentStateBase())
        let file = URL(fileURLWithPath: place.folder + "/state.bin")
        try Data("AVIARYST".utf8).write(to: file)
        try FileManager.default.createDirectory(
            atPath: place.folder + "/state.bad/x", withIntermediateDirectories: true)
        #expect(throws: AviaryError.self) {
            try place.end([Self.memory: "b\n"], base: AgentStateBase())
        }
        #expect(try Data(contentsOf: file) == Data("AVIARYST".utf8))
        #expect(
            try FileManager.default.contentsOfDirectory(atPath: place.folder).sorted()
                == ["state.bad", "state.bin"])
    }

    /// After an update of Aviary no base is known: nothing is lost.
    @Test func anUnknownBaseLosesNothing() throws {
        let place = try Place()
        try place.end([Self.memory: "a\nb\n", Self.talk: "{}\n"], base: AgentStateBase())
        try place.end([Self.memory: "a\nc\n"], base: nil)
        let got = try place.start().files
        #expect(got[Self.talk] == "{}\n")
        let lines = try #require(got[Self.memory]).split(separator: "\n")
        #expect(lines.contains("a") && lines.contains("b") && lines.contains("c"))
    }

    /// The base beside a disk is the base of a later run on that disk, and after a save it is what
    /// the save took in, so a second save from the disk brings in only what is new.
    @Test func theBaseGoesWithTheDisk() throws {
        let place = try Place()
        try place.end([Self.memory: "1\n2\n3\n4\n"], base: AgentStateBase())
        let given = try place.start().base
        #expect(place.store.keptBase(vm: "vm_1") == nil)
        place.store.keepBase(given, vm: "vm_1")
        #expect(place.store.keptBase(vm: "vm_1") == nil, "it makes no folder")
        try FileManager.default.createDirectory(
            atPath: place.base + "/vms/vm_1", withIntermediateDirectories: true)
        place.store.keepBase(given, vm: "vm_1")
        #expect(place.store.keptBase(vm: "vm_1") == given)
        #expect(place.store.keptBase(vm: "../vm_1") == nil)

        try place.end([Self.memory: "1\n2\nother\n3\n4\n"], base: given)
        let save = try place.end(
            [Self.memory: "one\n2\n3\n4\n"], base: place.store.keptBase(vm: "vm_1"))
        place.store.keepBase(try #require(save.collected), vm: "vm_1")
        // The run on the kept disk goes on from its own files, not from the stored state.
        try place.end([Self.memory: "one\n2\n3\nfour\n"], base: place.store.keptBase(vm: "vm_1"))
        #expect(try place.start().files == [Self.memory: "one\n2\nother\n3\nfour\n"])

        try Data("{".utf8).write(
            to: URL(fileURLWithPath: place.base + "/vms/vm_1/agent-state-base.json"))
        #expect(place.store.keptBase(vm: "vm_1") == nil)
    }

    // MARK: A crash

    /// What is on the disk before each step of the write is what a crash there leaves. It is always
    /// a whole state: the old one until the rename, then the new one. The next save from there
    /// holds.
    @Test(arguments: [false, true])
    func aCrashAtAnyStepLeavesAWholeState(damaged: Bool) throws {
        let place = try Place()
        try place.end([Self.memory: "1\n2\n3\n"], base: AgentStateBase())
        let given = try place.start().base
        try place.end([Self.memory: "ONE\n2\n3\n"], base: given)
        let before = try place.start().files
        if damaged {
            let file = URL(fileURLWithPath: place.folder + "/state.bin")
            var bytes = try Data(contentsOf: file)
            bytes[bytes.count - 1] ^= 1
            try bytes.write(to: file)
        }
        let copies = Mutex<[AgentStateSaveStep: String]>([:])
        let (root, base) = (place.base, place.base + "-crash-")
        place.store.beforeSaveStep = { step in
            let copy = base + "\(step)"
            try? FileManager.default.copyItem(atPath: root, toPath: copy)
            copies.withLock { $0[step] = copy }
        }
        try place.end([Self.memory: "1\n2\nTHREE\n"], base: given)
        let after = try place.start().files
        #expect(after == [Self.memory: damaged ? "1\n2\nTHREE\n" : "ONE\n2\nTHREE\n"])
        let made = copies.withLock { $0 }
        defer { for copy in made.values { try? FileManager.default.removeItem(atPath: copy) } }
        #expect(
            Set(made.keys)
                == Set(AgentStateSaveStep.allCases.filter { damaged || $0 != .setAside }))
        for (step, copy) in made {
            let store = AgentStateStore(storageRoot: copy)
            if step == .cleanUp {
                #expect(try place.start(store).files == after, "\(step)")
            } else if damaged {
                #expect(throws: AviaryError.self, "\(step)") { try place.start(store) }
            } else {
                #expect(try place.start(store).files == before, "\(step)")
            }
        }
    }

    @Test func aDamagedStateIsKeptAsideAndSaid() throws {
        let place = try Place()
        try place.end([Self.memory: "a\n"], base: AgentStateBase())
        let given = try place.start().base
        let file = URL(fileURLWithPath: place.folder + "/state.bin")
        try Data("AVIARYST".utf8).write(to: file)
        let save = try place.end([Self.memory: "b\n"], base: given)
        #expect(save.report.notes.first?.contains("state.bad") == true)
        #expect(
            try Data(contentsOf: URL(fileURLWithPath: place.folder + "/state.bad"))
                == Data("AVIARYST".utf8))
        #expect(try place.start().files == [Self.memory: "b\n"])
    }

    /// Many saves at once: each waits for the state's lock, so none misses another.
    @Test func manySavesAtOnceAllCount() async throws {
        let place = try Place()
        let store = place.store
        try await withThrowingTaskGroup(of: Void.self) { group in
            for number in 0..<16 {
                group.addTask {
                    let save = try store.beginSave(
                        projectID: "p", agentID: "a", persist: Place.persist,
                        base: AgentStateBase(), memoryPaths: Place.memoryPaths,
                        runID: "run_\(number)")
                    let text = Data("\(number)\n".utf8)
                    try save.file(
                        .init(
                            path: Self.folder + "memory/\(number).md", mode: 0o600,
                            byteCount: UInt64(text.count)))
                    try save.bytes(text)
                    try save.finish(count: 1, totalBytes: UInt64(text.count))
                }
            }
            try await group.waitForAll()
        }
        #expect(try place.start().files.count == 16)
    }
}
