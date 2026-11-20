import AviaryKit
import Darwin
import Foundation
import Synchronization
import Testing

@testable import AviaryGateway

// Every child here is /bin/sh, /bin/sleep or a tool every Mac has. Every test ends its children:
// `withSupervisor` stops what still runs, even when the test fails.

/// Collects the log sink's lines.
private final class LineBox: Sendable {
    private let lines = Mutex<[HelperLogLine]>([])

    var all: [HelperLogLine] { lines.withLock { $0 } }

    func add(_ line: HelperLogLine) { lines.withLock { $0.append(line) } }

    /// Waits until `predicate` holds for the lines, at most `timeout`.
    func wait(
        timeout: Duration = .seconds(5), until predicate: ([HelperLogLine]) -> Bool
    ) async -> [HelperLogLine] {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            let current = all
            if predicate(current) { return current }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return all
    }
}

/// Counts calls, for `closeParentCopy`.
private final class Counter: Sendable {
    private let value = Mutex(0)
    var count: Int { value.withLock { $0 } }
    func bump() { value.withLock { $0 += 1 } }
}

private func withSupervisor(
    _ body: (HelperSupervisor, LineBox) async throws -> Void
) async throws {
    let box = LineBox()
    let supervisor = HelperSupervisor { box.add($0) }
    do {
        try await body(supervisor, box)
    } catch {
        await supervisor.stopAll(grace: .milliseconds(100))
        throw error
    }
    await supervisor.stopAll(grace: .milliseconds(100))
    #expect(await supervisor.running.isEmpty)
}

private func shell(_ name: String, _ script: String, _ descriptors: [HandedDescriptor] = [])
    -> HelperSpec
{
    HelperSpec(
        name: name, executable: "/bin/sh", arguments: ["-c", script], descriptors: descriptors)
}

/// The open descriptors of another process of this user, read from the kernel.
private func openDescriptors(of pid: Int32) -> [Int32] {
    let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
    guard size > 0 else { return [] }
    let stride = MemoryLayout<proc_fdinfo>.stride
    var infos = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(size) / stride + 8)
    let used = infos.withUnsafeMutableBytes {
        proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count))
    }
    guard used > 0 else { return [] }
    return infos.prefix(Int(used) / stride).map(\.proc_fd).sorted()
}

/// Polls until the child's descriptor table equals `expected`. The shell's own short-lived
/// copies disappear once it has run `exec`.
private func waitForDescriptors(of pid: Int32, toBe expected: [Int32]) async -> [Int32] {
    let deadline = ContinuousClock.now + .seconds(3)
    var seen = openDescriptors(of: pid)
    while seen != expected && ContinuousClock.now < deadline {
        try? await Task.sleep(for: .milliseconds(20))
        seen = openDescriptors(of: pid)
    }
    return seen
}

private func makePipe() throws -> (read: Int32, write: Int32) {
    var fds: [Int32] = [-1, -1]
    try #require(pipe(&fds) == 0)
    return (fds[0], fds[1])
}

private func makeSocketPair(_ type: Int32) throws -> (Int32, Int32) {
    var fds: [Int32] = [-1, -1]
    try #require(socketpair(AF_UNIX, type, 0, &fds) == 0)
    return (fds[0], fds[1])
}

/// Reads until end of file, at most `timeout`.
private func readAll(_ fd: Int32, timeout: Duration = .seconds(3)) -> String {
    var bytes: [UInt8] = []
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        guard waitReadable(fd, milliseconds: 100) else { continue }
        var chunk = [UInt8](repeating: 0, count: 256)
        let count = chunk.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
        if count <= 0 { break }
        bytes += chunk.prefix(count)
    }
    return String(decoding: bytes, as: UTF8.self)
}

