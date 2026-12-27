import AviaryKit
import Darwin
import Foundation
import Testing

@testable import AviaryAppCore

/// A socket pair: the link gets one end, the test plays the daemon on the other.
private struct Pair {
    let link: TerminalLink
    let peer: Int32

    init() throws {
        var fds: [Int32] = [0, 0]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { throw POSIXError(.EIO) }
        link = TerminalLink(handle: FileHandle(fileDescriptor: fds[0], closeOnDealloc: false))
        peer = fds[1]
    }

    func tell(_ frame: TerminalFrame) throws {
        try tell(bytes: frame.frame(direction: .fromGuest).encoded())
    }

    func tell(bytes: [UInt8]) throws {
        var offset = 0
        while offset < bytes.count {
            let count = bytes[offset...].withUnsafeBytes {
                Darwin.write(peer, $0.baseAddress, $0.count)
            }
            guard count > 0 else { throw POSIXError(.EPIPE) }
            offset += count
        }
    }

    /// Reads exactly `count` bytes, or fewer when the link closes or two seconds pass.
    func hear(_ count: Int) -> [UInt8] {
        var got: [UInt8] = []
        while got.count < count {
            var wait = pollfd(fd: peer, events: Int16(POLLIN), revents: 0)
            guard poll(&wait, 1, 2000) > 0 else { break }
            var buffer = [UInt8](repeating: 0, count: count - got.count)
            let n = buffer.withUnsafeMutableBytes { Darwin.read(peer, $0.baseAddress, $0.count) }
            if n <= 0 { break }
            got.append(contentsOf: buffer[0..<n])
        }
        return got
    }

    func end() { Darwin.close(peer) }
}

private func collect(_ link: TerminalLink, until stop: (String) -> Bool) async -> String {
    var text = ""
    for await data in link.output {
        text += String(decoding: data, as: UTF8.self)
        if stop(text) { break }
    }
    return text
}

private func run(_ guardian: inout TerminalOutputGuard, _ text: String) -> String {
    String(decoding: guardian.filter([UInt8](text.utf8)), as: UTF8.self)
}

@Suite struct TerminalOutputGuardTests {
    @Test func plainTextAndColoursPass() {
        var g = TerminalOutputGuard()
        let text = "hello \u{1B}[31mred\u{1B}[0m\r\n\u{1B}[2J\u{1B}[1;1H\u{1B}(B ok"
        #expect(run(&g, text) == text)
        #expect(g.removed == 0)
    }

    /// An OSC 52 set never reaches the screen, but its checked text is handed on;
    /// the query is removed and never answered.
    @Test func clipboardSetIsHandedOnAndQueryIsRemoved() {
        var g = TerminalOutputGuard()
        #expect(run(&g, "a\u{1B}]52;c;aGVsbG8=\u{07}b") == "ab")
        #expect(g.takeClipboardText() == "hello")
        #expect(run(&g, "a\u{1B}]52;c;aGVsbG8=\u{1B}\\b") == "ab")
        #expect(g.takeClipboardText() == "hello")
        #expect(run(&g, "a\u{1B}]52;c;?\u{07}b") == "ab")
        #expect(g.takeClipboardText() == nil)
        #expect(g.removed == 3)
        #expect(g.clipboardRefused == 1)
    }

