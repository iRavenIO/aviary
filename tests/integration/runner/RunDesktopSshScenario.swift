import Darwin
import Foundation

// Scenario `d-desktop-ssh` (docs/plans/desktop-ssh-plan.md, section 9, task D9). The Desktop run
// is started by the first `ssh` through `aviary ssh-config desktop` (the ProxyCommand is
// `aviary ssh-proxy desktop`). Two folders of the scenario's own base are its roots, written to
// `<dataRoot>/desktop.json`. Everything stays inside the scenario's base and data root.

/// `d-desktop-ssh`: the per-user Desktop run, reached with ssh and sftp from the Mac.
struct DesktopSshScenario: HostScenario {
    let info = ScenarioInfo(
        name: "d-desktop-ssh", task: 0, boots: true,
        summary: "Stage D: the Desktop run started by ssh; two Mac folders at their own paths, "
            + "files both ways, protected paths, sftp, no password login, no new port, wake",
        steps: RunKit.steps + [
            "Make rootA (git repository, .claude/settings.json) and rootB; write desktop.json",
            "Write the ssh config with `aviary ssh-config desktop`",
            "ssh: the first connection starts the Desktop run; files both ways; protected paths",
            "sftp put and get; refused password login; no new listening port of the daemon",
            "Wait 75 s, ssh again (wake); `aviary ps` names the run; stop it",
            RunKit.end,
        ],
        downloads: "none beyond the base image",
        vmBoots: "1 run (the Desktop run)")

