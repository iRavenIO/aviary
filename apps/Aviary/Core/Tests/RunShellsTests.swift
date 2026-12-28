import AviaryKit
import Darwin
import Foundation
import Testing

@testable import AviaryAppCore

/// The shell terminals' tabs, names, closing and lifetime. A fake `ShellClient` hands
/// out socket pairs; the test plays the daemon on the other end. Nothing touches `~/.aviary` or
/// the app's support folder.
@MainActor @Suite struct RunShellsTests {
    /// One shell the fake opened: the test's end of its socket.
    final class Peer: @unchecked Sendable {
        let fd: Int32
        init(fd: Int32) { self.fd = fd }

        func tell(_ frame: TerminalFrame) throws {
            let bytes = try frame.frame(direction: .fromGuest).encoded()
            var offset = 0
            while offset < bytes.count {
                let count = bytes[offset...].withUnsafeBytes {
                    Darwin.write(fd, $0.baseAddress, $0.count)
                }
                guard count > 0 else { throw POSIXError(.EPIPE) }
                offset += count
            }
        }

        /// True when the app closed its end: a read sees the end within two seconds. It waits
        /// with `Task.sleep`, never in a blocking `poll`, so the main actor, where the model
        /// closes a link that was still opening, keeps running meanwhile.
        func closedByApp() async -> Bool {
            var buffer = [UInt8](repeating: 0, count: 4096)
            for _ in 0..<200 {
                var wait = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                if poll(&wait, 1, 0) > 0 {
                    let n = buffer.withUnsafeMutableBytes {
                        Darwin.read(fd, $0.baseAddress, $0.count)
                    }
                    if n <= 0 { return true }
                    continue
                }
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
            return false
        }

        /// True when the app has closed its end by now. It does not wait.
        func closedNow() -> Bool {
            var wait = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&wait, 1, 0) > 0 else { return false }
            var byte: UInt8 = 0
            return Darwin.recv(fd, &byte, 1, MSG_PEEK) <= 0
        }

        func end() { Darwin.close(fd) }
    }

    final class FakeShellClient: ShellClient, @unchecked Sendable {
        private let lock = NSLock()
        private var _peers: [Peer] = []
        private var _calls: [(runId: String, rows: Int, columns: Int)] = []
        private var _taken = 0
        /// The daemon's limit: the ninth shell of a run is refused.
        var limit = 8

        var peers: [Peer] { lock.withLock { _peers } }
        var calls: [(runId: String, rows: Int, columns: Int)] { lock.withLock { _calls } }

        /// When set, each call waits for one element of this stream before it answers.
        var gate: AsyncStream<Void>?

        func openShell(runId: String, rows: Int, columns: Int) async throws -> TerminalLink {
            // The slot is taken in the same lock as the count is read, as the daemon does: of
            // nine calls at once exactly one is refused, whichever comes last.
            let taken = lock.withLock { () -> Bool in
                _calls.append((runId, rows, columns))
                guard _taken < limit else { return false }
                _taken += 1
                return true
            }
            guard taken else {
                throw AviaryError(
                    .capacity, message: "This run has 8 shell terminals open. Close one first.")
            }
            if let gate {
                for await _ in gate { break }
            }
            var fds: [Int32] = [0, 0]
            guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { throw POSIXError(.EIO) }
            lock.withLock { _peers.append(Peer(fd: fds[1])) }
            return TerminalLink(handle: FileHandle(fileDescriptor: fds[0], closeOnDealloc: false))
        }
    }