    @Test func titlesLinksAndOtherStringsAreRemoved() {
        var g = TerminalOutputGuard()
        #expect(run(&g, "\u{1B}]0;evil\u{07}x\u{1B}]1;i\u{07}\u{1B}]2;t\u{1B}\\y") == "xy")
        #expect(
            run(&g, "\u{1B}]8;;https://evil.test\u{1B}\\click\u{1B}]8;;\u{1B}\\") == "click")
        #expect(run(&g, "\u{1B}]7;file:///etc\u{07}\u{1B}]9;note\u{07}z") == "z")
        #expect(
            run(&g, "\u{1B}Pq+436f\u{1B}\\\u{1B}_Gi=1;x\u{1B}\\\u{1B}^m\u{1B}\\\u{1B}Xs\u{1B}\\w")
                == "w")
    }

    @Test func windowReportRequestsAreRemoved() {
        var g = TerminalOutputGuard()
        #expect(run(&g, "a\u{1B}[21tb\u{1B}[18tc\u{1B}[8;50;200td") == "abcd")
        #expect(run(&g, "\u{1B}[6n\u{1B}[c\u{1B}[?25l") == "\u{1B}[6n\u{1B}[c\u{1B}[?25l")
    }

    @Test func aSequenceSplitAcrossChunksIsStillFound() {
        var g = TerminalOutputGuard()
        var out = ""
        for piece in ["ab\u{1B}", "]5", "2;c;QQ==", "\u{1B}", "\\cd\u{1B}[2", "1tef"] {
            out += run(&g, piece)
        }
        #expect(out == "abcdef")
    }

    @Test func aNewSequenceEndsAnOpenString() {
        var g = TerminalOutputGuard()
        // The OSC is cut off by a colour sequence, which must still pass.
        #expect(run(&g, "\u{1B}]52;c;QQ\u{1B}[31mred") == "\u{1B}[31mred")
        #expect(g.takeClipboardText() == nil)
        #expect(g.clipboardRefused == 1)
        // CAN ends a string.
        #expect(run(&g, "\u{1B}]0;x\u{18}ok") == "ok")
    }

    @Test func anUnendedStringIsCutAtTheLimit() {
        var g = TerminalOutputGuard()
        let body = String(repeating: "A", count: TerminalOutputGuard.maxStringLength + 10)
        // OSC 52 has its own limit (`TerminalClipboardTests`); OSC 0 keeps this one.
        let out = run(&g, "\u{1B}]0;" + body)
        // Never more than the limit is swallowed, and none of it reaches the screen as a string.
        #expect(out.count <= 20)
        #expect(!out.contains("\u{1B}"))
        #expect(run(&g, "after") == "after")
    }

    /// A CSI cut off by another is dropped: passing its part would leave SwiftTerm inside a
    /// sequence the guard thinks has ended.
    @Test func aCutOffCSIIsDropped() {
        var g = TerminalOutputGuard()
        #expect(run(&g, "\u{1B}[3\u{1B}[0m") == "\u{1B}[0m")
    }

    @Test func utf8TextPasses() {
        var g = TerminalOutputGuard()
        #expect(run(&g, "caf\u{E9} \u{1F426} \u{2502}") == "caf\u{E9} \u{1F426} \u{2502}")
    }
}

@Suite struct TerminalGuestPolicyTests {
    /// The guest may set the clipboard (through the gate), never read it.
    @Test func theGuestCannotTouchTheMac() {
        #expect(TerminalGuestPolicy.allowsClipboardWrite)
        #expect(!TerminalGuestPolicy.allowsClipboardRead)
        #expect(!TerminalGuestPolicy.allowsOpeningLinks)
        #expect(!TerminalGuestPolicy.allowsTitleChange)
        #expect(!TerminalGuestPolicy.allowsHostDirectoryChange)
        #expect(TerminalGuestPolicy.clipboardRead() == nil)
    }

    /// A tab opened on a run that is still starting attaches when the run is Running: the
    /// view's identity changes then, and not between Running and standby.
    @Test func theTerminalAttachesWhenTheRunBecomesRunning() {
        #expect(!TerminalToolbar.attachable(.queued))
        #expect(!TerminalToolbar.attachable(.starting))
        #expect(TerminalToolbar.attachable(.running))
        #expect(TerminalToolbar.attachable(.paused))
        #expect(!TerminalToolbar.attachable(.completed))
        #expect(!TerminalToolbar.playEnabled(.starting, attached: false))
        let waiting = TerminalToolbar.screenIdentity(generation: 0, state: .starting)
        let live = TerminalToolbar.screenIdentity(generation: 0, state: .running)
        #expect(waiting != live)
        #expect(TerminalToolbar.screenIdentity(generation: 0, state: .queued) == waiting)
        #expect(TerminalToolbar.screenIdentity(generation: 0, state: .paused) == live)
        #expect(TerminalToolbar.screenIdentity(generation: 1, state: .running) != live)
    }

