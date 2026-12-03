import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

@MainActor @Suite struct FileWritesTests {
    private static func call(
        _ id: Int, _ tool: String, _ input: String, seconds: Double, key: String? = nil,
        blobs: [String: RecordJSON]? = nil
    ) -> Event {
        TraceViewTests.event(
            id, .tool, seconds: seconds, toolUseId: key ?? "u\(id)", status: .running,
            summary: "\(tool) \(input.prefix(40))",
            ["phase": .string("call"), "tool": .string(tool), "input": .string(input)],
            blobs: blobs)
    }

    private static func result(_ id: Int, key: String, seconds: Double) -> Event {
        TraceViewTests.event(
            id, .tool, seconds: seconds, toolUseId: key, ["phase": .string("result")])
    }

    // MARK: The tables

    @Test func theToolTableHoldsTheWritingTools() {
        #expect(FileTools.writeTools == ["Edit", "Write", "MultiEdit", "NotebookEdit"])
    }

    @Test func memoryPathsAreTheAgentsMemory() {
        for path in [
            "/home/u/proj/CLAUDE.md", "/x/claude.md", "MEMORY.md", "/a/b/AGENTS.md",
            "/home/u/.claude/projects/p/memory/notes.md", "/home/u/.claude/memory/a/b.md",
        ] {
            #expect(FileTools.isMemory(path: path), "\\(path)")
        }
        for path in [
            "/home/u/proj/src/memory/store.swift", "/home/u/.claude/settings.json",
            "/home/u/proj/README.md", "", "/", "/x/CLAUDE.md.bak", "/home/u/memory/.claude/x.md",
        ] {
            #expect(!FileTools.isMemory(path: path), "\\(path)")
        }
    }

    // MARK: Reading a tool call

