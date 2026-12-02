import Foundation

// M2b plan task 18: image-xpc and run-state. Each drives the built `aviary` against the built
// `aviaryd` and boots VMs, so each refuses to start unless AVIARY_ALLOW_VM=1 is set.

/// What the two scenarios share.
enum WaveCKit {
    /// The one Project file the first run wrote under the scenario's configuration root.
    static func projectFile(_ session: HostSession) throws -> URL {
        let folder = session.layout.configRoot.appendingPathComponent("projects", isDirectory: true)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        let files = names.map { folder.appendingPathComponent("\($0)/config.yaml") }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
        guard files.count == 1, let file = files.first else {
            throw ScenarioFailure("Expected one Project file under \(folder.path), found \(names).")
        }
        return file
    }

    /// Runs `aviary <arguments>` on pipes to its end.
    static func run(
        _ session: HostSession, _ arguments: [String], timeout: Duration = .seconds(120)
    ) async throws -> (status: Int32, out: String, err: String) {
        let program = try session.spawn(arguments, mode: .pipes)
        let exit = try await program.waitForExit(timeout: timeout)
        return (exit.shellStatus, program.text, program.errorText)
    }

    /// Every file named `name` below `folder`. Nothing is followed.
    static func files(named name: String, below folder: URL) -> [URL] {
        let paths = (try? FileManager.default.subpathsOfDirectory(atPath: folder.path)) ?? []
        return paths.filter { ($0 as NSString).lastPathComponent == name }
            .map { folder.appendingPathComponent($0) }
    }
}

/// `image-xpc`: the four `aviary image` commands through the daemon (ruling T14).
struct ImageXPCScenario: HostScenario {
    let info = ScenarioInfo(
        name: "image-xpc", task: 18, boots: true,
        summary: "aviary image build, status, list, logs and a cancel, all while serve runs",
        steps: RunKit.steps + [
            "`aviary image build` for a project with no image section builds nothing and exits 0",
            "Give the project an image section with one step: status says the image is not "
                + "ready; `aviary image build` follows the log and exits 0; status says Ready, "
                + "version 1; list names the project; logs shows the step",
            "A run of the project sees the file the step wrote",
            "Change the step to a long sleep; `aviary image build`, then an interrupt: exit 130; "
                + "status names no build in progress; the daemon still answers",
            RunKit.end,
        ],
        downloads: "none beyond the images", vmBoots: "2 builds and 1 run after the setup")

    private static func section(step: String, run: String) -> String {
        """
        image:
          steps:
            - name: \(step)
              timeout: 15m
              run: |
                \(run)

        """
    }