    @Test func playStopAndPause() {
        #expect(TerminalToolbar.playEnabled(.running, attached: false))
        #expect(!TerminalToolbar.playEnabled(.running, attached: true))
        #expect(!TerminalToolbar.playEnabled(.completed, attached: false))
        #expect(TerminalToolbar.stopEnabled(.running))
        #expect(!TerminalToolbar.stopEnabled(.failed))
        #expect(TerminalToolbar.pauseEnabled(.running))
        #expect(!TerminalToolbar.pauseEnabled(.paused))
        #expect(!TerminalToolbar.pauseEnabled(.completed))
        #expect(!TerminalToolbar.pauseEnabled(.failed))
        #expect(!TerminalToolbar.pauseEnabled(.interrupted))
        #expect(!TerminalToolbar.pauseEnabled(.queued))
        #expect(TerminalToolbar.deleteHelp(.interrupted) == "Delete the run")
        #expect(TerminalToolbar.deleteHelp(.running) == "Stop the run before you delete it")
        #expect(TerminalToolbar.pauseHelp == "Pause the run")
    }

    /// Nobody can type at a task, and it has no Pause.
    @Test func aTaskHasNoPauseAndTakesNoInput() {
        var run = RunSummary(
            id: "run_1", projectId: "p", agentId: "claude-code", state: .running, cwd: "/p",
            profile: "default")
        #expect(TerminalToolbar.offersPause(run) && TerminalToolbar.takesInput(run))
        #expect(TerminalToolbar.taskNote(run) == nil)
        run.state = .paused
        #expect(TerminalToolbar.stateLabel(run.state) == "Paused")
        #expect(TerminalToolbar.stateNote(run) == "Type to wake it.")
        run.life = .task
        run.interaction = .nobody
        #expect(TerminalToolbar.stateNote(run) == nil)
        run.state = .running
        #expect(!TerminalToolbar.offersPause(run) && !TerminalToolbar.takesInput(run))
        #expect(TerminalToolbar.taskNote(run) == "A task: nobody can type here.")
        run.state = .completed
        #expect(TerminalToolbar.taskNote(run) == nil)
        // A task with a person at its terminal takes input and still has no Pause.
        run.state = .running
        run.interaction = .terminal
        #expect(TerminalToolbar.takesInput(run) && !TerminalToolbar.offersPause(run))
    }

    /// A paused run is on standby; the tab says how to wake it.
    @Test func pausedRunSaysHowToWakeIt() {
        #expect(TerminalToolbar.stateLabel(.paused) == "Paused")
        #expect(TerminalToolbar.stateNote(.paused) == "Type to wake it.")
        #expect(TerminalToolbar.stateLabel(.running) == nil)
        #expect(TerminalToolbar.stateNote(.running) == nil)
        // Typing still reaches the run: Play and Stop stay as for a live run.
        #expect(TerminalToolbar.playEnabled(.paused, attached: false))
        #expect(TerminalToolbar.stopEnabled(.paused))
    }
}

@Suite struct TerminalLinkTests {
    @Test func outputArrivesGuardedAndStderrJoinsIt() async throws {
        let pair = try Pair()
        try pair.tell(.data(Array("one \u{1B}]52;c;QQ==\u{07}two ".utf8)))
        try pair.tell(.stderr(Array("err".utf8)))
        let text = await collect(pair.link) { $0.hasSuffix("err") }
        #expect(text == "one two err")
        pair.link.close()
        pair.end()
    }

    @Test func aLateJoinerGetsTheReplayBeforeLiveOutput() async throws {
        let pair = try Pair()
        // The daemon sends the ring in one burst, then live output.
        var burst: [UInt8] = []
        for part in ["old1 ", "old2 ", "live"] {
            burst += try TerminalFrame.data(Array(part.utf8)).frame(direction: .fromGuest).encoded()
        }
        try pair.tell(bytes: burst)
        let text = await collect(pair.link) { $0.hasSuffix("live") }
        #expect(text == "old1 old2 live")
        pair.link.close()
        pair.end()
    }

    @Test func aFrameSplitAcrossReadsIsPutTogether() async throws {
        let pair = try Pair()
        let bytes = try TerminalFrame.data(Array("split".utf8)).frame(direction: .fromGuest)
            .encoded()
        try pair.tell(bytes: Array(bytes[0..<3]))
        try pair.tell(bytes: Array(bytes[3...]))
        let text = await collect(pair.link) { $0.hasSuffix("split") }
        #expect(text == "split")
        pair.link.close()
        pair.end()
    }

