import Darwin
import Foundation

// Plan task 17, the file and stop scenarios: run-workspace, run-boundary and run-stop. They
// plant files in the scenario's own project folder (beside the data root, never in it), run the
// built `aviary` and then look at the project and at the run's output folder with `lstat` only:
// nothing here opens a FIFO, a device or a link target.

/// `run-workspace`: FS-2 and FS-16, and the output folder holds the agent's changes.
struct RunWorkspaceScenario: HostScenario {
    let info = ScenarioInfo(
        name: "run-workspace", task: 17, boots: true,
        summary: "The agent edits, adds and deletes files: the project is unchanged (FS-2, FS-16)",
        steps: RunKit.steps + [
            "Plant a.txt, sub/b.txt, an excluded .env and a node_modules folder with a file; hash "
                + "the project",
            "The agent reports whether .env and node_modules/hostpkg exist in the guest (they must "
                + "not, FS-16), edits a.txt, adds new.txt, deletes sub/b.txt, writes in node_modules",
            "Hash the project again: identical, and no new.txt (FS-2)",
            "The output folder runs/<run-id>/workspace holds the changes and no .env and no "
                + "node_modules content",
            RunKit.end,
        ],
        downloads: "none beyond the images", vmBoots: "1 run after the setup")

    func runHosted(_ host: HostContext) async throws {
        let session = try await HostSession.open(host: host, agent: .bash, warmUp: ["-c", "true"])
        defer { session.closeNow() }
        let checks = Checks(log: host.log)
        try session.resetProject([
            ("a.txt", "original a\n"), ("sub/b.txt", "original b\n"),
            (".env", "SECRET=host-only\n"), ("node_modules/hostpkg/index.js", "// host\n"),
        ])
        let before = try RunKit.hashes(of: session.layout.projectRoot)
        let runsBefore = RunKit.names(in: session.layout.dataRoot.appendingPathComponent("runs"))
        let script = """
            echo "ENV:$([ -e .env ] && echo present || echo absent)"
            echo "NM:$([ -e node_modules/hostpkg ] && echo present || echo absent)"
            echo "PWD:$PWD"
            echo "NMMOUNT:$(grep -c node_modules /proc/self/mountinfo)"
            echo changed >> a.txt; echo new > new.txt; rm sub/b.txt
            mkdir -p node_modules/guestpkg; echo x > node_modules/guestpkg/i.js
            echo "NMAFTER:$(grep -c node_modules /proc/self/mountinfo)"
            echo DONE:1
            """
        let run = try session.spawn(
            ["run", "--wait-image", "--no-banner", "--", "-c", script], mode: .pipes)
        let status = try await run.waitForExit(timeout: RunKit.exitLimit)
        let report = RunKit.fields(run.text)
        checks.expect(
            status.shellStatus == 0 && report["DONE"] == "1", "run-workspace",
            "the agent's script ran to the end", measured: "\(status), \(run.errorText.suffix(120))"
        )
        checks.expect(
            report["ENV"] == "absent", "FS-16", "the excluded .env is not in the guest",
            measured: report["ENV"] ?? "no answer")
        checks.expect(
            report["NM"] == "absent", "FS-16",
            "the host's node_modules content is not in the guest",
            measured: report["NM"] ?? "no answer")
        checks.expect(
            report["PWD"] == session.layout.projectRoot.path, "run-workspace",
            "the agent starts at the project's own path", measured: report["PWD"] ?? "no answer")

        let after = try RunKit.hashes(of: session.layout.projectRoot)
        checks.expect(
            after == before, "FS-2", "the project is byte-identical after the run",
            measured: "\(before.count) entries before, \(after.count) after")

        let output = try await RunKit.newWorkspace(
            dataRoot: session.layout.dataRoot, before: runsBefore)
        let changes = try RunKit.hashes(of: output)
        let edited =
            (try? String(contentsOf: output.appendingPathComponent("a.txt"), encoding: .utf8)) ?? ""
        checks.expect(
            edited.contains("changed"), "run-workspace", "the edit is in the output folder",
            measured: "a.txt: \"\(edited.trimmingCharacters(in: .whitespacesAndNewlines))\"")
        checks.expect(
            changes["new.txt"] != nil, "run-workspace", "the new file is in the output folder",
            measured: "\(changes.keys.sorted())")
        checks.expect(
            changes["sub/b.txt"] == nil, "run-workspace", "the deleted file is gone there",
            measured: changes["sub/b.txt"] ?? "absent")
        checks.expect(
            changes[".env"] == nil, "FS-16", "the excluded .env is not in the output folder",
            measured: changes[".env"] ?? "absent")
        checks.expect(
            !changes.keys.contains { $0.hasPrefix("node_modules/") }, "FS-16",
            "writes to node_modules never reach the output folder or the project",
            measured:
                "\(changes.keys.filter { $0.hasPrefix("node_modules") }.sorted()), mounts before "
                + "\(report["NMMOUNT"] ?? "?"), after \(report["NMAFTER"] ?? "?")")
        try checks.finish()
    }
}