    func runHosted(_ host: HostContext) async throws {
        let session = try await HostSession.open(host: host, agent: .bash, warmUp: ["-c", "true"])
        defer { session.closeNow() }
        let checks = Checks(log: host.log)
        let file = try WaveCKit.projectFile(session)
        let plain = try String(contentsOf: file, encoding: .utf8)

        let nothing = try await WaveCKit.run(session, ["image", "build"])
        checks.expect(
            nothing.status == 0 && (nothing.out + nothing.err).contains("Nothing was built"),
            "image-xpc", "with no image section, image build builds nothing and exits 0",
            measured: "\(nothing.status), \(nothing.err.suffix(200))")

        try Data(
            (plain + Self.section(step: "xpc-mark", run: "echo XPC-ONE > /etc/aviary-xpc-mark"))
                .utf8
        ).write(to: file)
        let before = try await WaveCKit.run(session, ["image", "status"])
        checks.expect(
            before.status == 0 && before.out.contains("Status: ")
                && !before.out.contains("Status: Ready"), "image-xpc",
            "before the build, status does not say Ready",
            measured: "\(before.status), \(before.out.prefix(200)) \(before.err.suffix(200))")

        let build = try await WaveCKit.run(session, ["image", "build"], timeout: .seconds(1800))
        checks.expect(
            build.status == 0 && build.out.contains("xpc-mark"), "image-xpc",
            "image build follows the log and exits 0",
            measured: "\(build.status), \(build.out.suffix(300)) \(build.err.suffix(300))")
        let after = try await WaveCKit.run(session, ["image", "status"])
        checks.expect(
            after.status == 0 && after.out.contains("Status: Ready")
                && after.out.contains("Version: "), "image-xpc",
            // The data root is shared between scenario runs, so the number may be above 1.
            "after the build, status says Ready and names a version",
            measured: "\(after.status), \(after.out.prefix(300))")
        let project = file.deletingLastPathComponent().lastPathComponent
        let list = try await WaveCKit.run(session, ["image", "list"])
        checks.expect(
            list.status == 0 && list.out.contains("Base images") && list.out.contains(project),
            "image-xpc", "image list shows the base images and the project's line",
            measured: "\(list.status), \(list.out.suffix(400))")
        let logs = try await WaveCKit.run(session, ["image", "logs"])
        checks.expect(
            logs.status == 0 && logs.out.contains("xpc-mark"), "image-xpc",
            "image logs shows the latest build's log",
            measured: "\(logs.status), \(logs.out.count) bytes, \(logs.err.suffix(200))")
        let again = try await WaveCKit.run(session, ["image", "build"])
        checks.expect(
            again.status == 0 && (again.out + again.err).contains("Nothing was built"),
            "image-xpc", "a second image build of the same key builds nothing and exits 0",
            measured: "\(again.status), \(again.err.suffix(200))")

        let run = try await WaveCKit.run(
            session,
            ["run", "--wait-image", "--no-banner", "--", "-c", "cat /etc/aviary-xpc-mark"],
            timeout: .seconds(600))
        checks.expect(
            run.status == 0 && run.out.contains("XPC-ONE"), "image-xpc",
            "a run uses the image the client asked for",
            measured: "\(run.status), \(run.out.suffix(120)) \(run.err.suffix(200))")

        try Data(
            (plain + Self.section(step: "xpc-slow", run: "echo SLOW-STEP-BEGAN; sleep 900")).utf8
        ).write(to: file)
        let slow = try session.spawn(["image", "build"], mode: .pipes)
        let began = try? await slow.wait(for: "SLOW-STEP-BEGAN", timeout: .seconds(600))
        checks.expect(
            began != nil, "image-xpc", "the slow build reaches its step",
            measured: DrivenProgram.tail(slow.bytes))
        slow.signal(SIGINT)
        let stopped = try await slow.waitForExit(timeout: .seconds(60))
        checks.expect(
            stopped.shellStatus == 130, "image-xpc", "an interrupt of image build exits 130",
            measured: "\(stopped), \(slow.errorText.suffix(200))")
        // The cancel waits up to 5 seconds for the build to end; give the VM time to stop.
        var idle = try await WaveCKit.run(session, ["image", "status"])
        for _ in 0..<30 where idle.out.contains("Build: ") {
            try await Task.sleep(for: .seconds(2))
            idle = try await WaveCKit.run(session, ["image", "status"])
        }
        checks.expect(
            idle.status == 0 && !idle.out.contains("Build: "), "image-xpc",
            "after the cancel no build is in progress",
            measured: "\(idle.status), \(idle.out.prefix(300))")
        let ids = try await session.activeRunIDs()
        checks.expect(
            ids.isEmpty, "image-xpc", "the daemon answers and holds no run", measured: "\(ids)")
        try checks.finish()
    }
}

/// `run-state`: saved agent state between the runs of one project (ruling T15).
struct RunStateScenario: HostScenario {
    let info = ScenarioInfo(
        name: "run-state", task: 18, boots: true,
        summary: "saved agent state: a file comes back, a link does not, --no-saved-state",
        steps: RunKit.steps + [
            "A run writes a file and a link below a `persist` folder and a file beside it; "
                + "state.bin appears under the data root with mode 0600",
            "The next run says the state was restored and finds the file, not the link and not "
                + "the file beside the folder",
            "A run with --no-saved-state finds nothing, writes a file, and leaves state.bin as "
                + "it was",
            "A last run finds the first file and not the one written without saved state",
            RunKit.end,
        ],
        downloads: "none beyond the images", vmBoots: "4 runs after the setup")

    private func bash(_ session: HostSession, _ script: String, flags: [String] = []) async throws
        -> (status: Int32, out: String, err: String)
    {
        try await WaveCKit.run(
            session, ["run", "--wait-image"] + flags + ["--", "-c", script],
            timeout: .seconds(600))
    }