    @Test func resizeAndKeysGoAsFrames() throws {
        let pair = try Pair()
        pair.link.resize(cols: 120, rows: 40)
        pair.link.send(Array("ls\r".utf8))
        let expected =
            try TerminalFrame.resize(rows: 40, columns: 120).frame(direction: .toGuest).encoded()
            + TerminalFrame.data(Array("ls\r".utf8)).frame(direction: .toGuest).encoded()
        #expect(pair.hear(expected.count) == expected)
        pair.link.close()
        pair.end()
    }

    @Test func aBadSizeIsNotSent() throws {
        let pair = try Pair()
        pair.link.resize(cols: 0, rows: 10)
        pair.link.resize(cols: 10, rows: 70_000)
        pair.link.send([0x61])
        let expected = try TerminalFrame.data([0x61]).frame(direction: .toGuest).encoded()
        #expect(pair.hear(expected.count) == expected)
        pair.link.close()
        pair.end()
    }

    @Test func bigInputIsCutIntoFramesOfTheLimit() throws {
        let pair = try Pair()
        let size = GuestLimits.terminalPayloadBytes
        pair.link.send([UInt8](repeating: 0x41, count: size + 5))
        let first = try TerminalFrame.data([UInt8](repeating: 0x41, count: size))
            .frame(direction: .toGuest).encoded()
        let second = try TerminalFrame.data([UInt8](repeating: 0x41, count: 5))
            .frame(direction: .toGuest).encoded()
        #expect(pair.hear(first.count + second.count) == first + second)
        pair.link.close()
        pair.end()
    }

    @Test func theExitFrameEndsTheOutputAndKeepsTheStatus() async throws {
        let pair = try Pair()
        try pair.tell(.data(Array("bye".utf8)))
        try pair.tell(.exit(code: 3, signal: 0))
        let text = await collect(pair.link) { _ in false }
        #expect(text == "bye")
        #expect(pair.link.exitStatus?.code == 3)
        pair.end()
    }

    @Test func closingEndsTheOutput() async throws {
        let pair = try Pair()
        pair.link.close()
        let text = await collect(pair.link) { _ in false }
        #expect(text.isEmpty)
        pair.end()
    }

    @Test func theDaemonClosingEndsTheOutput() async throws {
        let pair = try Pair()
        pair.end()
        let text = await collect(pair.link) { _ in false }
        #expect(text.isEmpty)
        #expect(pair.link.exitStatus == nil)
    }

    @Test func aFrameThatMayNotComeFromTheGuestEndsTheOutput() async throws {
        let pair = try Pair()
        // A resize frame travels to the guest only.
        try pair.tell(
            bytes: TerminalFrame.resize(rows: 1, columns: 1).frame(direction: .toGuest).encoded())
        let text = await collect(pair.link) { _ in false }
        #expect(text.isEmpty)
        pair.end()
    }

    @Test func sendingAfterCloseDoesNothing() throws {
        let pair = try Pair()
        pair.link.close()
        pair.link.send([0x61])
        #expect(pair.hear(1).isEmpty)
        pair.end()
    }
}

private final class FakeTerminalClient: TerminalClient, @unchecked Sendable {
    let pair: Pair?
    private let lock = NSLock()
    private var stopped: [String] = []
    var stops: [String] { lock.withLock { stopped } }

    init(pair: Pair?) { self.pair = pair }

    func attachTerminal(runId: String) async throws -> TerminalLink {
        guard let pair else { throw AviaryError(.internal, message: "No run to attach to.") }
        return pair.link
    }

    func stopRun(_ runId: String) async throws -> RunSummary {
        lock.withLock { stopped.append(runId) }
        throw AviaryError(.internal, message: "Stopped in a test.")
    }

    private var paused: [String] = []
    var pauses: [String] { lock.withLock { paused } }
    var pauseFails = false

    func pauseRun(runId: String) async throws {
        lock.withLock { paused.append(runId) }
        if pauseFails { throw AviaryError(.internal, message: "The run is not running.") }
    }
}

