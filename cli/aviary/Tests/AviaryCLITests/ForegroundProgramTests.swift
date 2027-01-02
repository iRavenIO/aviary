import AviaryTestSupport
import Darwin
import Foundation
import Testing

@testable import aviary

/// A host program of `aviary sign-in`: it must run in the terminal's foreground
/// process group, so a program that puts the terminal in raw mode and reads `/dev/tty` (as
/// `claude setup-token` does) is not stopped by SIGTTOU or SIGTTIN.
@Suite(.serialized, .ownThreads) struct ForegroundProgramTests {
    /// A generous guard against a hang, not a limit on speed.
    static let guardSeconds: Double = 60

    private func folder() throws -> String {
        let made = FileManager.default.temporaryDirectory
            .appendingPathComponent("aviary-a1-" + UUID().uuidString).path
        try FileManager.default.createDirectory(
            atPath: made, withIntermediateDirectories: true)
        return made
    }

    private func script(_ text: String, named name: String, in folder: String) throws -> String {
        let path = folder + "/" + name
        try ("#!/bin/sh\n" + text).write(toFile: path, atomically: false, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: path)
        return path
    }

    /// Before the fix (Foundation `Process`) the child had a process group of its own.
    /// Also: it gets no signal ignored or blocked although the caller ignores SIGINT while it
    /// waits, and no descriptor of the caller other than 0, 1 and 2 (a daemon connection must
    /// not reach a host program).
    @Test func childStaysInTheCallersGroupWithCleanSignalsAndDescriptors() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let leaked = open("/dev/null", O_RDONLY)
        try #require(leaked >= 0)
        let high = fcntl(leaked, F_DUPFD, 200)
        close(leaked)
        try #require(high >= 200)
        defer { close(high) }
        let report = dir + "/report"
        _ = try script(
            """
            {
              ps -o pgid= -p $$ | tr -d ' '
              ps -o sigmask= -p $$ | tr -d ' '
              if [ -e /dev/fd/\(high) ]; then echo open; else echo closed; fi
            } > '\(report)'
            kill -INT $$
            exit 5
            """, named: "fake-setup", in: dir)
        let outcome = HostProgram.run(["fake-setup"], path: dir)
        // SIGINT has its default action again: the program ends by it and does not reach
        // `exit 5`.
        #expect(outcome == .exited(128 + SIGINT))
        let lines = try String(contentsOfFile: report, encoding: .utf8)
            .split(separator: "\n").map(String.init)
        try #require(lines.count == 3)
        #expect(lines[0] == String(getpgrp()))
        #expect(Int(lines[1], radix: 16) == 0)
        #expect(lines[2] == "closed")
    }

    @Test func endedBySignalIsReportedAsAShellDoes() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        _ = try script("kill -TERM $$\n", named: "fake-killed", in: dir)
        #expect(HostProgram.run(["fake-killed"], path: dir) == .exited(128 + SIGTERM))
    }

    /// Under a pty, as the person's terminal: the program puts the terminal in raw mode, reads
    /// one key from `/dev/tty`, and the caller goes on after it ends. Before the fix the program
    /// was stopped by SIGTTOU at `stty raw` and never printed READY.
    @Test func rawModeProgramRunsInTheForegroundOfAPty() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let standIn = try script(
            """
            old=$(stty -g < /dev/tty) || exit 3
            stty raw -echo < /dev/tty || exit 4
            echo READY
            key=$(dd bs=1 count=1 < /dev/tty 2>/dev/null)
            stty "$old" < /dev/tty
            echo "GOT:$key"
            exit 7
            """, named: "fake-ink", in: dir)
        // Everything the forked child runs is prepared and used once here, so the child only
        // makes system calls.
        #expect(ForegroundProgram(executable: "/usr/bin/true", arguments: []).run() == .exited(0))
        let program = ForegroundProgram(executable: standIn, arguments: [])
        try #require(program.ready)
        var master: Int32 = -1
        var slave: Int32 = -1
        try #require(openpty(&master, &slave, nil, nil, nil) == 0)
        defer { close(master) }
        // Swift marks fork unavailable; the test needs a child that owns a terminal.
        let forkSymbol = try #require(dlsym(UnsafeMutableRawPointer(bitPattern: -2), "fork"))
        let fork = unsafeBitCast(forkSymbol, to: (@convention(c) () -> pid_t).self)
        let child = fork()
        if child == 0 {
            close(master)
            setsid()
            _ = ioctl(slave, UInt(TIOCSCTTY), 0)
            dup2(slave, STDIN_FILENO)
            dup2(slave, STDOUT_FILENO)
            dup2(slave, STDERR_FILENO)
            if case .exited(let code) = program.run() { _exit(code) }
            _exit(99)
        }
        close(slave)
        try #require(child > 0)
        let deadline = Date().addingTimeInterval(Self.guardSeconds)
        var seen = ""
        func readUntil(_ marker: String) -> Bool {
            var buffer = [UInt8](repeating: 0, count: 256)
            while !seen.contains(marker), Date() < deadline {
                var poller = pollfd(fd: master, events: Int16(POLLIN), revents: 0)
                guard poll(&poller, 1, 200) > 0 else { continue }
                let got = read(master, &buffer, buffer.count)
                if got <= 0 { break }
                seen += String(decoding: buffer[0..<got], as: UTF8.self)
            }
            return seen.contains(marker)
        }
        let ready = readUntil("READY")
        if ready { _ = "x".withCString { write(master, $0, 1) } }
        let got = ready && readUntil("GOT:x")
        var status: Int32 = 0
        var ended = false
        while Date() < deadline {
            if waitpid(child, &status, WNOHANG) == child {
                ended = true
                break
            }
            usleep(20_000)
        }
        if !ended {
            kill(-child, SIGKILL)
            kill(child, SIGKILL)
            waitpid(child, &status, 0)
        }
        #expect(ready, "the program never reached raw mode: \(seen)")
        #expect(got)
        #expect(ended)
        #expect(ended && (status & 0x7f) == 0 && (status >> 8) & 0xff == 7)
    }
}