    /// Waits up to two seconds for `condition`.
    private func eventually(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<200 {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return condition()
    }

    private func names(_ shells: RunShells, _ runId: String = "run_1") -> [String] {
        shells.shells(of: runId).map(\.name)
    }

    @Test func theFirstShowOpensBashOneAndHidingKeepsIt() async {
        let client = FakeShellClient()
        let shells = RunShells(client: client)
        shells.toggle(runId: "run_1", state: .running)
        #expect(shells.isShown("run_1"))
        #expect(names(shells) == ["bash 1"])
        #expect(await eventually { shells.shells(of: "run_1").first?.state == .open })
        #expect(client.calls.first?.rows == 24 && client.calls.first?.columns == 80)
        shells.toggle(runId: "run_1", state: .running)
        #expect(!shells.isShown("run_1"))
        shells.toggle(runId: "run_1", state: .running)
        #expect(names(shells) == ["bash 1"])
        #expect(client.calls.count == 1)
    }

    @Test func theToggleDoesNotShowANotRunningRun() {
        let shells = RunShells(client: FakeShellClient())
        for state in [RunState.paused, .starting, .completed] {
            shells.toggle(runId: "run_1", state: state)
            #expect(!shells.isShown("run_1"))
            #expect(shells.shells(of: "run_1").isEmpty)
        }
    }

    @Test func newNamesTakeTheSmallestFreeNumber() {
        #expect(RunShells.nextDefaultName([]) == "bash 1")
        #expect(RunShells.nextDefaultName(["bash 1", "bash 3"]) == "bash 2")
        #expect(RunShells.nextDefaultName(["bash 2", "logs"]) == "bash 1")
        #expect(RunShells.nextDefaultName(["bash 1", "bash 01", "bash x"]) == "bash 2")
    }

    @Test func closingATabFreesItsNumberAndEndsTheShell() async {
        let client = FakeShellClient()
        let shells = RunShells(client: client)
        shells.addShell(runId: "run_1")
        shells.addShell(runId: "run_1")
        shells.addShell(runId: "run_1")
        #expect(names(shells) == ["bash 1", "bash 2", "bash 3"])
        #expect(await eventually { client.peers.count == 3 })
        #expect(await eventually { shells.shells(of: "run_1").allSatisfy { $0.state == .open } })
        let second = shells.shells(of: "run_1")[1].id
        shells.select(second, runId: "run_1")
        shells.close(second, runId: "run_1")
        #expect(names(shells) == ["bash 1", "bash 3"])
        #expect(shells.selected(in: "run_1") == shells.shells(of: "run_1")[1].id)
        // The opens ran at once, so the peers are in the order the opens finished, not in tab
        // order: exactly one of them, the closed tab's, sees its end.
        #expect(await eventually { client.peers.filter { $0.closedNow() }.count == 1 })
        shells.addShell(runId: "run_1")
        #expect(names(shells) == ["bash 1", "bash 3", "bash 2"])
        for peer in client.peers { peer.end() }
    }

    @Test func renameKeepsOnlyAValidName() {
        let shells = RunShells(client: FakeShellClient())
        shells.addShell(runId: "run_1")
        let id = shells.shells(of: "run_1")[0].id
        #expect(shells.rename(id, runId: "run_1", to: "  logs\u{1B}[31m\n "))
        #expect(names(shells) == ["logs[31m"])
        #expect(!shells.rename(id, runId: "run_1", to: " \u{7}\t "))
        #expect(!shells.rename(id, runId: "run_1", to: String(repeating: "a", count: 41)))
        #expect(names(shells) == ["logs[31m"])
        #expect(shells.rename(id, runId: "run_1", to: String(repeating: "b", count: 40)))
        #expect(RunShells.cleanName("a\u{0}b\u{7F}c") == "abc")
    }

    @Test func returnKeepsAndEscapeLeaves() {
        let shells = RunShells(client: FakeShellClient())
        shells.addShell(runId: "run_1")
        let id = shells.shells(of: "run_1")[0].id
        shells.beginRename(id, runId: "run_1")
        #expect(shells.renaming(in: "run_1") == id)
        #expect(shells.renameDraft(in: "run_1") == "bash 1")
        shells.setRenameDraft("build", runId: "run_1")
        shells.cancelRename(runId: "run_1")
        #expect(names(shells) == ["bash 1"])
        #expect(shells.renaming(in: "run_1") == nil)
        shells.beginRename(id, runId: "run_1")
        shells.setRenameDraft("build", runId: "run_1")
        shells.commitRename(runId: "run_1")
        #expect(names(shells) == ["build"])
        shells.beginRename(id, runId: "run_1")
        shells.setRenameDraft("   ", runId: "run_1")
        shells.commitRename(runId: "run_1")
        #expect(names(shells) == ["build"])
    }

    @Test func theNinthShellShowsTheDaemonsErrorAsItIs() async {
        let client = FakeShellClient()
        let shells = RunShells(client: client)
        for _ in 0..<9 { shells.addShell(runId: "run_1") }
        #expect(names(shells) == (1...9).map { "bash \($0)" })
        // The nine opens run at once, so the daemon may refuse any one of them, not
        // necessarily the last tab's. Exactly one is refused, with the daemon's text.
        let refusal = RunShells.State.failed(
            "This run has 8 shell terminals open. Close one first.")
        #expect(
            await eventually {
                let states = shells.shells(of: "run_1").map(\.state)
                return states.filter { $0 == refusal }.count == 1
                    && states.filter { $0 == .open }.count == 8
            })
        #expect(shells.shells(of: "run_1").count == 9)
        for peer in client.peers { peer.end() }
    }