@MainActor @Suite struct RunTerminalModelTests {
    private func wait(_ model: RunTerminalModel, for phase: RunTerminalModel.Phase) async {
        for _ in 0..<400 where model.phase != phase {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    @Test func attachResizesThenShowsOutputThenEnds() async throws {
        let pair = try Pair()
        let model = RunTerminalModel(runId: "run_1", client: FakeTerminalClient(pair: pair))
        model.resize(cols: 100, rows: 30)
        var seen = ""
        model.attach { seen += String(decoding: $0, as: UTF8.self) }
        await wait(model, for: .attached)
        let expected = try TerminalFrame.resize(rows: 30, columns: 100)
            .frame(direction: .toGuest).encoded()
        #expect(pair.hear(expected.count) == expected)
        try pair.tell(.data(Array("hi".utf8)))
        try pair.tell(.exit(code: 0, signal: 0))
        await wait(model, for: .ended("The agent ended with code 0."))
        #expect(seen == "hi")
        #expect(model.phase == .ended("The agent ended with code 0."))
        pair.end()
    }

    /// Security negative test: neither a key nor a size goes to a run with nobody there.
    @Test func aRunWithoutInputGetsNoKeys() async throws {
        let pair = try Pair()
        let model = RunTerminalModel(
            runId: "run_1", client: FakeTerminalClient(pair: pair), takesInput: false)
        model.resize(cols: 100, rows: 30)
        var seen = ""
        model.attach { seen += String(decoding: $0, as: UTF8.self) }
        await wait(model, for: .attached)
        model.send(Array("x\r".utf8))
        model.resize(cols: 90, rows: 20)
        try pair.tell(.data(Array("hi".utf8)))
        try pair.tell(.exit(code: 0, signal: 0))
        await wait(model, for: .ended("The agent ended with code 0."))
        #expect(seen == "hi")
        // The far end reads the closed socket at once: nothing was sent before it.
        #expect(pair.hear(1).isEmpty)
        pair.end()
    }

    @Test func detachLeavesTheRunAlone() async throws {
        let pair = try Pair()
        let fake = FakeTerminalClient(pair: pair)
        let model = RunTerminalModel(runId: "run_1", client: fake)
        model.attach { _ in }
        await wait(model, for: .attached)
        model.detach()
        #expect(model.phase == .idle)
        #expect(fake.stops.isEmpty)
        pair.end()
    }

    @Test func aFailedAttachSaysWhy() async {
        let model = RunTerminalModel(runId: "run_1", client: FakeTerminalClient(pair: nil))
        model.attach { _ in }
        await wait(model, for: .failed("No run to attach to."))
        #expect(model.phase == .failed("No run to attach to."))
    }

    @Test func noDaemonMeansNothingHappens() {
        let model = RunTerminalModel(runId: "run_1", client: nil)
        model.attach { _ in }
        #expect(model.phase == .idle)
        #expect(!model.hasDaemon)
    }

    @Test func stopCallsTheDaemonAndKeepsTheError() async throws {
        let fake = FakeTerminalClient(pair: nil)
        let model = RunTerminalModel(runId: "run_9", client: fake)
        await model.stop()
        #expect(fake.stops == ["run_9"])
        #expect(model.stopError == "Stopped in a test.")
    }

    @Test func pauseCallsTheDaemonWithTheRunId() async throws {
        let fake = FakeTerminalClient(pair: nil)
        let model = RunTerminalModel(runId: "run_7", client: fake)
        await model.pause()
        #expect(fake.pauses == ["run_7"])
        #expect(model.pauseError == nil)
    }

    @Test func pauseKeepsTheError() async throws {
        let fake = FakeTerminalClient(pair: nil)
        fake.pauseFails = true
        let model = RunTerminalModel(runId: "run_7", client: fake)
        await model.pause()
        #expect(model.pauseError == "The run is not running.")
    }

    /// Keys still go to the run while it is paused: the daemon wakes it.
    @Test func typingStillSendsWhilePaused() async throws {
        let pair = try Pair()
        let fake = FakeTerminalClient(pair: pair)
        let model = RunTerminalModel(runId: "run_7", client: fake)
        model.attach { _ in }
        await wait(model, for: .attached)
        await model.pause()
        model.send([0x61])
        let expected = try TerminalFrame.data([0x61]).frame(direction: .toGuest).encoded()
        #expect(pair.hear(expected.count) == expected)
        model.detach()
        pair.end()
    }
}
