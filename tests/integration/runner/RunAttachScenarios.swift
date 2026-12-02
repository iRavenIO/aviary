import Foundation

// M2b plan task 9: run-attach and run-cast. Each drives the built `aviary` against the built
// `aviaryd` and boots VMs, so each refuses to start unless AVIARY_ALLOW_VM=1 is set.

/// `run-attach`: more terminals on one run (ruling T3).
struct RunAttachScenario: HostScenario {
    let info = ScenarioInfo(
        name: "run-attach", task: 9, boots: true,
        summary: "aviary attach: two terminals share a run, last resize wins, a fifth is refused",
        steps: RunKit.steps + [
            "Start a run on a pty and wait for the shell; `aviary attach <id>` on a second pty",
            "The second terminal sees no earlier output; output reaches both; input from the "
                + "second reaches the agent; a resize of the second sets the guest's size",
            "A third and a fourth terminal attach; a fifth is refused and the run goes on; "
                + "the fourth is hung up and leaves alone",
            "`exit 5` ends the run: every terminal exits 5; a later attach is refused",
            RunKit.end,
        ],
        downloads: "none beyond the images", vmBoots: "1 run after the setup")

    func runHosted(_ host: HostContext) async throws {
        let session = try await HostSession.open(host: host, agent: .bash, warmUp: ["-c", "true"])
        defer { session.closeNow() }
        let checks = Checks(log: host.log)
        let first = try session.spawn(
            ["run", "--wait-image", "--no-banner"], mode: .pty(rows: 24, columns: 80))
        var mark = try await RunKit.waitForShell(first)
        let ids = try await session.activeRunIDs()
        guard let id = ids.first, ids.count == 1 else {
            throw ScenarioFailure("Expected one run to attach to, found \(ids).")
        }

        let second = try session.spawn(["attach", id], mode: .pty(rows: 24, columns: 80))
        // The attach is in place when a command typed into it comes back on it.
        second.send("echo JOINED-$((1+1))\n")
        let joined = try? await second.wait(for: "JOINED-2", timeout: .seconds(60))
        checks.expect(
            joined != nil, "run-attach", "input from the second terminal reaches the agent",
            measured: DrivenProgram.tail(second.bytes))
        checks.expect(
            !second.text.contains("READY-42"), "run-attach",
            "a late terminal sees no earlier output", measured: DrivenProgram.tail(second.bytes))
        let echoed = try? await first.wait(for: "JOINED-2", after: mark, timeout: .seconds(30))
        checks.expect(
            echoed != nil, "run-attach", "output reaches the first terminal too",
            measured: DrivenProgram.tail(first.bytes))
        mark = echoed ?? mark

        second.resize(rows: 33, columns: 99)
        try await Task.sleep(for: .milliseconds(500))
        first.send("echo SIZE $(stty size)\n")
        let sized = try? await first.wait(for: "SIZE 33 99", after: mark, timeout: .seconds(30))
        checks.expect(
            sized != nil, "run-attach", "the last resize wins: stty size is 33 99",
            measured: "\(first.text(after: mark).suffix(200))")

        let third = try session.spawn(["attach", id], mode: .pty(rows: 24, columns: 80))
        let fourth = try session.spawn(["attach", id], mode: .pty(rows: 24, columns: 80))
        third.send("echo THIRD-$((2+1))\n")
        fourth.send("echo FOURTH-$((2+2))\n")
        let three = try? await third.wait(for: "THIRD-3", timeout: .seconds(60))
        let four = try? await fourth.wait(for: "FOURTH-4", timeout: .seconds(60))
        checks.expect(
            three != nil && four != nil, "run-attach", "a third and a fourth terminal attach",
            measured: "third \(three != nil), fourth \(four != nil)")
        let fifth = try session.spawn(["attach", id], mode: .pty(rows: 24, columns: 80))
        let refused = try await fifth.waitForExit(timeout: .seconds(60))
        checks.expect(
            refused.shellStatus == 69, "run-attach", "a fifth terminal is refused with exit 69",
            measured: "\(refused), \(DrivenProgram.tail(fifth.bytes))")

        // Review B finding B-1: an attached terminal that goes away leaves the run alone.
        // Ctrl-D on a pty would be typed input for the shell, so the terminal is hung up instead.
        fourth.signal(SIGHUP)
        let detached = try await fourth.waitForExit(timeout: .seconds(60))
        mark = sized ?? mark
        first.send("echo STILL-$((3+4))\n")
        let still = try? await first.wait(for: "STILL-7", after: mark, timeout: .seconds(30))
        checks.expect(
            detached.shellStatus == 128 + SIGHUP && still != nil, "run-attach",
            "an attached terminal that is hung up exits 129 and the run goes on",
            measured: "\(detached), run answers \(still != nil)")

        first.send("exit 5\n")
        let all = [first, second, third]
        var statuses: [Int32] = []
        for program in all {
            statuses.append(try await program.waitForExit(timeout: RunKit.exitLimit).shellStatus)
        }
        checks.expect(
            statuses == [5, 5, 5], "run-attach", "every terminal exits with the run's code 5",
            measured: "\(statuses)")
        let late = try session.spawn(["attach", id], mode: .pipes)
        let lateStatus = try await late.waitForExit(timeout: .seconds(60))
        checks.expect(
            lateStatus.shellStatus != 0 && lateStatus.shellStatus != 5, "run-attach",
            "an attach after the run ended is refused",
            measured: "\(lateStatus), \(late.errorText.suffix(160))")
        try checks.finish()
    }
}