    @Test func anOpenThatFinishesAfterTheRunEndedIsClosedAndNotAddedBack() async {
        let client = FakeShellClient()
        let (gate, open) = AsyncStream<Void>.makeStream()
        client.gate = gate
        let shells = RunShells(client: client)
        shells.toggle(runId: "run_1", state: .running)
        #expect(await eventually { client.calls.count == 1 })
        shells.update(runId: "run_1", state: .completed)
        #expect(shells.shells(of: "run_1").isEmpty)
        open.yield()
        #expect(await eventually { client.peers.count == 1 })
        #expect(await client.peers[0].closedByApp())
        #expect(shells.shells(of: "run_1").isEmpty)
        #expect(!shells.isShown("run_1"))
        client.peers[0].end()
    }

    @Test func aShellThatEndsKeepsItsTab() async throws {
        let client = FakeShellClient()
        let shells = RunShells(client: client)
        shells.addShell(runId: "run_1")
        #expect(await eventually { client.peers.count == 1 })
        #expect(await eventually { shells.shells(of: "run_1").first?.state == .open })
        try client.peers[0].tell(.data(Array("$ exit\r\n".utf8)))
        try client.peers[0].tell(.exit(code: 0, signal: 0))
        #expect(await eventually { shells.shells(of: "run_1").first?.state == .ended })
        #expect(names(shells) == ["bash 1"])
        #expect(RunShells.endedLine == "Shell ended.")
        client.peers[0].end()
    }