/// Reads exactly `count` bytes from a stream, at most 3 s.
private func readExactly(_ fd: Int32, _ count: Int) -> String {
    var bytes: [UInt8] = []
    let deadline = ContinuousClock.now + .seconds(3)
    while bytes.count < count && ContinuousClock.now < deadline {
        guard waitReadable(fd, milliseconds: 100) else { continue }
        var chunk = [UInt8](repeating: 0, count: count - bytes.count)
        let got = chunk.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
        if got <= 0 { break }
        bytes += chunk.prefix(got)
    }
    return String(decoding: bytes, as: UTF8.self)
}

private func waitReadable(_ fd: Int32, milliseconds: Int32) -> Bool {
    var entry = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
    return poll(&entry, 1, milliseconds) == 1
}

@Suite struct HelperSupervisorTests {
    // MARK: Descriptors

    @Test func theChildSeesExactlyThePassedDescriptors() async throws {
        let tokenPipe = try makePipe()
        let (hostEnd, helperEnd) = try makeSocketPair(SOCK_STREAM)
        // A decoy that is not close-on-exec: without the supervisor it would leak.
        let decoy = fcntl(tokenPipe.read, F_DUPFD, 100)
        try #require(decoy >= 100)
        try #require(fcntl(decoy, F_GETFD) & FD_CLOEXEC == 0)
        defer {
            close(decoy)
            close(tokenPipe.read)
            close(hostEnd)
        }

        try await withSupervisor { supervisor, _ in
            let spec = shell(
                "probe", "printf three >&3; printf four >&4; exec /bin/sleep 30",
                [.owned(tokenPipe.write, as: 3), .owned(helperEnd, as: 4)])
            let helper = try await supervisor.start(spec)
            #expect(readExactly(tokenPipe.read, 5) == "three")
            #expect(readExactly(hostEnd, 4) == "four")
            let seen = await waitForDescriptors(of: helper.pid, toBe: [0, 1, 2, 3, 4])
            #expect(seen == [0, 1, 2, 3, 4])
            #expect(!seen.contains(decoy))
        }
    }

    @Test func descriptorsArriveAtTheirNumbersWhenSourcesAndTargetsCross() async throws {
        let first = try makePipe()
        let second = try makePipe()
        // Place the two write ends so that each one's number is the other's target.
        let low = fcntl(first.write, F_DUPFD_CLOEXEC, 200)
        let high = fcntl(second.write, F_DUPFD_CLOEXEC, low + 1)
        try #require(low >= 200 && high > low)
        close(first.write)
        close(second.write)
        defer {
            close(first.read)
            close(second.read)
        }

        try await withSupervisor { supervisor, _ in
            let script = "printf first >&\(high); printf second >&\(low)"
            let spec = shell("crossed", script, [.owned(low, as: high), .owned(high, as: low)])
            let helper = try await supervisor.start(spec)
            #expect(await helper.waitForExit(timeout: .seconds(3)) == .exited(code: 0))
            #expect(readAll(first.read) == "first")
            #expect(readAll(second.read) == "second")
        }
    }

    @Test func standardOutputIsDevNullUnlessHandedAtOne() async throws {
        let output = try makePipe()
        defer { close(output.read) }
        try await withSupervisor { supervisor, _ in
            let quiet = try await supervisor.start(shell("quiet", "echo lost"))
            #expect(await quiet.waitForExit(timeout: .seconds(3)) == .exited(code: 0))
            let loud = try await supervisor.start(
                shell("loud", "echo result", [.owned(output.write, as: 1)]))
            #expect(await loud.waitForExit(timeout: .seconds(3)) == .exited(code: 0))
            #expect(readAll(output.read) == "result\n")
        }
    }

