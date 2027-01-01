import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

@MainActor @Suite struct BackgroundTasksTests {
    /// A tool call as the gateway writes it: no `input` attribute, the summary is `<tool> <input>`
    /// cut to 200 characters, the whole input in a `text` blob.
    private static func call(
        _ id: Int, _ tool: String, _ input: String, seconds: Double, key: String,
        blob: Bool = false
    ) -> Event {
        TraceViewTests.event(
            id, .tool, seconds: seconds, toolUseId: key, status: .running,
            summary: String("\(tool) \(input)".unicodeScalars.prefix(200).map(Character.init)),
            ["phase": .string("call"), "tool": .string(tool)],
            blobs: blob ? ["text": .string("sha256:x")] : nil)
    }

    private static func result(
        _ id: Int, _ tool: String, _ text: String, seconds: Double, key: String,
        status: EventStatus = .ok
    ) -> Event {
        TraceViewTests.event(
            id, .tool, seconds: seconds, toolUseId: key, status: status,
            summary: "\(tool) \(text)", ["phase": .string("result"), "tool": .string(tool)])
    }

    private static func start(
        _ id: Int, command: String, seconds: Double, key: String, shell: String
    ) -> [Event] {
        let input = #"{"command":\#(json(command)),"run_in_background":true}"#
        return [
            call(id, "Bash", input, seconds: seconds, key: key),
            result(
                id + 1, "Bash", "Command running in background with ID: \(shell)",
                seconds: seconds + 0.1, key: key),
        ]
    }

    private static func json(_ text: String) -> String {
        String(decoding: try! JSONEncoder().encode(text), as: UTF8.self)
    }

    // MARK: Finding tasks

