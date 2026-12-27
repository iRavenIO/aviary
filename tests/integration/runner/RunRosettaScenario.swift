import Foundation
import Virtualization

/// `run-rosetta`: `image.rosetta` in the project's file reaches the VM of a real run,
/// started by `aviary run` through the daemon. The scenario `rosetta` starts its VMs itself, so it
/// passes whether a run reads the key or not.
struct RunRosettaScenario: HostScenario {
    let info = ScenarioInfo(
        name: "run-rosetta", task: 0, boots: true,
        summary: "image.rosetta in a real run: an x86-64 program and an x86-64 container run "
            + "only with the key; the agent cannot change the registration",
        steps: RunKit.steps + [
            "Check that Rosetta is installed on this Mac (Aviary never installs it)",
            "Build the x86-64 test program and put it in the project",
            "Run with image.rosetta: true: the program prints linux/amd64; podman builds an image "
                + "from scratch that holds only the program and runs it as linux/amd64: x86_64",
            "As the agent: write to the registration, to the register file and to the share; "
                + "each is refused and the program still runs",
            "aviary settings of the run shows image.rosetta true",
            "Run without the key: no share, no registration, the program and the container fail",
            RunKit.end,
        ],
        downloads: "none", vmBoots: "1 image build and 2 runs after the setup")

    private static let hello = "aviary-it-x86-hello linux/amd64"
    private static let program = "x86-hello"
    private static let binfmt = "/proc/sys/fs/binfmt_misc"
    /// The build of the project's image and the start of the run.
    private static let readyLimit = Duration.seconds(20 * 60)
    private static let containerLimit = Duration.seconds(120)

    func runHosted(_ host: HostContext) async throws {
        try require(
            VZLinuxRosettaDirectoryShare.availability == .installed,
            "Rosetta is not installed on this Mac; install it with softwareupdate "
                + "--install-rosetta (Aviary does not install it).")
        let session = try await HostSession.open(host: host, agent: .bash, warmUp: ["-c", "true"])
        defer { session.closeNow() }
        let checks = Checks(log: host.log)
        let built = try Harness.buildX86Hello(
            repo: host.repo, into: host.roots.work, log: host.log)
        let copy = session.layout.projectRoot.appendingPathComponent(Self.program)
        try FileManager.default.copyItem(at: built, to: copy)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: copy.path)

