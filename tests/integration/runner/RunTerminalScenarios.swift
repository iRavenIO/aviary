import Foundation

// The terminal scenarios: run-version, run-shell, run-resize, run-pipe and
// run-filter. Each drives the built `aviary` against the built `aviaryd` and boots VMs, so each
// refuses to start unless AVIARY_ALLOW_VM=1 is set.

/// `run-version`: the real agent definition runs `claude --version`.
struct RunVersionScenario: HostScenario {
    let info = ScenarioInfo(
        name: "run-version", task: 17, boots: true,
        summary:
            "The real definition: claude --version prints the pinned version, cold start timed",
        steps: RunKit.steps + [
            "The real definition without its API rules and sign-in; "
                + "`aviary run -- --version` in pipe mode: exit 0, standard output holds the pinned "
                + "version of claude-code.json",
            "Record the time from start to exit against the 15 s budget (no warm VM, so every start "
                + "is cold)",
            RunKit.end,
        ],
        downloads: "the first run builds the base and project images (about 600 MB)",
        vmBoots: "3 (base build, warm-up, run) plus the project image build")

    func runHosted(_ host: HostContext) async throws {
        let session = try await HostSession.open(
            host: host, agent: .signedOut, warmUp: ["--version"])
        defer { session.closeNow() }
        let checks = Checks(log: host.log)
        let real = try Data(contentsOf: host.repo.agents.appendingPathComponent("claude-code.json"))
        let object = try JSONSerialization.jsonObject(with: real) as? [String: Any]
        guard let version = (object?["install"] as? [String: Any])?["version"] as? String else {
            throw ScenarioFailure("claude-code.json has no install.version.")
        }
        let began = ContinuousClock.now
        let run = try session.spawn(
            ["run", "--wait-image", "--no-banner", "--", "--version"], mode: .pipes)
        let status = try await run.waitForExit(timeout: RunKit.exitLimit)
        let elapsed = ContinuousClock.now - began
        host.log.event("cold-start", ["seconds": .seconds(elapsed)])
        checks.expect(
            status.shellStatus == 0, "run-version", "exit status 0", measured: "\(status)")
        checks.expect(
            run.text.contains(version), "run-version", "output holds the pinned version \(version)",
            measured: "\"\(run.text.trimmingCharacters(in: .whitespacesAndNewlines))\"")
        checks.expect(
            elapsed <= RunKit.coldStartBudget, "run-version",
            "cold start within the 15 s budget",
            measured: String(format: "%.2f s", elapsed.secondsValue))
        try checks.finish()
    }
}

/// `run-shell`: commands, exit code 7, Ctrl-C into a `sleep`, and death by a signal.
struct RunShellScenario: HostScenario {
    let info = ScenarioInfo(
        name: "run-shell", task: 17, boots: true,
        summary: "A shell on a pty: commands, exit 7 passes through, Ctrl-C, signal gives 143",
        steps: RunKit.steps + [
            "Run 1: `sleep 30`, send Ctrl-C (0x03): the sleep ends with 130 and the shell stays; "
                + "then `exit 7` makes `aviary run` exit 7",
            "Run 2: the agent process ends by SIGTERM: `aviary run` exits 143 (128 plus 15)",
            RunKit.end,
        ],
        downloads: "none beyond the images", vmBoots: "2 runs after the setup")