    @Test func anEditAWriteAndAMultiEditAreRead() {
        let edit = FileWrites.parse(
            input: #"{"file_path":"/p/a.swift","old_string":"a","new_string":"b"}"#)
        #expect(edit.path == "/p/a.swift" && edit.edit == .replace(old: "a", new: "b"))
        let write = FileWrites.parse(
            input: #"{"file_path":"/p/CLAUDE.md","content":"hello\nworld"}"#)
        #expect(write.edit == .write(content: "hello\nworld"))
        let multi = FileWrites.parse(
            input:
                #"{"file_path":"/p/a","edits":[{"old_string":"1","new_string":"2"},{"old_string":"3","new_string":"4"}]}"#
        )
        #expect(multi.edit == .multi([.replace(old: "1", new: "2"), .replace(old: "3", new: "4")]))
        let book = FileWrites.parse(input: #"{"notebook_path":"/p/n.ipynb","new_source":"x=1"}"#)
        #expect(book.path == "/p/n.ipynb" && book.edit == .write(content: "x=1"))
    }

    @Test func aCutInputStillGivesItsPath() {
        let cut = FileWrites.parse(
            input: #"{"file_path":"/p/a\"b.swift","old_string":"abc, and so"#)
        #expect(cut.path == "/p/a\"b.swift")
        #expect(cut.edit == .unknown(reason: FileWrites.cutReason))
        #expect(FileWrites.parse(input: nil).path == nil)
        #expect(FileWrites.parse(input: "").edit == .unknown(reason: FileWrites.notCapturedReason))
        #expect(FileWrites.parse(input: "not json at all").path == nil)
        let huge = String(repeating: "x", count: FileWrites.maxInputBytes + 1)
        #expect(FileWrites.parse(input: huge).edit == .unknown(reason: FileWrites.cutReason))
    }

    @Test func writesAreTheCallsOfWritingToolsWithAPath() {
        let events = [
            Self.call(
                1, "Edit", #"{"file_path":"/p/a.swift","old_string":"a","new_string":"b"}"#,
                seconds: 10, key: "a"),
            Self.result(2, key: "a", seconds: 12),
            Self.call(3, "Read", #"{"file_path":"/p/a.swift"}"#, seconds: 13),
            Self.call(
                4, "Write",
                #"{"file_path":"/home/u/.claude/projects/p/memory/n.md","content":"x"}"#,
                seconds: 20),
            Self.call(5, "Bash", #"{"command":"ls"}"#, seconds: 21),
            Self.call(6, "Edit", #"{"old_string":"a","new_string":"b"}"#, seconds: 22),
        ]
        let writes = FileWrites.writes(from: events)
        #expect(writes.map(\.id) == [1, 4])
        #expect(writes[0].endTs == 12_000_000 && writes[0].tool == "Edit" && !writes[0].isMemory)
        #expect(writes[1].isMemory)
        #expect(writes[0].touches(changePath: "a.swift"))
        #expect(writes[0].touches(changePath: "p/a.swift"))
        #expect(!writes[0].touches(changePath: "b.swift") && !writes[0].touches(changePath: ""))
        #expect(!writes[0].touches(changePath: "ba.swift"))
    }

    @Test func theFilesAndMemoryLanesHaveOneMarkPerWrite() {
        let events = [
            TraceViewTests.event(1, .user, seconds: 0),
            Self.call(
                2, "Edit", #"{"file_path":"/p/a.swift","old_string":"a","new_string":"b"}"#,
                seconds: 10, key: "a"),
            Self.result(3, key: "a", seconds: 12),
            Self.call(
                4, "Write", #"{"file_path":"/p/CLAUDE.md","content":"x"}"#, seconds: 20, key: "b"),
            Self.result(5, key: "b", seconds: 21),
            Self.call(6, "Bash", #"{"command":"ls"}"#, seconds: 30, key: "c"),
            Self.result(7, key: "c", seconds: 31),
        ]
        let layout = TraceLanes.layout(events: events, mode: .duration)
        #expect(layout.marks(in: .files).map(\.rowId) == [2, 4])
        #expect(layout.marks(in: .memory).map(\.rowId) == [4])
        #expect(layout.marks(in: .tools).count == 3)
        // The span of a file mark is the span of its call.
        #expect(layout.marks(in: .files)[0].start == 10 && layout.marks(in: .files)[0].end == 12)
    }

    // MARK: Diffs

    @Test func anEditIsRemovedThenAddedAndAWriteIsAllAdded() {
        let edit = FileWrites.diff(path: "/p/a", edit: .replace(old: "one\ntwo", new: "three"))
        #expect(edit?.hunks.count == 1)
        #expect(edit?.hunks[0].lines.map(\.op) == [.removed, .removed, .added])
        #expect(edit?.hunks[0].lines.map(\.text) == ["one", "two", "three"])
        let write = FileWrites.diff(path: "/p/a", edit: .write(content: "a\nb"))
        #expect(
            write?.hunks[0].lines.map(\.op) == [.added, .added] && write?.hunks[0].baseLines == 0)
        #expect(
            FileWrites.diff(
                path: "/p/a", edit: .multi([.replace(old: "1", new: "2"), .write(content: "x")]))?
                .hunks.count == 2)
        #expect(FileWrites.diff(path: "/p/a", edit: .unknown(reason: "x")) == nil)
        let big = String(repeating: "x\n", count: 6000)
        #expect(FileWrites.diff(path: "/p", edit: .write(content: big))?.truncated == true)
    }

    // MARK: The Memory tab

    private static var memoryEvents: [Event] {
        [
            Self.call(1, "Write", #"{"file_path":"/p/CLAUDE.md","content":"rules"}"#, seconds: 10),
            Self.call(
                2, "Edit", #"{"file_path":"/p/a.swift","old_string":"a","new_string":"b"}"#,
                seconds: 20),
            Self.call(
                3, "Edit", #"{"file_path":"/p/MEMORY.md","old_string":"old","new_string":"new"}"#,
                seconds: 50),
            Self.call(
                4, "Write", #"{"file_path":"/p/AGENTS.md","content":"cut here and"#, seconds: 90),
        ]
    }

    @Test func theMemoryTabListsMemoryWritesInOrderWithTheirDiffs() {
        let model = MemoryTabModel(runId: "r", loader: nil)
        let entries = model.entries(events: Self.memoryEvents, range: nil)
        #expect(entries.map(\.id) == [1, 3, 4])
        #expect(entries[0].diff?.hunks[0].lines.first?.text == "rules")
        #expect(entries[1].diff?.hunks[0].lines.map(\.op) == [.removed, .added])
        #expect(entries[2].diff == nil && entries[2].note == FileWrites.cutReason)
        #expect(MemoryTabText.caption.hasSuffix("Changes made another way are not shown."))
    }

    @Test func theMemoryTabFollowsTheSelectedRange() {
        let model = MemoryTabModel(runId: "r", loader: nil)
        let range = TraceTimeRange(start: 40_000_000, end: 60_000_000)
        #expect(model.entries(events: Self.memoryEvents, range: range).map(\.id) == [3])
        #expect(
            model.entries(
                events: Self.memoryEvents,
                range: TraceTimeRange(start: 200_000_000, end: 300_000_000)
            ).isEmpty)
    }

    @Test func aCutInputIsReadWholeFromItsBlob() async {
        let events = [
            Self.call(
                1, "Write", #"{"file_path":"/p/CLAUDE.md","content":"cut here and"#, seconds: 1,
                blobs: ["text": .string("sha")])
        ]
        let whole = #"{"file_path":"/p/CLAUDE.md","content":"line one\nline two"}"#
        let loader = FakeBlobLoader(["text": (Data(whole.utf8), false)])
        let model = MemoryTabModel(runId: "r", loader: loader)
        let before = model.entries(events: events, range: nil)
        #expect(before[0].diff == nil)
        await model.load(before)
        await model.load(before)
        #expect(loader.calls == ["1:text"])
        let after = model.entries(events: events, range: nil)
        #expect(after[0].diff?.hunks[0].lines.map(\.text) == ["line one", "line two"])
    }

    @Test func memoryTextIsPlainText() {
        let model = MemoryTabModel(runId: "r", loader: nil)
        let evil = #"{"file_path":"/p/CLAUDE.md","content":"a‮b <b>x</b> [l](http://e)"}"#
        let entry = model.entries(events: [Self.call(1, "Write", evil, seconds: 1)], range: nil)[0]
        // The diff keeps the raw text; the view shows it through `ReviewText.safe` as plain text.
        #expect(entry.diff?.hunks[0].lines[0].text.contains("<b>x</b>") == true)
    }

    // MARK: Wave 6: the summary, reads and host events

    /// A gateway call: no `input` attribute, the summary is the tool name and the input.
    private static func gateway(_ id: Int, _ tool: String, _ input: String, seconds: Double)
        -> Event
    {
        TraceViewTests.event(
            id, .tool, seconds: seconds, toolUseId: "g\(id)", status: .running,
            summary: "\(tool) \(input)", ["phase": .string("call"), "tool": .string(tool)])
    }

    @Test func aSummaryOnlyEditGivesAPathAndItsEdit() {
        let input = #"{"file_path":"/p/a.swift","old_string":"a","new_string":"b"}"#
        let writes = FileWrites.writes(from: [Self.gateway(1, "Edit", input, seconds: 1)])
        #expect(writes.map(\.path) == ["/p/a.swift"])
        #expect(writes[0].op == .edit && writes[0].edit == .replace(old: "a", new: "b"))
    }

    @Test func aCutSummaryStillGivesThePath() {
        let cut = #"{"file_path":"/p/CLAUDE.md","content":"long te"#
        let writes = FileWrites.writes(from: [Self.gateway(1, "Write", cut, seconds: 1)])
        #expect(writes.map(\.path) == ["/p/CLAUDE.md"] && writes[0].op == .write)
        #expect(writes[0].isMemory)
        if case .unknown = writes[0].edit {} else { Issue.record("expected unknown") }
    }

    @Test func aReadIsARead() {
        let read = Self.gateway(1, "Read", #"{"file_path":"/p/a.swift"}"#, seconds: 1)
        #expect(FileWrites.calls(from: [read]).map(\.op) == [.read])
        #expect(FileWrites.writes(from: [read]).isEmpty)
        #expect(FileWrites.ops(from: [read]).map(\.op) == [.read])
    }

    @Test func aSummaryOfAnotherToolIsNotAnInput() {
        let event = TraceViewTests.event(
            1, .tool, seconds: 1, toolUseId: "x", summary: "Bash {\"file_path\":\"/p/a\"}",
            ["phase": .string("call"), "tool": .string("Edit")])
        #expect(FileWrites.writes(from: [event]).isEmpty)
    }

    @Test func hostFileEventsBecomeActivity() {
        func host(_ id: Int, _ op: String, _ path: String, seconds: Double) -> Event {
            Event(
                runId: RunID(rawValue: "run_01HZX3K5M7N9P2Q4R6S8T0V2W4")!, id: id,
                ts: EpochMicroseconds(seconds * 1_000_000),
                kind: .file, source: .hostShare, trust: .host, summary: op, status: .ok,
                attrs: .object(["op": .string(op), "path": .string(path)]))
        }
        let list = FileWrites.ops(from: [
            host(3, "delete", "CLAUDE.md", seconds: 3), host(1, "create", "a.txt", seconds: 1),
            host(2, "change", "a.txt", seconds: 2), host(4, "rename", "a.txt", seconds: 4),
        ])
        #expect(list.map(\.op) == [.create, .write, .delete])
        #expect(list.map(\.isMemory) == [false, false, true])
        let layout = TraceLanes.layout(
            events: [host(1, "create", "CLAUDE.md", seconds: 1)], mode: .duration)
        #expect(layout.marks(in: .files).map(\.op) == [.create])
        #expect(layout.marks(in: .memory).map(\.op) == [.create])
    }

    @Test func memoryEntryFromTheSummarySaysWhereTheContentIs() {
        let cut = #"{"file_path":"/p/CLAUDE.md","content":"long te"#
        let event = TraceViewTests.event(
            1, .tool, seconds: 1, toolUseId: "g", status: .running, summary: "Write \(cut)",
            ["phase": .string("call"), "tool": .string("Write")],
            blobs: ["text": .string("sha")])
        let entry = MemoryTabModel(runId: "r", loader: nil).entries(events: [event], range: nil)[0]
        #expect(entry.diff == nil && entry.note == MemoryTabText.contentInText)
    }
}