    @Test func theGuestsRefusalShowsAsPlainText() async throws {
        let client = FakeShellClient()
        let shells = RunShells(client: client)
        shells.addShell(runId: "run_1")
        #expect(await eventually { client.peers.count == 1 })
        try client.peers[0].tell(.stderr(Array("Eight shell terminals are open already.\n".utf8)))
        client.peers[0].end()
        #expect(
            await eventually {
                shells.shells(of: "run_1").first?.state
                    == .failed("Eight shell terminals are open already.")
            })
    }

    @Test func theTabNameNeverComesFromTheGuest() async throws {
        let client = FakeShellClient()
        let shells = RunShells(client: client)
        shells.addShell(runId: "run_1")
        #expect(await eventually { client.peers.count == 1 })
        let id = shells.shells(of: "run_1")[0].id
        var seen = Data()
        _ = shells.connectScreen(id) { seen.append($0) }
        try client.peers[0].tell(.data(Array("\u{1B}]0;evil\u{07}\u{1B}]2;worse\u{1B}\\$ ".utf8)))
        #expect(await eventually { String(decoding: seen, as: UTF8.self) == "$ " })
        #expect(names(shells) == ["bash 1"])
        #expect(!shells.screenText(of: id).contains("evil"))
        client.peers[0].end()
    }

    @Test func aShellsClipboardSetGoesOnlyToTheConnectedScreensHandler() async throws {
        let client = FakeShellClient()
        let shells = RunShells(client: client)
        shells.addShell(runId: "run_1")
        #expect(await eventually { client.peers.count == 1 })
        let id = shells.shells(of: "run_1")[0].id
        let set = "\u{1B}]52;c;\(Data("copied".utf8).base64EncodedString())\u{07}"
        var seen = Data()
        var texts: [String] = []
        let token = try #require(
            shells.connectScreen(
                id, onOutput: { seen.append($0) }, onClipboard: { texts.append($0) }))
        try client.peers[0].tell(.data(Array((set + "$ ").utf8)))
        #expect(await eventually { texts == ["copied"] })
        #expect(await eventually { String(decoding: seen, as: UTF8.self) == "$ " })
        shells.disconnectScreen(id, token: token)
        try client.peers[0].tell(.data(Array((set + "# ").utf8)))
        #expect(await eventually { shells.screenText(of: id).hasSuffix("# ") })
        try? await Task.sleep(for: .milliseconds(50))
        #expect(texts == ["copied"])
        client.peers[0].end()
    }

    @Test func aScreenMadeAgainGetsTheOutputSoFar() async throws {
        let client = FakeShellClient()
        let shells = RunShells(client: client)
        shells.addShell(runId: "run_1")
        #expect(await eventually { client.peers.count == 1 })
        let id = shells.shells(of: "run_1")[0].id
        try client.peers[0].tell(.data(Array("hello\r\n".utf8)))
        #expect(await eventually { shells.screenText(of: id) == "hello\r\n" })
        var replay = Data()
        let token = try #require(shells.connectScreen(id) { replay.append($0) })
        #expect(String(decoding: replay, as: UTF8.self) == "hello\r\n")
        shells.disconnectScreen(id, token: token)
        client.peers[0].end()
    }

    @Test func switchingRunsKeepsTheShells() async {
        let client = FakeShellClient()
        let shells = RunShells(client: client)
        shells.toggle(runId: "run_1", state: .running)
        let id = shells.shells(of: "run_1")[0].id
        shells.rename(id, runId: "run_1", to: "server")
        shells.setShare(0.6, runId: "run_1")
        shells.toggle(runId: "run_2", state: .running)
        #expect(names(shells, "run_2") == ["bash 1"])
        #expect(names(shells) == ["server"])
        #expect(shells.isShown("run_1"))
        #expect(shells.share(of: "run_1") == 0.6)
        #expect(await eventually { client.peers.count == 2 })
        for peer in client.peers { peer.end() }
    }

    @Test func theShareStaysBetweenAFifthAndFourFifths() {
        let shells = RunShells(client: nil)
        #expect(shells.share(of: "run_1") == RunShells.defaultShare)
        shells.setShare(0.05, runId: "run_1")
        #expect(shells.share(of: "run_1") == 0.2)
        shells.setShare(0.95, runId: "run_1")
        #expect(shells.share(of: "run_1") == 0.8)
        shells.setShare(.nan, runId: "run_1")
        #expect(shells.share(of: "run_1") == 0.8)
    }

    @Test func aRunThatLeavesRunningLosesItsShells() async {
        let client = FakeShellClient()
        let shells = RunShells(client: client)
        shells.toggle(runId: "run_1", state: .running)
        shells.addShell(runId: "run_1")
        #expect(await eventually { client.peers.count == 2 })
        shells.update(runId: "run_1", state: .paused)
        #expect(names(shells).count == 2)
        shells.update(runId: "run_1", state: .completed)
        #expect(shells.shells(of: "run_1").isEmpty)
        #expect(!shells.isShown("run_1"))
        for peer in client.peers { #expect(await peer.closedByApp()) }
        for peer in client.peers { peer.end() }
    }

    @Test func theRunListDropsShellsOfEndedAndGoneRuns() async {
        let client = FakeShellClient()
        let shells = RunShells(client: client)
        shells.addShell(runId: "run_1")
        shells.addShell(runId: "run_2")
        shells.addShell(runId: "run_3")
        #expect(await eventually { client.peers.count == 3 })
        let running = RunSummary(
            id: "run_1", projectId: "p", agentId: "x", state: .running, cwd: "/", profile: "d")
        let ended = RunSummary(
            id: "run_2", projectId: "p", agentId: "x", state: .failed, cwd: "/", profile: "d")
        shells.sync(runs: [running, ended])
        #expect(names(shells, "run_1") == ["bash 1"])
        #expect(shells.shells(of: "run_2").isEmpty)
        #expect(shells.shells(of: "run_3").isEmpty)
        for peer in client.peers { peer.end() }
    }

    @Test func noClientOpensNothing() {
        let shells = RunShells(client: nil)
        #expect(!shells.hasClient)
        shells.addShell(runId: "run_1")
        #expect(shells.shells(of: "run_1").isEmpty)
    }

    @Test func resizeIsKeptForTheNextShellAndChecked() async {
        let client = FakeShellClient()
        let shells = RunShells(client: client)
        shells.addShell(runId: "run_1")
        let id = shells.shells(of: "run_1")[0].id
        shells.resize(id, cols: 0, rows: 40)
        shells.resize(id, cols: 1001, rows: 40)
        shells.resize(id, cols: 120, rows: 40)
        // The two shells open on tasks of their own, so their order is free without this wait.
        #expect(await eventually { client.calls.count == 1 })
        shells.addShell(runId: "run_1")
        #expect(await eventually { client.calls.count == 2 })
        #expect(client.calls[1].rows == 40 && client.calls[1].columns == 120)
        #expect(await eventually { client.peers.count == 2 })
        for peer in client.peers { peer.end() }
    }
}