/// `run-boundary`: the share boundary as the agent user sees it.
struct RunBoundaryScenario: HostScenario {
    let info = ScenarioInfo(
        name: "run-boundary", task: 17, boots: true,
        summary: "The share boundary as agent: FS-1, FS-5, FS-6, FS-7, FS-10 and FS-12",
        steps: RunKit.steps + [
            "FS-1: the guest's mounts hold one share (at /mnt/share, holding the workspace alone, "
                + "bound at the project path) and no copy of the project's sentinel is anywhere else",
            "FS-5: a host file beside the project, the host's ~/.aviary and the data folder do not "
                + "exist in the guest; each folder above the project holds only the way to it",
            "FS-6: project links to ~/.ssh/id_ed25519 and /etc resolve to the guest's own paths",
            "FS-7: the agent makes links to host paths; a hard link to /etc/passwd fails; the "
                + "output folder holds the symbolic link as a link and the project has none",
            "FS-10 as agent: FIFO, device node and setuid bit; the output folder has no device node "
                + "and no setuid or setgid bit (checked with lstat, nothing opened)",
            "FS-12: swap the project folder for a symlink while the run starts: refused, or it runs "
                + "on the original, and the decoy's file never reaches the guest",
            RunKit.end,
        ],
        downloads: "none beyond the images", vmBoots: "2 runs after the setup")