    func runHosted(_ host: HostContext) async throws {
        let session = try await HostSession.open(host: host, agent: .bash, warmUp: ["-c", "true"])
        defer { session.closeNow() }
        let checks = Checks(log: host.log)
        let note = "~/.claude/projects/p/note.txt"

        let first = try await bash(
            session,
            "mkdir -p ~/.claude/projects/p && echo KEEP-7 > \(note) && chmod 640 \(note) "
                + "&& ln -s /etc/passwd ~/.claude/projects/p/link "
                + "&& echo BESIDE > ~/.claude/beside.txt && echo WROTE-1",
            flags: ["--no-banner"])
        checks.expect(
            first.status == 0 && first.out.contains("WROTE-1"), "run-state",
            "the first run writes below a persist folder",
            measured: "\(first.status), \(first.out.suffix(120)) \(first.err.suffix(300))")
        let stored = WaveCKit.files(named: "state.bin", below: session.layout.dataRoot)
        guard stored.count == 1, let state = stored.first else {
            throw ScenarioFailure(
                "Expected one state.bin under the data root, found \(stored.map(\.path)). "
                    + "The run said: \(first.err.suffix(400))")
        }
        var info = stat()
        _ = lstat(state.path, &info)
        checks.expect(
            info.st_mode & S_IFMT == S_IFREG && info.st_mode & 0o777 == 0o600
                && state.path.contains("/agent-state/claude-code/"), "run-state",
            "state.bin is a regular file of mode 0600 under agent-state/claude-code",
            measured: "\(String(info.st_mode, radix: 8)) \(state.path)")
        let saved = try Data(contentsOf: state)
        checks.expect(
            saved.range(of: Data("KEEP-7".utf8)) != nil
                && saved.range(of: Data("BESIDE".utf8)) == nil, "run-state",
            "state.bin holds the file below the persist folder and not the one beside it",
            measured: "\(saved.count) bytes")

        let look =
            "cat \(note); stat -c MODE-%a \(note); "
            + "if [ -L ~/.claude/projects/p/link ]; then echo LINK-THERE; else echo LINK-GONE; fi; "
            + "if [ -e ~/.claude/beside.txt ]; then echo BESIDE-THERE; else echo BESIDE-GONE; fi"
        let second = try await bash(session, look)
        checks.expect(
            second.status == 0 && second.out.contains("KEEP-7") && second.out.contains("LINK-GONE")
                && second.out.contains("BESIDE-GONE"), "run-state",
            "the next run finds the file, not the link and not the file beside the folder",
            measured: "\(second.status), \(second.out.suffix(200)) \(second.err.suffix(300))")
        checks.expect(
            second.out.contains("MODE-640"), "run-state", "the file comes back with its mode",
            measured: "\(second.out.suffix(120))")
        checks.expect(
            second.err.contains("Saved agent state restored"), "run-state",
            "the banner says the saved state was restored", measured: "\(second.err.suffix(400))")

        let kept = try Data(contentsOf: state)
        var keptInfo = stat()
        _ = lstat(state.path, &keptInfo)
        let third = try await bash(
            session,
            "if [ -e \(note) ]; then echo NOTE-THERE; else echo NOTE-GONE; fi; "
                + "mkdir -p ~/.claude/projects/q && echo NEW > ~/.claude/projects/q/new.txt",
            flags: ["--no-saved-state"])
        var afterInfo = stat()
        _ = lstat(state.path, &afterInfo)
        checks.expect(
            third.status == 0 && third.out.contains("NOTE-GONE")
                && !third.err.contains("Saved agent state restored"), "run-state",
            "a run with --no-saved-state restores nothing",
            measured: "\(third.status), \(third.out.suffix(120)) \(third.err.suffix(300))")
        checks.expect(
            (try? Data(contentsOf: state)) == kept && afterInfo.st_ino == keptInfo.st_ino
                && afterInfo.st_mtimespec.tv_sec == keptInfo.st_mtimespec.tv_sec, "run-state",
            "a run with --no-saved-state leaves state.bin as it was",
            measured: "inode \(keptInfo.st_ino) then \(afterInfo.st_ino)")

        let fourth = try await bash(
            session,
            "cat \(note); if [ -e ~/.claude/projects/q/new.txt ]; then echo NEW-THERE; "
                + "else echo NEW-GONE; fi",
            flags: ["--no-banner"])
        checks.expect(
            fourth.status == 0 && fourth.out.contains("KEEP-7") && fourth.out.contains("NEW-GONE"),
            "run-state", "the last run finds the first file and not the unsaved one",
            measured: "\(fourth.status), \(fourth.out.suffix(160)) \(fourth.err.suffix(300))")
        let leftovers = WaveCKit.files(named: "state.bad", below: session.layout.dataRoot)
        checks.expect(
            leftovers.isEmpty, "run-state", "no saved state was set aside as bad",
            measured: "\(leftovers.map(\.path))")
        try checks.finish()
    }
}