    func runHosted(_ host: HostContext) async throws {
        let session = try await HostSession.open(host: host, agent: .bash, warmUp: ["-c", "true"])
        defer { session.closeNow() }
        let checks = Checks(log: host.log)
        let base = session.layout.base
        let manager = FileManager.default
        let env = session.cliEnvironment()
        let cli = host.repo.cli.path

        func check(_ id: String, _ name: String, _ ok: Bool, _ detail: String = "") {
            print(ok ? "\(id) \(name) ok" : "\(id) \(name) FAILED: \(detail)")
            checks.expect(ok, id, name, measured: detail)
        }
        func poll(_ seconds: Int, _ condition: () throws -> Bool) async throws -> Bool {
            for _ in 0..<(seconds * 2) {
                if try condition() { return true }
                try await Task.sleep(for: .milliseconds(500))
            }
            return try condition()
        }
        func lines(_ text: String) -> [String] {
            text.split(whereSeparator: \.isNewline).map {
                $0.trimmingCharacters(in: .whitespaces)
            }
        }

        // 1. The roots and desktop.json.
        let rootA = base.appendingPathComponent("rootA", isDirectory: true)
        let rootB = base.appendingPathComponent("rootB", isDirectory: true)
        let repo = rootA.appendingPathComponent("repo", isDirectory: true)
        try manager.createDirectory(
            at: repo.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        try manager.createDirectory(at: rootB, withIntermediateDirectories: true)
        try Data("{\"permissions\": {}}\n".utf8).write(
            to: repo.appendingPathComponent(".claude/settings.json"))
        try Data("d9\n".utf8).write(to: repo.appendingPathComponent("README.md"))
        let git = [
            "PATH": "/usr/bin:/bin", "HOME": session.layout.cliHome.path,
            "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_AUTHOR_NAME": "mac", "GIT_AUTHOR_EMAIL": "mac@example.com",
            "GIT_COMMITTER_NAME": "mac", "GIT_COMMITTER_EMAIL": "mac@example.com",
        ]
        for arguments in [
            ["init", "-q", "-b", "main"], ["add", "-A"], ["commit", "-q", "-m", "one"],
        ] {
            let made = try runCommand("/usr/bin/git", arguments, directory: repo, environment: git)
            try require(made.status == 0, "git \(arguments) failed: \(made.output)")
        }
        let settings = ["roots": [rootA.path, rootB.path]]
        try JSONSerialization.data(withJSONObject: settings).write(
            to: session.layout.dataRoot.appendingPathComponent("desktop.json"))

        // 2. The ssh config.
        let configURL = base.appendingPathComponent("ssh_config")
        let made = try runCommand(cli, ["ssh-config", "desktop"], environment: env)
        try require(made.status == 0, "aviary ssh-config desktop failed: \(made.output)")
        try Data(made.output.utf8).write(to: configURL)
        let knownHosts = base.appendingPathComponent("known_hosts").path

        func ssh(_ command: String, extra: [String] = []) throws -> CommandResult {
            try runCommand(
                "/usr/bin/ssh",
                [
                    "-F", configURL.path, "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=no",
                    "-o", "UserKnownHostsFile=\(knownHosts)",
                ] + extra + ["aviary", command],
                environment: env)
        }
        func listeners() -> Set<String> {
            guard
                let pid = Self.daemonPid(session.layout.label, uid: session.userID),
                let out = try? runCommand(
                    "/usr/sbin/lsof",
                    ["-nP", "-a", "-p", "\(pid)", "-iTCP", "-sTCP:LISTEN"])
            else { return ["no daemon pid"] }
            return Set(lines(out.output).dropFirst())
        }
        let listenersBefore = listeners()

        // 3. The checks.
        let first = try ssh("id -un")
        check(
            "D9-1", "the first ssh starts the Desktop run and prints agent",
            first.status == 0 && lines(first.output).contains("agent"),
            "\(first.status) \(first.output)")
        if !lines(first.output).contains("agent") || first.status != 0 {
            try checks.finish()
            throw ScenarioFailure("D9-1 failed: no working ssh connection; the rest is skipped.")
        }
        let listenSample = try ssh("echo CONNECTED; ss -ltn")
        let listenLines0 = lines(listenSample.output).filter { $0 != "CONNECTED" }.dropFirst()
        try manager.createDirectory(
            at: base.appendingPathComponent(".hidden-sd"), withIntermediateDirectories: true)

        let listA = try ssh("ls '\(rootA.path)'")
        check(
            "D9-2", "ls rootA in the VM lists repo, at the Mac's path",
            listA.status == 0 && lines(listA.output).contains("repo"),
            "\(listA.status) \(listA.output)")
        let listB = try ssh("ls '\(rootB.path)'")
        check("D9-3", "ls rootB works", listB.status == 0, "\(listB.status) \(listB.output)")

        let fromVm = rootB.appendingPathComponent("from-vm.txt")
        let vmText = "from the vm \(UUID().uuidString)\n"
        let wrote = try ssh("printf '%s\\n' '\(vmText.dropLast())' > '\(fromVm.path)'")
        let macSees = try? String(contentsOf: fromVm, encoding: .utf8)
        check(
            "D9-4", "a file written in the VM is on the Mac, same content",
            wrote.status == 0 && macSees == vmText, "\(wrote.status) \(wrote.output)")

        let fromMac = rootA.appendingPathComponent("from-mac.txt")
        let macText = "from the mac \(UUID().uuidString)\n"
        try Data(macText.utf8).write(to: fromMac)
        let read = try ssh("cat '\(fromMac.path)'")
        check(
            "D9-5", "a file written on the Mac is read in the VM",
            read.status == 0 && read.output == macText, "\(read.status) \(read.output)")

        for (id, path) in [
            ("D9-6", repo.appendingPathComponent(".git/config").path),
            ("D9-7", repo.appendingPathComponent(".claude/settings.json").path),
        ] {
            var last = ""
            let refused = try await poll(40) {
                let attempt = try ssh("echo CONNECTED; sh -c ': >> \"$0\"' '\(path)'")
                last = "\(attempt.status) \(attempt.output)"
                return attempt.status != 0 && attempt.output.contains("CONNECTED")
            }
            check(
                id, "\((path as NSString).lastPathComponent) cannot be written in the VM",
                refused, last)
        }

        let parent = try ssh("ls -A '\(base.path)'")
        check(
            "D9-8", "the parent of the roots shows only the root folders",
            parent.status == 0 && Set(lines(parent.output)) == ["rootA", "rootB"],
            "\(parent.status) \(parent.output)")

        let put = base.appendingPathComponent("put.txt")
        let got = base.appendingPathComponent("got.txt")
        let putText = "sftp \(UUID().uuidString)\n"
        try Data(putText.utf8).write(to: put)
        try? manager.removeItem(at: got)
        let batch = base.appendingPathComponent("sftp-batch.txt")
        let remote = rootB.appendingPathComponent("sftp-put.txt").path
        try Data("put \(put.path) \(remote)\nget \(remote) \(got.path)\n".utf8).write(to: batch)
        let sftp = try runCommand(
            "/usr/bin/sftp",
            [
                "-F", configURL.path, "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=no",
                "-o", "UserKnownHostsFile=\(knownHosts)", "-b", batch.path, "aviary",
            ],
            environment: env)
        let back = try? String(contentsOf: got, encoding: .utf8)
        check(
            "D9-9", "sftp put and get work",
            sftp.status == 0 && back == putText, "\(sftp.status) \(sftp.output)")

        let password = try ssh(
            "true",
            extra: ["-o", "PubkeyAuthentication=no", "-o", "PreferredAuthentications=password"])
        check(
            "D9-10", "a password login is refused (Permission denied (publickey)",
            password.status != 0 && password.output.contains("Permission denied (publickey"),
            "\(password.status) \(password.output)")

        // Forwarding requests are refused; the session itself connects.
        let sshOptions = [
            "-F", configURL.path, "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=no",
            "-o", "UserKnownHostsFile=\(knownHosts)",
        ]
        let portL = Int.random(in: 20000..<30000)
        let portR = portL + 1
        let forwardL = try runCommand(
            "/bin/sh",
            [
                "-c",
                "P=$1; shift; /usr/bin/ssh \"$@\" & S=$!; sleep 4; "
                    + "/usr/bin/nc -w 2 127.0.0.1 $P </dev/null; wait $S",
                "sh", "\(portL)",
            ] + sshOptions + ["-L", "\(portL):127.0.0.1:22", "aviary", "echo CONNECTED; sleep 8"],
            environment: env)
        check(
            "D9-15", "ssh -L is refused by the server",
            forwardL.output.contains("CONNECTED")
                && forwardL.output.contains("administratively prohibited"),
            forwardL.output)
        let forwardR = try runCommand(
            "/usr/bin/ssh",
            sshOptions + ["-R", "\(portR):127.0.0.1:22", "aviary", "echo CONNECTED"],
            environment: env)
        check(
            "D9-16", "ssh -R is refused by the server",
            forwardR.output.contains("CONNECTED")
                && (forwardR.output.contains("forwarding failed")
                    || forwardR.output.contains("administratively prohibited")),
            forwardR.output)
        let agent = try runCommand(
            "/bin/sh",
            [
                "-c",
                "eval \"$(/usr/bin/ssh-agent -s)\" >/dev/null; /usr/bin/ssh \"$@\"; "
                    + "/usr/bin/ssh-agent -k >/dev/null",
                "sh",
            ] + sshOptions + ["-A", "aviary", "echo CONNECTED; echo AUTH=${SSH_AUTH_SOCK:-none}"],
            environment: env)
        check(
            "D9-17", "ssh -A gives the VM no agent socket",
            agent.output.contains("CONNECTED") && lines(agent.output).contains("AUTH=none"),
            agent.output)

        // The VM listens on no TCP port, and the Mac's dot folder is not in the roots' view.
        let listenNow = try ssh("echo CONNECTED; ss -ltn")
        let listenLines = lines(listenNow.output).filter { $0 != "CONNECTED" }.dropFirst()
        check(
            "D9-18", "nothing in the VM listens on port 22 or any new TCP port",
            listenNow.status == 0 && listenNow.output.contains("CONNECTED")
                && !listenLines.contains { $0.contains(":22 ") }
                && Set(listenLines).isSubset(of: Set(listenLines0)),
            "\(listenNow.status) \(listenNow.output)")
        let hidden = try ssh(
            "ls -a '\(base.path)'; test ! -e '\(base.path)/.hidden-sd' && echo GONE")
        let visible = Set(lines(hidden.output)).subtracting([".", "..", "GONE"])
        check(
            "D9-19", "a dot folder next to the roots is not visible in the VM",
            hidden.status == 0 && visible == ["rootA", "rootB"]
                && lines(hidden.output).contains("GONE"),
            "\(hidden.status) \(hidden.output)")

        // A repository made on the Mac after the run started becomes protected.
        let late = rootA.appendingPathComponent("late-repo", isDirectory: true)
        try manager.createDirectory(at: late, withIntermediateDirectories: true)
        try Data("late\n".utf8).write(to: late.appendingPathComponent("README.md"))
        for arguments in [
            ["init", "-q", "-b", "main"], ["add", "-A"], ["commit", "-q", "-m", "one"],
        ] {
            let made = try runCommand("/usr/bin/git", arguments, directory: late, environment: git)
            try require(made.status == 0, "git \(arguments) failed: \(made.output)")
        }
        var lateLast = ""
        let lateRefused = try await poll(70) {
            let attempt = try ssh(
                "echo CONNECTED; sh -c ': >> \"$0\"' '\(late.path)/.git/config'")
            lateLast = "\(attempt.status) \(attempt.output)"
            return attempt.status != 0 && attempt.output.contains("CONNECTED")
        }
        check(
            "D9-20", "a repository made on the Mac later is protected within 70 s",
            lateRefused, lateLast)

        // A fake plugin token written in the VM is emptied. No value is printed.
        let credentials = "$HOME/.claude/.credentials.json"
        let fake =
            "{\"mcpOAuth\":{\"d9\":{\"accessToken\":\"FAKE-d9-access\","
            + "\"refreshToken\":\"FAKE-d9-refresh\"}}}"
        let planted = try ssh(
            "mkdir -p \"$HOME/.claude\" && printf '%s' '\(fake)' > \"\(credentials)\"")
        var scrubLast = ""
        let scrubbed = try await poll(40) {
            let attempt = try ssh(
                "echo CONNECTED; grep -c 'FAKE-d9' \"\(credentials)\" >/dev/null")
            scrubLast = "\(attempt.status) connected=\(attempt.output.contains("CONNECTED"))"
            return attempt.status == 1 && attempt.output.contains("CONNECTED")
        }
        _ = try? ssh("rm -f \"\(credentials)\"")
        check(
            "D9-21", "a plugin OAuth token written in the VM is emptied within 40 s",
            planted.status == 0 && scrubbed, "planted \(planted.status); \(scrubLast)")

        let listenersAfter = listeners()
        check(
            "D9-11", "the daemon has no new listening port",
            listenersAfter.isSubset(of: listenersBefore),
            "before \(listenersBefore) after \(listenersAfter)")

        try await Task.sleep(for: .seconds(75))
        let wake = try ssh("id -un")
        check(
            "D9-12", "after 75 s without a connection a new ssh works",
            wake.status == 0 && lines(wake.output).contains("agent"),
            "\(wake.status) \(wake.output)")

        var lastPs = ""
        func runList() throws -> [String] {
            let ps = try runCommand(cli, ["ps"], environment: env)
            lastPs = ps.output
            return lines(ps.output).filter { $0.contains("Claude Desktop") }
        }
        let listed = try runList()
        check(
            "D9-13", "aviary ps shows the run titled Claude Desktop", !listed.isEmpty,
            "ps output: \(lastPs)")

        // End: stop the Desktop run and check it is gone.
        if let id = listed.first?.split(separator: " ").first.map(String.init) {
            let stopped = try runCommand(cli, ["stop", id], environment: env)
            let gone = try await poll(60) { try runList().isEmpty }
            check(
                "D9-14", "aviary stop ends the Desktop run", gone,
                "\(stopped.status) \(stopped.output)")
        } else {
            check("D9-14", "aviary stop ends the Desktop run", false, "no run to stop")
        }
        try checks.finish()
    }

    /// The pid of the daemon's launchd job, or nil.
    static func daemonPid(_ label: String, uid: uid_t) -> pid_t? {
        guard
            let printed = try? runCommand("/bin/launchctl", ["print", "gui/\(uid)/\(label)"]),
            printed.status == 0
        else { return nil }
        return RunSweep.pid(inPrint: printed.output)
    }
}