    func runHosted(_ host: HostContext) async throws {
        let session = try await HostSession.open(host: host, agent: .bash, warmUp: ["-c", "true"])
        defer { session.closeNow() }
        let checks = Checks(log: host.log)

        let first = try session.spawn(
            ["run", "-i", "--wait-image", "--no-banner"], mode: .pty(rows: 24, columns: 80))
        var mark = try await RunKit.waitForShell(first)
        first.send("echo GO-$((1+1)); sleep 30\n")
        mark = try await first.wait(for: "GO-2", after: mark, timeout: .seconds(30))
        try await Task.sleep(for: .milliseconds(500))
        first.send([0x03])
        first.send("echo AFTER-$?\n")
        let after = try? await first.wait(for: "AFTER-130", after: mark, timeout: .seconds(30))
        checks.expect(
            after != nil, "run-shell", "Ctrl-C ends the sleep with status 130 and the shell stays",
            measured: first.text(after: mark).isEmpty
                ? "no output" : "\(first.text(after: mark).suffix(80))")
        first.send("exit 7\n")
        let seven = try await first.waitForExit(timeout: RunKit.exitLimit)
        checks.expect(
            seven.shellStatus == 7, "run-shell", "exit 7 passes through", measured: "\(seven)")

        let second = try session.spawn(
            ["run", "-i", "--wait-image", "--no-banner"], mode: .pty(rows: 24, columns: 80))
        _ = try await RunKit.waitForShell(second)
        // `exec` replaces the interactive shell, which would ignore SIGTERM, by one that does not.
        second.send("exec bash -c 'kill -TERM $$'\n")
        let killed = try await second.waitForExit(timeout: RunKit.exitLimit)
        checks.expect(
            killed.shellStatus == 143, "run-shell", "death by SIGTERM gives 143",
            measured: "\(killed) (status \(killed.shellStatus))")
        try checks.finish()
    }
}

/// `run-resize`: `stty size` before and after a resize of the pty.
struct RunResizeScenario: HostScenario {
    let info = ScenarioInfo(
        name: "run-resize", task: 17, boots: true,
        summary: "A resize of the pty reaches the guest: stty size before and after",
        steps: RunKit.steps + [
            "Open a pty of 24 rows and 80 columns; `stty size` prints 24 80",
            "Resize the pty to 40 rows and 120 columns; `stty size` prints 40 120",
            RunKit.end,
        ],
        downloads: "none beyond the images", vmBoots: "1 run after the setup")

    func runHosted(_ host: HostContext) async throws {
        let session = try await HostSession.open(host: host, agent: .bash, warmUp: ["-c", "true"])
        defer { session.closeNow() }
        let checks = Checks(log: host.log)
        let run = try session.spawn(
            ["run", "-i", "--wait-image", "--no-banner"], mode: .pty(rows: 24, columns: 80))
        var mark = try await RunKit.waitForShell(run)
        run.send("echo SIZE1 $(stty size)\n")
        let before = try? await run.wait(for: "SIZE1 24 80", after: mark, timeout: .seconds(30))
        checks.expect(
            before != nil, "run-resize", "stty size is 24 80 at the start",
            measured: "\(run.text(after: mark).suffix(60))")
        mark = before ?? mark
        run.resize(rows: 40, columns: 120)
        try await Task.sleep(for: .milliseconds(500))
        run.send("echo SIZE2 $(stty size)\n")
        let resized = try? await run.wait(for: "SIZE2 40 120", after: mark, timeout: .seconds(30))
        checks.expect(
            resized != nil, "run-resize", "stty size is 40 120 after the resize",
            measured: "\(run.text(after: mark).suffix(400))")
        run.send("exit\n")
        let status = try await run.waitForExit(timeout: RunKit.exitLimit)
        checks.expect(status.shellStatus == 0, "run-resize", "exit status 0", measured: "\(status)")
        try checks.finish()
    }
}

/// `run-pipe`: pipe mode keeps the bytes, keeps stderr apart and adds no carriage return.
struct RunPipeScenario: HostScenario {
    let info = ScenarioInfo(
        name: "run-pipe", task: 17, boots: true,
        summary: "Pipe mode: a JSON line comes back byte for byte, stderr apart, no CR",
        steps: RunKit.steps + [
            "Run `cat` with standard input and output on pipes; send one JSON line with a non-ASCII "
                + "character, end the input",
            "Standard output equals the line byte for byte; standard error holds the agent's "
                + "error line and standard output does not; no 0x0D byte anywhere on standard output",
            RunKit.end,
        ],
        downloads: "none beyond the images", vmBoots: "1 run after the setup")