/// `run-cast`: the terminal recording of a run (ruling T4).
struct RunCastScenario: HostScenario {
    let info = ScenarioInfo(
        name: "run-cast", task: 9, boots: true,
        summary: "terminal.cast: asciicast v2 with output and resize, no input, mode 0600",
        steps: RunKit.steps + [
            "Run a shell on a pty of 24 by 80; print a line, resize to 40 by 120, type a line "
                + "that the shell does not echo (`read -s`), exit",
            "runs/<id>/terminal.cast: mode 0600; a header with version 2 and 80 by 24; every "
                + "line is JSON; an output event holds the printed line; a resize event says "
                + "120x40; no input event; the typed line is nowhere in the file",
            RunKit.end,
        ],
        downloads: "none beyond the images", vmBoots: "1 run after the setup")

    func runHosted(_ host: HostContext) async throws {
        let session = try await HostSession.open(host: host, agent: .bash, warmUp: ["-c", "true"])
        defer { session.closeNow() }
        let checks = Checks(log: host.log)
        let typed = "hunter2-typed-line"
        let run = try session.spawn(
            ["run", "--wait-image", "--no-banner"], mode: .pty(rows: 24, columns: 80))
        var mark = try await RunKit.waitForShell(run)
        let ids = try await session.activeRunIDs()
        guard let id = ids.first, ids.count == 1 else {
            throw ScenarioFailure("Expected one run, found \(ids).")
        }
        run.send("echo CAST-$((20+3))\n")
        mark = try await run.wait(for: "CAST-23", after: mark, timeout: .seconds(30))
        run.resize(rows: 40, columns: 120)
        try await Task.sleep(for: .milliseconds(500))
        run.send("read -s SECRET; echo GOT-${#SECRET}\n")
        try await Task.sleep(for: .milliseconds(500))
        run.send(typed + "\n")
        mark = try await run.wait(
            for: "GOT-\(typed.utf8.count)", after: mark, timeout: .seconds(30))
        run.send("exit\n")
        let status = try await run.waitForExit(timeout: RunKit.exitLimit)
        checks.expect(status.shellStatus == 0, "run-cast", "exit status 0", measured: "\(status)")

        let cast = session.layout.dataRoot.appendingPathComponent("runs/\(id)/terminal.cast")
        var info = stat()
        var found = lstat(cast.path, &info) == 0
        for _ in 0..<40 where !found {
            try await Task.sleep(for: .milliseconds(250))
            found = lstat(cast.path, &info) == 0
        }
        guard found else { throw ScenarioFailure("No recording at \(cast.path).") }
        // The daemon may still be closing the file: give the last line a moment.
        try await Task.sleep(for: .seconds(1))
        _ = lstat(cast.path, &info)
        checks.expect(
            info.st_mode & S_IFMT == S_IFREG && info.st_mode & 0o777 == 0o600, "run-cast",
            "the recording is a regular file of mode 0600",
            measured: String(info.st_mode, radix: 8))
        let data = try Data(contentsOf: cast)
        let lines = data.split(separator: 0x0A, omittingEmptySubsequences: true)
        let parsed = lines.map { try? JSONSerialization.jsonObject(with: Data($0)) }
        checks.expect(
            !lines.isEmpty && !parsed.contains { $0 == nil }, "run-cast", "every line is JSON",
            measured: "\(lines.count) lines, \(parsed.filter { $0 == nil }.count) not JSON")
        let header = parsed.first.flatMap { $0 as? [String: Any] }
        checks.expect(
            header?["version"] as? Int == 2 && header?["width"] as? Int == 80
                && header?["height"] as? Int == 24, "run-cast",
            "the header says version 2, 80 by 24", measured: "\(header ?? [:])")
        let events = parsed.dropFirst().compactMap { $0 as? [Any] }
        let kinds = events.compactMap { $0.count == 3 ? $0[1] as? String : nil }
        let times = events.compactMap { ($0.first as? NSNumber)?.doubleValue }
        checks.expect(
            kinds.count == lines.count - 1 && times.count == kinds.count
                && zip(times, times.dropFirst()).allSatisfy { $0 <= $1 }, "run-cast",
            "every event is [time, kind, text] and the times never go back",
            measured: "\(kinds.count) events")
        checks.expect(
            Set(kinds).isSubset(of: ["o", "r"]), "run-cast", "only output and resize events",
            measured: "\(Set(kinds).sorted())")
        let output = events.filter { $0[1] as? String == "o" }.compactMap { $0[2] as? String }
            .joined()
        checks.expect(
            output.contains("CAST-23"), "run-cast", "an output event holds the printed line",
            measured: "\(output.count) characters of output")
        let resizes = events.filter { $0[1] as? String == "r" }.compactMap { $0[2] as? String }
        checks.expect(
            resizes.contains("120x40"), "run-cast", "a resize event says 120x40",
            measured: "\(resizes)")
        checks.expect(
            data.range(of: Data(typed.utf8)) == nil, "run-cast",
            "the typed line is nowhere in the recording", measured: "\(data.count) bytes")
        try checks.finish()
    }
}