    @Test func refusesBadDescriptorNumbersAndPaths() async throws {
        let spare = try makePipe()
        defer {
            close(spare.read)
            close(spare.write)
        }
        try await withSupervisor { supervisor, _ in
            let never = Counter()
            let keep = { (fd: Int32, number: Int32) in
                HandedDescriptor(fd, as: number) { never.bump() }
            }
            let cases: [HelperSpec] = [
                shell("zero", "true", [keep(spare.write, 0)]),
                shell("two", "true", [keep(spare.write, 2)]),
                shell("twice", "true", [keep(spare.write, 3), keep(spare.read, 3)]),
                shell("closed", "true", [keep(9_999, 3)]),
                HelperSpec(name: "relative", executable: "bin/sh"),
                HelperSpec(name: "", executable: "/bin/sh"),
                HelperSpec(name: "profile", executable: "/bin/sh", sandboxProfile: "x.sb"),
                HelperSpec(
                    name: "missing", executable: "/nonexistent/helper",
                    descriptors: [keep(spare.write, 3)]),
            ]
            for spec in cases {
                await #expect(throws: AviaryError.self, "\(spec.name)") {
                    _ = try await supervisor.start(spec)
                }
            }
            // A start that fails leaves the caller's descriptors alone.
            #expect(never.count == 0)
            #expect(fcntl(spare.write, F_GETFD) != -1)
            #expect(await supervisor.running.isEmpty)
        }
    }

    // MARK: Exit reports

    @Test func aKilledChildIsReportedWithinOneSecond() async throws {
        try await withSupervisor { supervisor, _ in
            let reported = Mutex<HelperExit?>(nil)
            let helper = try await supervisor.start(
                HelperSpec(name: "sleeper", executable: "/bin/sleep", arguments: ["30"])
            ) { _, exit in reported.withLock { $0 = exit } }
            #expect(helper.exit == nil)
            let clock = ContinuousClock()
            let killedAt = clock.now
            #expect(kill(helper.pid, SIGKILL) == 0)
            let exit = await helper.waitForExit(timeout: .seconds(1))
            #expect(exit == .signaled(signal: SIGKILL))
            #expect(clock.now - killedAt < .seconds(1))
            // The callback runs once, on a background queue.
            let deadline = clock.now + .seconds(1)
            while reported.withLock({ $0 }) == nil && clock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(reported.withLock { $0 } == .signaled(signal: SIGKILL))
            #expect(await supervisor.running.isEmpty)
            #expect(!helper.send(SIGTERM))
        }
    }

    @Test func exitStatusIsReportedEvenForAnImmediateExit() async throws {
        try await withSupervisor { supervisor, _ in
            for code in [0, 3, 7] {
                let helper = try await supervisor.start(shell("exit\(code)", "exit \(code)"))
                let exit = await helper.waitForExit(timeout: .seconds(3))
                #expect(exit == .exited(code: Int32(code)))
            }
            let killed = try await supervisor.start(shell("self", "kill -USR1 $$"))
            #expect(await killed.waitForExit(timeout: .seconds(3)) == .signaled(signal: SIGUSR1))
        }
    }

    @Test func waitStatusDecoding() {
        #expect(HelperProcess.decode(0) == .exited(code: 0))
        #expect(HelperProcess.decode(7 << 8) == .exited(code: 7))
        #expect(HelperProcess.decode(9) == .signaled(signal: 9))
        #expect(HelperProcess.decode(15 | 0x80) == .signaled(signal: 15))
        #expect(HelperProcess.decode(0x137f) == .unknown)
    }

    // MARK: The parent's copy (amendment B16)

    @Test func afterTheChildDiesItsSocketPairReadsEndOfFile() async throws {
        let (hostEnd, helperEnd) = try makeSocketPair(SOCK_STREAM)
        defer { close(hostEnd) }
        try await withSupervisor { supervisor, _ in
            let helper = try await supervisor.start(
                HelperSpec(
                    name: "netstack", executable: "/bin/sleep", arguments: ["30"],
                    descriptors: [.owned(helperEnd, as: 3)]))
            // The parent's copy is closed; the child holds the only one. The end of file read
            // below proves it. The descriptor number itself is not checked: tests run at the
            // same time in this process and may have been given that number again.
            #expect(!waitReadable(hostEnd, milliseconds: 200))
            #expect(kill(helper.pid, SIGKILL) == 0)
            #expect(await helper.waitForExit(timeout: .seconds(1)) == .signaled(signal: SIGKILL))
            #expect(waitReadable(hostEnd, milliseconds: 1000))
            var byte: UInt8 = 0
            // Never blocks: a pair that stayed open fails here instead of hanging the test.
            #expect(recv(hostEnd, &byte, 1, MSG_DONTWAIT) == 0)
        }
    }

    @Test func aDatagramPairIsCutWhenTheChildDies() async throws {
        let (vmEnd, helperEnd) = try makeSocketPair(SOCK_DGRAM)
        defer { close(vmEnd) }
        let calls = Counter()
        try await withSupervisor { supervisor, _ in
            let handed = HandedDescriptor(helperEnd, as: 3) {
                calls.bump()
                close(helperEnd)
            }
            let helper = try await supervisor.start(
                HelperSpec(
                    name: "netstack", executable: "/bin/sleep", arguments: ["30"],
                    descriptors: [handed]))
            #expect(calls.count == 1)
            var byte: UInt8 = 1
            #expect(send(vmEnd, &byte, 1, 0) == 1)
            await supervisor.stop(helper, grace: .seconds(1))
            // The VM's end sees the link go: a send fails and a receive reads nothing. On a
            // loaded Mac the kernel may take a moment to tear the pair down after the child
            // is reaped, so the send is tried for up to five seconds. A pair that stays open
            // (a leaked copy) still fails here.
            var cut = false
            for _ in 0..<100 where !cut {
                if send(vmEnd, &byte, 1, MSG_DONTWAIT) == -1, errno != EAGAIN, errno != ENOBUFS {
                    cut = true
                } else {
                    try await Task.sleep(for: .milliseconds(50))
                }
            }
            #expect(cut)
            #expect(recv(vmEnd, &byte, 1, MSG_DONTWAIT) <= 0)
        }
    }

    /// The control case: a parent that keeps its copy keeps the pair open after the child dies,
    /// so the end-of-file test above can fail.
    @Test func aCopyKeptByTheParentKeepsThePairOpen() async throws {
        let (hostEnd, helperEnd) = try makeSocketPair(SOCK_STREAM)
        defer {
            close(hostEnd)
            close(helperEnd)
        }
        try await withSupervisor { supervisor, _ in
            let helper = try await supervisor.start(
                HelperSpec(
                    name: "leaky", executable: "/bin/sleep", arguments: ["30"],
                    descriptors: [HandedDescriptor(helperEnd, as: 3) {}]))
            #expect(kill(helper.pid, SIGKILL) == 0)
            #expect(await helper.waitForExit(timeout: .seconds(1)) != nil)
            #expect(!waitReadable(hostEnd, milliseconds: 300))
        }
    }

    // MARK: The log sink

    @Test func stderrLinesReachTheSink() async throws {
        try await withSupervisor { supervisor, box in
            let script = #"printf '{"level":"info","msg":"one"}\nplain text\r\n{"msg":"last"}' >&2"#
            let helper = try await supervisor.start(shell("logger", script))
            #expect(await helper.waitForExit(timeout: .seconds(3)) == .exited(code: 0))
            let lines = await box.wait { $0.count >= 3 }
            #expect(
                lines.map(\.text) == [
                    #"{"level":"info","msg":"one"}"#, "plain text", #"{"msg":"last"}"#,
                ])
            #expect(lines.map(\.isJSONObject) == [true, false, true])
            #expect(lines.allSatisfy { $0.helper == "logger" && $0.pid == helper.pid })
            #expect(lines.allSatisfy { !$0.truncated })
        }
    }

    @Test func aLongLineIsCutAndTheNextLineIsWhole() async throws {
        try await withSupervisor { supervisor, box in
            let script =
                "/usr/bin/head -c 70000 /dev/zero | /usr/bin/tr '\\000' a >&2; echo >&2; echo after >&2"
            let helper = try await supervisor.start(shell("long", script))
            #expect(await helper.waitForExit(timeout: .seconds(3)) == .exited(code: 0))
            let lines = await box.wait { $0.count >= 2 }
            try #require(lines.count == 2)
            #expect(lines[0].truncated)
            #expect(lines[0].text.utf8.count == HelperSupervisor.maxLogLineBytes)
            #expect(lines[1].text == "after")
            #expect(!lines[1].truncated)
        }
    }

    // MARK: Stopping

    @Test func stopSendsSIGTERMFirst() async throws {
        try await withSupervisor { supervisor, _ in
            let helper = try await supervisor.start(
                HelperSpec(name: "sleeper", executable: "/bin/sleep", arguments: ["30"]))
            let exit = await supervisor.stop(helper, grace: .seconds(2))
            #expect(exit == .signaled(signal: SIGTERM))
            #expect(await supervisor.stop(helper) == exit)
        }
    }

    @Test func stopSendsSIGKILLAfterTheGracePeriod() async throws {
        try await withSupervisor { supervisor, box in
            let script = #"trap '' TERM; echo ready >&2; while :; do /bin/sleep 0.1; done"#
            let helper = try await supervisor.start(shell("stubborn", script))
            let ready = await box.wait { $0.contains { $0.text == "ready" } }
            try #require(ready.contains { $0.text == "ready" })
            let clock = ContinuousClock()
            let started = clock.now
            let exit = await supervisor.stop(helper, grace: .milliseconds(300))
            #expect(exit == .signaled(signal: SIGKILL))
            #expect(clock.now - started >= .milliseconds(300))
        }
    }

    @Test func stopAllEndsEveryChild() async throws {
        let box = LineBox()
        let supervisor = HelperSupervisor { box.add($0) }
        var helpers: [HelperProcess] = []
        for index in 0..<3 {
            helpers.append(
                try await supervisor.start(
                    HelperSpec(name: "s\(index)", executable: "/bin/sleep", arguments: ["30"])))
        }
        #expect(await supervisor.running.count == 3)
        await supervisor.stopAll(grace: .seconds(1))
        #expect(await supervisor.running.isEmpty)
        for helper in helpers {
            #expect(helper.exit == .signaled(signal: SIGTERM))
            #expect(!helper.send(SIGKILL))
        }
    }

    // MARK: The sandbox prefix (spec 15.5)

    @Test func theSandboxPrefixWrapsTheHelper() throws {
        let plain = try HelperSupervisor.commandLine(
            for: HelperSpec(name: "h", executable: "/opt/h", arguments: ["a", "b"]))
        #expect(plain.path == "/opt/h")
        #expect(plain.argv == ["/opt/h", "a", "b"])
        let boxed = try HelperSupervisor.commandLine(
            for: HelperSpec(
                name: "h", executable: "/opt/h", arguments: ["a"], sandboxProfile: "/p/h.sb"))
        #expect(boxed.path == "/usr/bin/sandbox-exec")
        #expect(boxed.argv == ["/usr/bin/sandbox-exec", "-f", "/p/h.sb", "/opt/h", "a"])
    }

    @Test func aSandboxedChildKeepsOnlyThePassedDescriptors() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("aviary-supervisor-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let profile = folder.appendingPathComponent("open.sb")
        try "(version 1)\n(allow default)\n".write(to: profile, atomically: true, encoding: .utf8)
        let tokenPipe = try makePipe()
        defer { close(tokenPipe.read) }

        try await withSupervisor { supervisor, _ in
            var spec = shell(
                "boxed", "printf boxed >&3; exec /bin/sleep 30", [.owned(tokenPipe.write, as: 3)])
            spec.sandboxProfile = profile.path
            let helper = try await supervisor.start(spec)
            #expect(readExactly(tokenPipe.read, 5) == "boxed")
            #expect(await waitForDescriptors(of: helper.pid, toBe: [0, 1, 2, 3]) == [0, 1, 2, 3])
        }
    }
}