        let file = try WaveCKit.projectFile(session)
        let plain = try String(contentsOf: file, encoding: .utf8)
        try Data((plain + "\nimage:\n  rosetta: true\n").utf8).write(to: file)
        // Every scenario has the same project id, so the cache may list an older image of it whose
        // files were deleted by hand. This build does not take such a one.
        let image = try await WaveCKit.run(
            session, ["image", "build"], timeout: Self.readyLimit)
        try require(
            image.status == 0, "aviary image build ended with \(image.status): \(image.err)")
        try await withKey(session, checks)
        try Data(plain.utf8).write(to: file)
        try await withoutKey(session, checks)
        try checks.finish()
    }

    /// Starts a run whose agent is a shell, and waits until it answers.
    private func start(_ session: HostSession) async throws -> (
        shell: ContainersScenario.Shell, id: String
    ) {
        let before = Set(try await session.activeRunIDs())
        let run = try session.spawn(
            [
                "run", "--wait-image", "--no-banner", "--", "-c",
                "while IFS= read -r cmd; do eval \"$cmd\"; done",
            ], mode: .pipes)
        let shell = ContainersScenario.Shell(run: run)
        do {
            _ = try await shell.step("ready", "id -un; uname -rm", timeout: Self.readyLimit)
        } catch {
            throw ScenarioFailure("The run did not start: \(error) \(run.errorText.suffix(800))")
        }
        return (shell, try await ContainersScenario.newRun(session, besides: before))
    }

    /// Builds a container image from the program alone. Nothing in it runs, so this works with
    /// and without Rosetta.
    private func buildContainer(_ shell: ContainersScenario.Shell, _ checks: Checks, _ id: String)
        async throws
    {
        let made = try await shell.step(
            "container-build",
            "mkdir -p /tmp/t7 && cp \(Self.program) /tmp/t7/uname && "
                + "printf 'FROM scratch\\nCOPY uname /bin/uname\\n' > /tmp/t7/Containerfile && "
                + "podman build --platform linux/amd64 -t localhost/t7 /tmp/t7",
            timeout: Self.containerLimit)
        checks.expect(
            made.rc == "0", id, "podman builds the amd64 image from scratch",
            measured: "\(made.rc): \(made.out.suffix(300))")
    }

    private static let runContainer =
        "podman run --rm --pull=never --platform linux/amd64 localhost/t7 uname -m"

    private func settings(_ session: HostSession, _ run: String) async throws -> String {
        let end = try await WaveCKit.run(session, ["settings", run])
        return end.out.split(whereSeparator: \.isNewline).map(String.init)
            .first { $0.contains("image.rosetta") } ?? "exit \(end.status), no row"
    }

    private func withKey(_ session: HostSession, _ checks: Checks) async throws {
        let (shell, id) = try await start(session)
        let ran = try await shell.step("on-program", "./\(Self.program)")
        checks.expect(
            ran.rc == "0" && ran.out == Self.hello, "on",
            "the x86-64 program runs in a run with image.rosetta: true",
            measured: "\(ran.rc): \(ran.out)")
        try await buildContainer(shell, checks, "on")
        let machine = try await shell.step(
            "on-container", Self.runContainer, timeout: Self.containerLimit)
        checks.expect(
            machine.rc == "0" && machine.out.hasSuffix("x86_64"), "on",
            "uname -m in an amd64 container prints x86_64",
            measured: "\(machine.rc): \(machine.out)")

        let share = try await shell.step(
            "on-share", "grep ' /media/rosetta ' /proc/mounts; ls -lA /media/rosetta")
        checks.expect(
            share.out.contains("rosetta /media/rosetta virtiofs ro,"), "security",
            "the share is mounted read only", measured: share.out)
        let row = try await settings(session, id)
        checks.expect(
            row.contains("true") && row.contains("Project"), "settings",
            "aviary settings shows image.rosetta true, from the project", measured: row)

        // The agent's user, in the VM and as root of its own user namespace.
        let writes = [
            ("the registration", "echo -1 > \(Self.binfmt)/rosetta"),
            (
                "the registration, as root of a user namespace",
                "podman unshare sh -c 'echo -1 > \(Self.binfmt)/rosetta'"
            ),
            ("the register file", "echo ':t7:E::t7::/bin/sh:' > \(Self.binfmt)/register"),
            ("the share", "touch /media/rosetta/t7"),
            ("the translator", "echo x >> /media/rosetta/rosetta"),
            ("the mount", "umount /media/rosetta"),
        ]
        for (index, write) in writes.enumerated() {
            // In a shell of its own: a failed redirection must not end the agent's shell.
            let step = try await shell.step("on-write-\(index)", "( \(write.1) )")
            checks.expect(
                step.rc != "0", "security", "the agent cannot change \(write.0)",
                measured: "\(step.rc): \(step.out)")
        }
        let after = try await shell.step(
            "on-after", "cat \(Self.binfmt)/rosetta; ls \(Self.binfmt); ./\(Self.program)")
        checks.expect(
            after.out.contains("enabled") && !after.out.contains("t7")
                && after.out.hasSuffix(Self.hello), "security",
            "after those tries the registration is as it was", measured: after.out)
        let stopped = try await WaveCKit.run(session, ["stop", id])
        checks.expect(
            stopped.status == 0, "on", "the run stops", measured: "\(stopped.status)")
    }

    private func withoutKey(_ session: HostSession, _ checks: Checks) async throws {
        let (shell, id) = try await start(session)
        let share = try await shell.step(
            "off-share", "grep -c rosetta /proc/mounts; ls \(Self.binfmt)/rosetta")
        checks.expect(
            share.rc != "0" && share.out.hasPrefix("0"), "off",
            "a run without the key has no Rosetta share and no registration",
            measured: "\(share.rc): \(share.out)")
        let ran = try await shell.step("off-program", "./\(Self.program)")
        checks.expect(
            ran.rc != "0" && !ran.out.contains(Self.hello), "off",
            "the same program does not run without the key", measured: "\(ran.rc): \(ran.out)")
        try await buildContainer(shell, checks, "off")
        let machine = try await shell.step(
            "off-container", Self.runContainer, timeout: Self.containerLimit)
        checks.expect(
            machine.rc != "0" && !machine.out.contains("x86_64"), "off",
            "the same container does not run without the key",
            measured: "\(machine.rc): \(machine.out)")
        let row = try await settings(session, id)
        checks.expect(
            row.contains("false"), "settings", "aviary settings shows image.rosetta false",
            measured: row)
        let stopped = try await WaveCKit.run(session, ["stop", id])
        checks.expect(
            stopped.status == 0, "off", "the run stops", measured: "\(stopped.status)")
    }
}