    func runHosted(_ host: HostContext) async throws {
        let session = try await HostSession.open(host: host, agent: .bash, warmUp: ["-c", "true"])
        defer { session.closeNow() }
        let checks = Checks(log: host.log)
        let line = "{\"a\":1,\"s\":\"x y\",\"u\":\"caf\u{e9}\",\"n\":[1,2,3]}\n"
        let run = try session.spawn(
            ["run", "--wait-image", "--no-banner", "--", "-c", "cat; echo ERRLINE-PIPE >&2"],
            mode: .pipes)
        run.send(line)
        run.closeInput()
        let status = try await run.waitForExit(timeout: RunKit.exitLimit)
        checks.expect(status.shellStatus == 0, "run-pipe", "exit status 0", measured: "\(status)")
        checks.expect(
            run.bytes == Array(line.utf8), "run-pipe", "standard output is the line byte for byte",
            measured: "\(run.bytes.count) bytes, expected \(line.utf8.count)")
        checks.expect(
            !run.bytes.contains(0x0D), "run-pipe", "no carriage return on standard output",
            measured: "\(run.bytes.filter { $0 == 0x0D }.count) CR bytes")
        checks.expect(
            run.errorText.contains("ERRLINE-PIPE") && !run.text.contains("ERRLINE-PIPE"),
            "run-pipe", "standard error stays apart",
            measured: "stderr \"\(run.errorText.suffix(80))\"")
        try checks.finish()
    }
}

/// `run-filter`: the terminal filter drops OSC 52 on a pty and a pipe is not filtered.
struct RunFilterScenario: HostScenario {
    let info = ScenarioInfo(
        name: "run-filter", task: 17, boots: true,
        summary: "The agent prints OSC 52: none of it reaches the pty",
        steps: RunKit.steps + [
            "Control run on pipes: the agent prints OSC 52 (a copy and a read request) and the "
                + "bytes arrive, so the agent really printed them",
            "Run on a pty: the same output, and no ESC ] 52 and no payload reaches the pty",
            RunKit.end,
        ],
        downloads: "none beyond the images", vmBoots: "2 runs after the setup")

    func runHosted(_ host: HostContext) async throws {
        let session = try await HostSession.open(host: host, agent: .bash, warmUp: ["-c", "true"])
        defer { session.closeNow() }
        let checks = Checks(log: host.log)
        let script =
            "printf '\\033]52;c;SGVsbG8=\\a'; printf '\\033]52;c;?\\a'; echo FILTER-DONE-$((1+1))"
        let osc: [UInt8] = [0x1B, 0x5D, 0x35, 0x32]

        let control = try session.spawn(
            ["run", "--wait-image", "--no-banner", "--", "-c", script], mode: .pipes)
        _ = try await control.waitForExit(timeout: RunKit.exitLimit)
        checks.expect(
            DrivenProgram.find(osc, in: control.bytes, from: 0) != nil, "S-7",
            "control: a pipe is not filtered, so the OSC 52 bytes arrive",
            measured: "\(control.bytes.count) bytes")

        let pty = try session.spawn(
            ["run", "-i", "--wait-image", "--no-banner", "--", "-c", script],
            mode: .pty(rows: 24, columns: 80))
        let status = try await pty.waitForExit(timeout: RunKit.exitLimit)
        checks.expect(
            pty.text.contains("FILTER-DONE-2"), "S-7", "the agent's other output arrives",
            measured: "\(status), \(pty.bytes.count) bytes")
        checks.expect(
            DrivenProgram.find(osc, in: pty.bytes, from: 0) == nil && !pty.text.contains("SGVsbG8"),
            "S-7", "no OSC 52 and no payload reaches the pty",
            measured: DrivenProgram.tail(pty.bytes))
        try checks.finish()
    }
}
