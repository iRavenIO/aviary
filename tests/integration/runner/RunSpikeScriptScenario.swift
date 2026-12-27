import Foundation

// `spike-script`: runs one script file in a run's VM and brings its result files back. It serves
// experiments and the recording of fixtures. It is in no gate.
//
//   AVIARY_SPIKE_SCRIPT=<file> AVIARY_SPIKE_OUT=<folder> make test-integration SCENARIO=spike-script
//
// The script runs as the agent's user in Open network mode with root allowed for the session.
// Every file it leaves in /tmp/spike-out comes back into the output folder.

struct SpikeScriptScenario: HostScenario {
    static let limit: Duration = .seconds(40 * 60)

    let info = ScenarioInfo(
        name: "spike-script", task: 0, boots: true,
        summary: "Run the script of AVIARY_SPIKE_SCRIPT in a run's VM and copy /tmp/spike-out back",
        steps: RunKit.steps + [
            "Start a run with a bash agent in Open network mode; answer the root request session",
            "Run the script in the guest", "Copy the files of /tmp/spike-out to AVIARY_SPIKE_OUT",
            RunKit.end,
        ],
        downloads: "what the script fetches, in the VM, through the gateway",
        vmBoots: "1 run after the setup")

    private static let open = """

        run:
          network:
            mode: open
        """

    func runHosted(_ host: HostContext) async throws {
        guard let path = host.environment["AVIARY_SPIKE_SCRIPT"],
            let target = host.environment["AVIARY_SPIKE_OUT"]
        else { throw SpikeScriptError.missingSetting }
        let script = try Data(contentsOf: URL(fileURLWithPath: path))
        let session = try await HostSession.open(host: host, agent: .bash, warmUp: ["-c", "true"])
        defer { session.closeNow() }
        let checks = Checks(log: host.log)
        let file = try WaveCKit.projectFile(session)
        let plain = try String(contentsOf: file, encoding: .utf8)
        try Data((plain + Self.open).utf8).write(to: file)
        defer { try? Data(plain.utf8).write(to: file) }
        try script.write(to: session.layout.projectRoot.appendingPathComponent("spike.sh"))

        let loop = "while IFS= read -r cmd; do eval \"$cmd\"; done"
        let run = try session.spawn(
            ["run", "--wait-image", "--no-banner", "--", "-c", loop], mode: .pipes)
        let guest = RootKit.Guest(session: session, run: run)
        run.send(
            "sr() { n=$1; shift; rm -f /tmp/sr$n.rc /tmp/sr$n.out; "
                + "( sudo \"$@\" </dev/null >/tmp/sr$n.out 2>&1; echo $? >/tmp/sr$n.rc ) & }\n")
        run.send(
            "srwait() { n=0; while [ ! -s /tmp/sr$1.rc ] && [ $n -lt 1500 ]; do sleep 0.1; "
                + "n=$((n+1)); done; echo \"SR-$1:$(cat /tmp/sr$1.rc 2>/dev/null)/"
                + "$(tr '\\n' ' ' </tmp/sr$1.out 2>/dev/null)\"; }\n")
        _ = try await guest.ask("echo SETUP:ok", key: "SETUP")
        guest.start(1, "true")
        let request = try await RootKit.expectRequest(guest, checks, containing: "true")
        try await guest.answer(request, "session")
        _ = try await guest.finish(1)

        let mark = run.bytes.count
        run.send(
            "mkdir -p /tmp/spike-out; bash ./spike.sh </dev/null >/tmp/spike-out/log.txt 2>&1; "
                + "echo SPIKE-EXIT:$?\n")
        let began = ContinuousClock.now
        while ContinuousClock.now - began < .seconds(30 * 60), run.exited == nil,
            !run.text(after: mark).contains("SPIKE-EXIT:")
        {
            if let more = try await guest.open().first {
                try await guest.answer(more, "session")
            }
            try await Task.sleep(for: .seconds(1))
        }
        let ended = run.text(after: mark).contains("SPIKE-EXIT:")
        checks.expect(ended, "spike", "the script ran to its end", measured: "\(ended)")

        let packed = run.bytes.count
        run.send(
            "echo SPIKE-TAR-BEGIN; tar -C /tmp/spike-out -czf - . | base64 -w 120; "
                + "echo SPIKE-TAR-END\n")
        while run.exited == nil, !run.text(after: packed).contains("SPIKE-TAR-END") {
            try await Task.sleep(for: .milliseconds(200))
        }
        let lines = run.text(after: packed).split(whereSeparator: \.isNewline).map(String.init)
        guard let first = lines.firstIndex(of: "SPIKE-TAR-BEGIN"),
            let last = lines.firstIndex(of: "SPIKE-TAR-END"), first < last,
            let archive = Data(base64Encoded: lines[(first + 1)..<last].joined())
        else { throw SpikeScriptError.noArchive }
        let folder = URL(fileURLWithPath: target, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let tar = folder.appendingPathComponent("out.tar.gz")
        try archive.write(to: tar)
        _ = try runCommand("/usr/bin/tar", ["-xzf", tar.path, "-C", folder.path])
        print("  spike: \(archive.count) bytes back in \(folder.path)")

        run.closeInput()
        _ = try await run.waitForExit(timeout: RunKit.exitLimit)
        try checks.finish()
    }
}

enum SpikeScriptError: Error {
    case missingSetting
    case noArchive
}