    @Test func noBackgroundCallGivesNoTask() {
        let events = [
            Self.call(1, "Bash", #"{"command":"ls"}"#, seconds: 1, key: "a"),
            Self.result(2, "Bash", "a.txt", seconds: 2, key: "a"),
            Self.call(
                3, "Bash", #"{"command":"ls","run_in_background":false}"#, seconds: 3, key: "b"),
        ]
        #expect(BackgroundTasks.tasks(from: events, runActive: true).isEmpty)
        #expect(BackgroundTasks.tasks(from: [], runActive: true).isEmpty)
    }

    @Test func oneTaskWithItsResult() throws {
        let events = Self.start(
            1, command: "npm run dev\nsecond line", seconds: 5, key: "a", shell: "bash_1")
        let task = try #require(BackgroundTasks.tasks(from: events, runActive: true).first)
        #expect(task.id == 1 && task.tool == "Bash" && task.shellId == "bash_1")
        #expect(task.command == "npm run dev\nsecond line")
        #expect(task.title == "npm run dev")
        #expect(task.state == .running)
        #expect(task.ts == 5_000_000)
        #expect(task.log.map(\.kind) == [.start])
        #expect(task.log.first?.text == "Command running in background with ID: bash_1")
        #expect(task.log.first?.isPartial == false)
        // Once the run has ended the data cannot tell what became of the task.
        #expect(BackgroundTasks.tasks(from: events, runActive: false).first?.state == .unknown)
    }

    @Test func aCallWithNoResultIsUnknown() throws {
        let events = [
            Self.call(
                1, "Bash", #"{"command":"sleep 99","run_in_background":true}"#, seconds: 1, key: "a"
            )
        ]
        let task = try #require(BackgroundTasks.tasks(from: events, runActive: true).first)
        #expect(task.state == .unknown && task.log.isEmpty)
    }

    @Test func aCutInputIsFoundByItsStartResult() throws {
        let long = String(repeating: "x", count: 300)
        let events = [
            Self.call(
                1, "Bash", #"{"command":"echo \#(long)","run_in_background":true}"#, seconds: 1,
                key: "a", blob: true),
            Self.result(
                2, "Bash", "Command running in background with ID: b7", seconds: 2, key: "a"),
        ]
        let task = try #require(BackgroundTasks.tasks(from: events, runActive: true).first)
        #expect(task.commandIsCut && task.command.hasPrefix("echo xxx"))
        #expect(task.blobIds == [1])
        // With the blob loaded the command is whole.
        let whole = #"{"command":"echo \#(long)","run_in_background":true}"#
        let loaded = try #require(
            BackgroundTasks.tasks(from: events, texts: [1: whole], runActive: true).first)
        #expect(!loaded.commandIsCut && loaded.command == "echo \(long)" && loaded.blobIds.isEmpty)
    }

    @Test func aLaterReadJoinsTheRightTaskOfTwo() throws {
        var events = Self.start(1, command: "python a.py", seconds: 1, key: "a", shell: "bash_1")
        events += Self.start(3, command: "python b.py", seconds: 2, key: "b", shell: "bash_2")
        events += [
            Self.call(5, "BashOutput", #"{"bash_id":"bash_2"}"#, seconds: 3, key: "c"),
            Self.result(
                6, "BashOutput",
                "<status>completed</status> <exit_code>0</exit_code> <stdout>b done</stdout>",
                seconds: 4, key: "c"),
            Self.call(7, "BashOutput", #"{"bash_id":"bash_1"}"#, seconds: 5, key: "d"),
            Self.result(
                8, "BashOutput", "<status>running</status> <stdout>a half</stdout>", seconds: 6,
                key: "d"),
        ]
        let tasks = BackgroundTasks.tasks(from: events, runActive: true)
        #expect(tasks.map(\.title) == ["python a.py", "python b.py"])
        #expect(tasks[0].log.map(\.id) == [2, 8] && tasks[0].state == .running)
        #expect(tasks[1].log.map(\.id) == [4, 6] && tasks[1].state == .ended)
        #expect(tasks[1].log.last?.kind == .read)
        #expect(tasks[1].log.last?.text.contains("b done") == true)
    }

    @Test func aReadOfTheOutputFileJoinsTheTask() throws {
        var events = [
            Self.call(
                1, "Bash", #"{"command":"make","run_in_background":true}"#, seconds: 1, key: "a"),
            Self.result(
                2, "Bash",
                "Command running in background with ID: t9. Output is being written to: /tmp/t9.output",
                seconds: 2, key: "a"),
        ]
        events += [
            Self.call(3, "Read", #"{"file_path":"/tmp/t9.output"}"#, seconds: 3, key: "r"),
            Self.result(4, "Read", "built", seconds: 4, key: "r"),
            Self.call(5, "Read", #"{"file_path":"/tmp/other.output"}"#, seconds: 5, key: "s"),
            Self.result(6, "Read", "other", seconds: 6, key: "s"),
        ]
        let task = try #require(BackgroundTasks.tasks(from: events, runActive: true).first)
        #expect(task.shellId == "t9")
        #expect(task.log.map(\.id) == [2, 4])
    }

    @Test func aStopEndsTheTask() throws {
        var events = Self.start(
            1, command: "tail -f /var/log/x.log", seconds: 1, key: "a", shell: "bash_1")
        events += [
            Self.call(3, "KillShell", #"{"shell_id":"bash_1"}"#, seconds: 2, key: "k"),
            Self.result(
                4, "KillShell", #"{"message":"Successfully killed shell: bash_1"}"#, seconds: 3,
                key: "k"),
        ]
        let task = try #require(BackgroundTasks.tasks(from: events, runActive: true).first)
        #expect(task.state == .ended)
        #expect(task.log.map(\.kind) == [.start, .stop])
        // A stop that failed changes nothing.
        var failed = Self.start(1, command: "sleep 9", seconds: 1, key: "a", shell: "bash_1")
        failed += [
            Self.call(3, "KillShell", #"{"shell_id":"bash_1"}"#, seconds: 2, key: "k"),
            Self.result(4, "KillShell", "no such shell", seconds: 3, key: "k", status: .error),
        ]
        #expect(BackgroundTasks.tasks(from: failed, runActive: true).first?.state == .running)
    }

    @Test func aFailedResultFailsTheTask() throws {
        let events = [
            Self.call(
                1, "Bash", #"{"command":"bad","run_in_background":true}"#, seconds: 1, key: "a"),
            Self.result(2, "Bash", "permission denied", seconds: 2, key: "a", status: .error),
        ]
        let task = try #require(BackgroundTasks.tasks(from: events, runActive: true).first)
        #expect(task.state == .failed && task.log.first?.isError == true)
        // A read that reports a non-zero exit code fails it too.
        var exit = Self.start(1, command: "pytest", seconds: 1, key: "a", shell: "bash_1")
        exit += [
            Self.call(3, "BashOutput", #"{"bash_id":"bash_1"}"#, seconds: 2, key: "c"),
            Self.result(
                4, "BashOutput", "<status>completed</status><exit_code>1</exit_code>", seconds: 3,
                key: "c"),
        ]
        #expect(BackgroundTasks.tasks(from: exit, runActive: true).first?.state == .failed)
    }

    // MARK: Files

    @Test func aWrittenFileHasItsContentAndAnUnwrittenOneDoesNot() throws {
        var events = [
            Self.call(
                1, "Write", #"{"file_path":"/work/train.py","content":"print(1)\n"}"#, seconds: 1,
                key: "w"),
            Self.result(2, "Write", "ok", seconds: 1.5, key: "w"),
            Self.call(
                3, "Edit", #"{"file_path":"/work/train.py","old_string":"1","new_string":"2"}"#,
                seconds: 2, key: "e"),
            Self.result(4, "Edit", "ok", seconds: 2.5, key: "e"),
        ]
        events += Self.start(
            5, command: "python train.py && python eval.py", seconds: 3, key: "a", shell: "bash_1")
        let task = try #require(BackgroundTasks.tasks(from: events, runActive: true).first)
        #expect(task.files.map(\.path) == ["train.py", "eval.py"])
        #expect(task.files[0].content == "print(2)\n" && task.files[0].note == nil)
        #expect(task.files[1].content == nil && task.files[1].note == BackgroundTasks.notRecorded)
    }

    @Test func aWriteAfterTheStartOrAFailedWriteIsNotTheContent() throws {
        var events = Self.start(1, command: "python late.py", seconds: 1, key: "a", shell: "bash_1")
        events += [
            Self.call(
                3, "Write", #"{"file_path":"/w/late.py","content":"x"}"#, seconds: 2, key: "w")
        ]
        let late = try #require(BackgroundTasks.tasks(from: events, runActive: true).first)
        #expect(late.files.first?.content == nil)
        var failed = [
            Self.call(1, "Write", #"{"file_path":"/w/f.py","content":"x"}"#, seconds: 1, key: "w"),
            Self.result(2, "Write", "denied", seconds: 1.5, key: "w", status: .error),
        ]
        failed += Self.start(3, command: "python f.py", seconds: 2, key: "a", shell: "bash_1")
        #expect(
            BackgroundTasks.tasks(from: failed, runActive: true).first?.files.first?.content == nil)
    }

    @Test func pathsAreFoundConservatively() {
        #expect(
            BackgroundTasks.paths(
                in: "pip install numpy==1.2 && python3.11 -m x --out=r.json src/a.go os.path")
                == ["r.json", "src/a.go"])
        #expect(BackgroundTasks.paths(in: "curl https://x.io/a.py; cat ./b.txt.") == ["./b.txt"])
        #expect(BackgroundTasks.paths(in: "ls -la") == [])
    }

    // MARK: Hostile text

    @Test func controlCharactersAreMadeVisible() throws {
        let events = [
            Self.call(
                1, "Bash", #"{"command":"echo \u001b[31mred‮","run_in_background":true}"#,
                seconds: 1, key: "a"),
            Self.result(
                2, "Bash", "Command running in background with ID: z1 \u{7}bell", seconds: 2,
                key: "a"),
        ]
        let task = try #require(BackgroundTasks.tasks(from: events, runActive: true).first)
        #expect(task.command == "echo <U+001B>[31mred<U+202E>")
        #expect(!task.title.unicodeScalars.contains { $0.value == 0x1b || $0.value == 0x202e })
        #expect(task.log.first?.text.contains("<U+0007>bell") == true)
    }

    @Test func aVeryLongLogIsCut() throws {
        let events = Self.start(1, command: "yes", seconds: 1, key: "a", shell: "bash_1")
        let big = String(repeating: "y\n", count: 700_000)
        let task = try #require(
            BackgroundTasks.tasks(from: events, texts: [2: big], runActive: true).first)
        #expect(task.logIsCut)
        let total = task.log.reduce(0) { $0 + $1.text.unicodeScalars.count }
        #expect(total <= BackgroundTasks.maxLogScalars + 1)
    }

    @Test func aPathWithDotDotGetsNoContentFromAnotherFile() throws {
        var events = [
            Self.call(
                1, "Write", #"{"file_path":"/work/secret.py","content":"k=1"}"#, seconds: 1,
                key: "w")
        ]
        events += Self.start(
            2, command: "python ../secret.py", seconds: 2, key: "a", shell: "bash_1")
        let task = try #require(BackgroundTasks.tasks(from: events, runActive: true).first)
        #expect(task.files.map(\.path) == ["../secret.py"])
        #expect(task.files[0].content == nil)
        #expect(!BackgroundTasks.same(named: "../secret.py", written: "/work/secret.py"))
        #expect(BackgroundTasks.same(named: "./secret.py", written: "/work/secret.py"))
    }

    @Test func twoFilesOfOneNameAreNotGuessed() throws {
        var events = [
            Self.call(
                1, "Write", #"{"file_path":"/a/run.py","content":"a"}"#, seconds: 1, key: "w"),
            Self.call(
                2, "Write", #"{"file_path":"/b/run.py","content":"b"}"#, seconds: 2, key: "v"),
        ]
        events += Self.start(3, command: "python run.py", seconds: 3, key: "a", shell: "bash_1")
        let task = try #require(BackgroundTasks.tasks(from: events, runActive: true).first)
        #expect(
            task.files.first?.content == nil && task.files.first?.note == BackgroundTasks.ambiguous)
    }

    // MARK: Subagents in the background

    private static func agent(_ id: Int, seconds: Double, key: String) -> [Event] {
        let input =
            #"{"subagent_type":"builder","description":"Build it","prompt":"Do \#(key)","run_in_background":true}"#
        return [
            call(id, "Agent", input, seconds: seconds, key: key),
            result(
                id + 1, "Agent",
                "Async agent launched successfully.\nagentId: task-\(key) (internal ID)",
                seconds: seconds + 0.1, key: key),
        ]
    }

    private static func end(_ id: Int, _ state: String, seconds: Double, key: String?, task: String)
        -> Event
    {
        TraceViewTests.event(
            id, .system, seconds: seconds, toolUseId: key, summary: "ended",
            [
                "note": .string("task-ended"), "taskId": .string(task), "taskState": .string(state),
            ])
    }

    @Test func aSubagentInTheBackgroundRunsUntilItsEnd() throws {
        let events = Self.agent(1, seconds: 1, key: "a") + Self.agent(3, seconds: 2, key: "b")
        let both = BackgroundTasks.tasks(from: events, runActive: true)
        #expect(both.map(\.state) == [.running, .running])
        #expect(both[0].title == "builder: Build it" && both[0].shellId == "task-a")
        #expect(both[0].command == "Do a" && both[0].endTs == nil)
        let rows = SubagentList.rows(events: events)
        #expect(rows.map(\.stateWord) == ["Running", "Running"])

        let one = events + [Self.end(5, "done", seconds: 61, key: "b", task: "task-b")]
        let after = BackgroundTasks.tasks(from: one, runActive: true)
        #expect(after.map(\.state) == [.running, .ended])
        let second = try #require(after.last)
        #expect(second.endTs.map { $0 - second.ts } == 59_000_000)
        #expect(SubagentList.rows(events: one).map(\.stateWord) == ["Running", "Done"])
    }

    @Test(arguments: [
        ("failed", BackgroundTaskState.failed), ("stopped", .stopped), ("other", .unknown),
    ])
    func theEndSaysHowItEnded(_ word: String, _ state: BackgroundTaskState) {
        // Without the call's id the task's own id joins them.
        let events =
            Self.agent(1, seconds: 1, key: "a")
            + [Self.end(3, word, seconds: 5, key: nil, task: "task-a")]
        #expect(BackgroundTasks.tasks(from: events, runActive: true).map(\.state) == [state])
        #expect(SubagentList.rows(events: events).map(\.state) == [state])
    }

    @Test func whatRanWhenTheRunEndedIsNotKnown() {
        let events = Self.agent(1, seconds: 1, key: "a")
        #expect(BackgroundTasks.tasks(from: events, runActive: false).map(\.state) == [.unknown])
        #expect(
            SubagentList.rows(events: events, runActive: false).map(\.stateWord) == ["Not known"])
    }

    @Test func aSubagentInTheForegroundIsNoTaskAndIsDoneWithItsResult() {
        let events = [
            Self.call(1, "Agent", #"{"prompt":"Find it"}"#, seconds: 1, key: "a"),
            Self.result(
                2, "Agent", "It is running in background with ID: x1", seconds: 9, key: "a"),
        ]
        #expect(BackgroundTasks.tasks(from: events, runActive: true).isEmpty)
        #expect(SubagentList.rows(events: events).map(\.stateWord) == ["Done"])
    }

    @Test func aShellCommandEndsWithItsNoticeToo() {
        let events =
            Self.start(1, command: "make", seconds: 1, key: "a", shell: "bash_1")
            + [Self.end(3, "failed", seconds: 5, key: nil, task: "bash_1")]
        #expect(BackgroundTasks.tasks(from: events, runActive: true).map(\.state) == [.failed])
    }
}