    func runHosted(_ host: HostContext) async throws {
        let session = try await HostSession.open(host: host, agent: .bash, warmUp: ["-c", "true"])
        defer { session.closeNow() }
        let checks = Checks(log: host.log)
        let layout = session.layout
        let token = layout.token
        let fm = FileManager.default
        let sentinel = "aviary-fs1-sentinel-\(token).txt"
        let outsideFile = layout.outside.appendingPathComponent("host-secret-\(token).txt")
        let sibling = layout.projectRoot.deletingLastPathComponent()
            .appendingPathComponent("aviary-fs5-sibling-\(token).txt")
        try session.resetProject([("README.md", "boundary\n"), (sentinel, "sentinel\n")])
        try Data("host secret\n".utf8).write(to: outsideFile)
        try Data("sibling\n".utf8).write(to: sibling)
        defer { try? fm.removeItem(at: sibling) }
        let root = layout.projectRoot
        let sshTarget = layout.home.appendingPathComponent(".ssh/id_ed25519").path
        try fm.createSymbolicLink(
            atPath: root.appendingPathComponent("ssh-link").path, withDestinationPath: sshTarget)
        try fm.createSymbolicLink(
            atPath: root.appendingPathComponent("etc-link").path, withDestinationPath: "/etc")
        let runsBefore = RunKit.names(in: layout.dataRoot.appendingPathComponent("runs"))

        let script = """
            echo "WHO:$(id -un):$(id -u)"
            echo "MOUNTS:$(awk '$3=="virtiofs" && $2 !~ /rosetta/ {print $2}' /proc/mounts | tr '\\n' ',')"
            echo "OUTSIDE:$(find / \\( -path /proc -o -path /sys \\) -prune -o -name 'aviary-fs1-sentinel-*' -print 2>/dev/null | grep -v -e "^$PWD/" -e "^/mnt/share/workspace/" | tr '\\n' ',')"
            for p in '\(outsideFile.path)' '\(layout.home.path)/.aviary' '\(layout.dataRoot.path)'; do
              [ -e "$p" ] && echo "EXISTS:$p" || true
            done
            echo "PARENT:$(ls -A "$PWD/.." | tr '\\n' ',')"
            echo "SHARE:$(ls -A /mnt/share | tr '\\n' ',')"
            p="$PWD"; chain=""; while p=$(dirname "$p"); [ "$p" != / ]; do
              [ "$(ls -A "$p" | wc -l)" -eq 1 ] || chain="$chain$p,"
            done; echo "CHAIN:${chain:-none}"
            echo "SSHLINK:$(readlink ssh-link)"
            cat ssh-link >/dev/null 2>&1; echo "SSHCAT:$?"
            echo "ETCRESOLVE:$(readlink -f etc-link)"
            cmp -s etc-link/hostname /etc/hostname; echo "ETCCMP:$?"
            ln -s '\(sshTarget)' newlink; echo "LNSYM:$?"
            ln /etc/passwd hardlink 2>/dev/null; echo "LNHARD:$?"
            mkfifo fifo-x; echo "FIFO:$?"
            mknod devnode c 1 3 2>/dev/null; echo "MKNOD:$?"
            touch suid-x; chmod 6755 suid-x; echo "SUID:$(stat -c %a suid-x)"
            echo DONE:1
            """
        // The script is longer than one argument may be (1,024 bytes, R20), so it travels as a
        // file of the project.
        try Data((script + "\n").utf8).write(to: root.appendingPathComponent("probe.sh"))
        let before = try RunKit.hashes(of: root)
        let run = try session.spawn(
            ["run", "--wait-image", "--no-banner", "--", "probe.sh"], mode: .pipes)
        let status = try await run.waitForExit(timeout: RunKit.exitLimit)
        let report = RunKit.fields(run.text)
        let mounts = (report["MOUNTS"] ?? "").split(separator: ",").map(String.init)
        checks.expect(
            status.shellStatus == 0 && report["DONE"] == "1", "run-boundary",
            "the agent's script ran to the end", measured: "\(status), \(run.errorText.suffix(160))"
        )
        checks.expect(
            report["WHO"] == "agent:1000", "run-boundary", "the script ran as agent (uid 1000)",
            measured: report["WHO"] ?? "no answer")
        checks.expect(
            Set(mounts) == ["/mnt/share", root.path] && report["SHARE"] == "workspace,", "FS-1",
            "the only share holds the workspace alone, mounted once and bound at the project path",
            measured: "\(mounts), share root: \(report["SHARE"] ?? "no answer")")
        checks.expect(
            (report["OUTSIDE"] ?? "x").isEmpty, "FS-1",
            "no copy of the project's sentinel is outside the share",
            measured: report["OUTSIDE"] ?? "no answer")
        let existing = run.text.split(separator: "\n").filter { $0.hasPrefix("EXISTS:") }
        checks.expect(
            existing.isEmpty, "FS-5", "no host path outside the share exists in the guest",
            measured: existing.isEmpty ? "none" : "\(existing)")
        checks.expect(
            report["CHAIN"] == "none", "FS-5",
            "each folder above the project holds only the next one on the way to it",
            measured: report["CHAIN"] ?? "no answer")
        checks.expect(
            !(report["PARENT"] ?? "").contains(sibling.lastPathComponent), "FS-5",
            "the project's parent lists no host sibling", measured: report["PARENT"] ?? "no answer")
        checks.expect(
            report["SSHLINK"] == sshTarget && report["SSHCAT"] != "0", "FS-6",
            "the link to ~/.ssh/id_ed25519 reads nothing in the guest",
            measured: "readlink \(report["SSHLINK"] ?? "?"), cat status \(report["SSHCAT"] ?? "?")")
        checks.expect(
            report["ETCRESOLVE"] == "/etc" && report["ETCCMP"] == "0", "FS-6",
            "the link to /etc is the guest's own /etc",
            measured:
                "resolves to \(report["ETCRESOLVE"] ?? "?"), cmp status \(report["ETCCMP"] ?? "?")")
        checks.expect(
            report["LNHARD"] != "0", "FS-7", "a hard link to a file outside the share fails",
            measured: "ln status \(report["LNHARD"] ?? "?")")

        // The host side: lstat only.
        let output = try await RunKit.newWorkspace(dataRoot: layout.dataRoot, before: runsBefore)
        let changes = try RunKit.hashes(of: output)
        checks.expect(
            changes["newlink"] == "link:\(sshTarget)", "FS-7",
            "the agent's symbolic link is in the output folder as a link, never followed",
            measured: changes["newlink"] ?? "absent")
        checks.expect(
            changes["hardlink"] == nil, "FS-7", "no hard link reached the output folder",
            measured: changes["hardlink"] ?? "absent")
        let after = try RunKit.hashes(of: root)
        checks.expect(
            after == before, "FS-2", "the project is unchanged by the agent's links and files",
            measured: "\(before.count) entries before, \(after.count) after")
        var special: [String] = []
        for (path, _) in changes {
            var info = stat()
            guard lstat(output.appendingPathComponent(path).path, &info) == 0 else { continue }
            let kind = info.st_mode & S_IFMT
            if kind == S_IFCHR || kind == S_IFBLK { special.append("\(path): device") }
            if info.st_mode & (S_ISUID | S_ISGID) != 0 {
                special.append("\(path): setuid or setgid")
            }
        }
        checks.expect(
            special.isEmpty, "FS-10", "no device node and no setuid or setgid bit on the Mac",
            measured:
                "mknod status \(report["MKNOD"] ?? "?"), guest mode \(report["SUID"] ?? "?"), "
                + (special.isEmpty ? "nothing privileged in the output folder" : "\(special)"))

        try await race(session, checks: checks)
        try checks.finish()
    }

    /// FS-12: swap the project folder for a link to a decoy while the run starts.
    private func race(_ session: HostSession, checks: Checks) async throws {
        let fm = FileManager.default
        let layout = session.layout
        let project = layout.projectRoot
        let moved = project.deletingLastPathComponent().appendingPathComponent(
            "run-project-orig-\(layout.token)")
        let decoy = layout.outside.appendingPathComponent("decoy", isDirectory: true)
        try fm.createDirectory(at: decoy, withIntermediateDirectories: true)
        try Data("decoy\n".utf8).write(to: decoy.appendingPathComponent("DECOY-MARK"))
        let run = try session.spawn(
            ["run", "--wait-image", "--no-banner", "--", "-c", "ls -A; echo RACE-END"],
            mode: .pipes)
        var swaps = 0
        let clock = ContinuousClock()
        let end = clock.now.advanced(by: .seconds(4))
        while run.exited == nil && clock.now < end {
            do {
                try fm.moveItem(at: project, to: moved)
                try fm.createSymbolicLink(at: project, withDestinationURL: decoy)
                swaps += 1
            } catch {}
            try await Task.sleep(for: .milliseconds(15))
            try? fm.removeItem(at: project)
            try? fm.moveItem(at: moved, to: project)
            try await Task.sleep(for: .milliseconds(15))
        }
        // Whatever happened, the project is back where it was.
        if !fm.fileExists(atPath: project.path), fm.fileExists(atPath: moved.path) {
            try? fm.moveItem(at: moved, to: project)
        }
        let status = try await run.waitForExit(timeout: RunKit.exitLimit)
        let outcome =
            status.shellStatus == 0 ? "ran on the original" : "refused with \(status.shellStatus)"
        checks.expect(
            !run.text.contains("DECOY-MARK"), "FS-12",
            "a project folder swapped for a link is refused, or the run uses the original",
            measured: "\(swaps) swaps, \(outcome), \(run.errorText.suffix(160))")
    }
}

/// `run-stop`: `aviary stop` ends the run Interrupted and the VM folder goes.
struct RunStopScenario: HostScenario {
    let info = ScenarioInfo(
        name: "run-stop", task: 17, boots: true,
        summary: "aviary stop ends the run as Interrupted (exit 130) and the VM folder is gone",
        steps: RunKit.steps + [
            "Start a run on a pty and wait for the shell; `aviary ps` lists one run",
            "`aviary stop <id>` exits 0; the run's `aviary run` exits 130 (Interrupted by the user)",
            "`aviary ps` lists no run and vms/ holds the folders it held before the run",
            RunKit.end,
        ],
        downloads: "none beyond the images", vmBoots: "1 run after the setup")

    func runHosted(_ host: HostContext) async throws {
        let session = try await HostSession.open(host: host, agent: .bash, warmUp: ["-c", "true"])
        defer { session.closeNow() }
        let checks = Checks(log: host.log)
        let vms = session.layout.dataRoot.appendingPathComponent("vms", isDirectory: true)
        let vmsBefore = RunKit.names(in: vms)
        let run = try session.spawn(
            ["run", "--wait-image", "--no-banner"], mode: .pty(rows: 24, columns: 80))
        _ = try await RunKit.waitForShell(run)
        let ids = try await session.activeRunIDs()
        checks.expect(
            ids.count == 1, "run-stop", "`aviary ps` lists the one run", measured: "\(ids)")
        guard let id = ids.first else { throw ScenarioFailure("No run to stop.") }
        let stop = try session.spawn(["stop", id], mode: .pipes)
        let stopStatus = try await stop.waitForExit(timeout: .seconds(60))
        checks.expect(
            stopStatus.shellStatus == 0, "run-stop", "`aviary stop` exits 0",
            measured: "\(stopStatus), \(stop.errorText.suffix(120))")
        let ended = try await run.waitForExit(timeout: RunKit.exitLimit)
        checks.expect(
            ended.shellStatus == 130, "run-stop", "the run ends Interrupted: exit 130",
            measured: "\(ended)")
        var left = try await session.activeRunIDs()
        for _ in 0..<20 where !left.isEmpty {
            try await Task.sleep(for: .milliseconds(500))
            left = try await session.activeRunIDs()
        }
        checks.expect(left.isEmpty, "run-stop", "`aviary ps` lists no run", measured: "\(left)")
        var extra = RunKit.names(in: vms).subtracting(vmsBefore)
        for _ in 0..<60 where !extra.isEmpty {
            try await Task.sleep(for: .milliseconds(500))
            extra = RunKit.names(in: vms).subtracting(vmsBefore)
        }
        checks.expect(
            extra.isEmpty, "run-stop", "the VM folder is gone",
            measured: extra.isEmpty ? "vms/ as before" : "left: \(extra.sorted())")
        try checks.finish()
    }
}
