import Darwin
import Foundation

// Scenario `d-desktop-ssh`. The Desktop run
// is started by the first `ssh` through `aviary ssh-config desktop` (the ProxyCommand is
// `aviary ssh-proxy desktop`). Two folders of the scenario's own base are its roots, written to
// `<dataRoot>/desktop.json`. Everything stays inside the scenario's base and data root.

/// `d-desktop-ssh`: the per-user Desktop run, reached with ssh and sftp from the Mac.
struct DesktopSshScenario: HostScenario {
    let info = ScenarioInfo(
        name: "d-desktop-ssh", task: 0, boots: true,
        summary: "The Desktop run started by ssh; two Mac folders at their own paths, "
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

        /// The last lines of the log of the latest `ssh()` call. It is only added to the
        /// measurement text of a failed check, never to the output a check reads.
        var lastSshLog = ""
        func check(_ id: String, _ name: String, _ ok: Bool, _ detail: String = "") {
            let shown = ok || lastSshLog.isEmpty ? detail : detail + " [ssh: " + lastSshLog + "]"
            print(ok ? "\(id) \(name) ok" : "\(id) \(name) FAILED: \(shown)")
            checks.expect(ok, id, name, measured: shown)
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
            // ssh's own messages go to a log (-E, with -v). It is kept apart from the output.
            let log = base.appendingPathComponent("ssh-last.log")
            try? manager.removeItem(at: log)
            let result = try runCommand(
                "/usr/bin/ssh",
                [
                    "-F", configURL.path, "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=no",
                    "-o", "UserKnownHostsFile=\(knownHosts)", "-v", "-E", log.path,
                ] + extra + ["aviary", command],
                environment: env)
            let text = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
            lastSshLog = lines(text).suffix(25).joined(separator: " | ")
            return result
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
        let wrote = try ssh("echo CONNECTED; printf 'x\\n' > '\(fromVm.path)'")
        check(
            "D9-4", "a write in rootB from the VM is refused at first (roots are read-only)",
            wrote.status != 0 && lines(wrote.output).contains("CONNECTED")
                && !manager.fileExists(atPath: fromVm.path),
            "\(wrote.status) \(wrote.output)")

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
                return attempt.status != 0 && lines(attempt.output).contains("CONNECTED")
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
        let remote = "/tmp/d9-sftp-put.txt"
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
            password.status != 0
                && (password.output + lastSshLog).contains("Permission denied (publickey"),
            "\(password.status) \(password.output)")

        // Forwarding requests are refused; the session itself connects.
        let sshOptions = [
            "-F", configURL.path, "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=no",
            "-o", "UserKnownHostsFile=\(knownHosts)",
        ]
        let portL = Int.random(in: 20000..<30000)
        let portR = portL + 1
        // -L: the session stays open, one connection to the local port is tried, and the server
        // refuses the channel (ssh prints it on its standard error, merged here).
        let forwardLog = base.appendingPathComponent("forward-l.log")
        try? manager.removeItem(at: forwardLog)
        let forwardL = try runCommand(
            "/bin/sh",
            [
                "-c",
                "P=$1; shift; /usr/bin/ssh \"$@\" & S=$!; i=0; "
                    + "until /usr/bin/nc -z -w1 127.0.0.1 $P </dev/null || [ $i -ge 10 ]; "
                    + "do sleep 0.5; i=$((i+1)); done; wait $S",
                "sh", "\(portL)",
            ] + sshOptions + [
                "-v", "-E", forwardLog.path, "-o", "ClearAllForwardings=no", "-L",
                "\(portL):127.0.0.1:22", "aviary",
                "echo CONNECTED; sleep 8",
            ],
            environment: env)
        var refusal = ""
        _ = try await poll(3) {
            let text = (try? String(contentsOf: forwardLog, encoding: .utf8)) ?? ""
            refusal =
                lines(text).first {
                    $0.contains("administratively prohibited") || $0.contains("open failed")
                } ?? ""
            return !refusal.isEmpty
        }
        check(
            "D9-15", "ssh -L is refused by the server",
            lines(forwardL.output).contains("CONNECTED") && !refusal.isEmpty,
            "line: \(refusal) output: \(forwardL.output)")
        // -R: with ExitOnForwardFailure ssh ends non-zero when the server refuses.
        let forwardR = try runCommand(
            "/usr/bin/ssh",
            sshOptions + [
                "-o", "ClearAllForwardings=no", "-o", "ExitOnForwardFailure=yes", "-R",
                "\(portR):127.0.0.1:22", "aviary",
                "echo CONNECTED",
            ],
            environment: env)
        check(
            "D9-16", "ssh -R is refused by the server",
            forwardR.status != 0
                && (forwardR.output.contains("remote port forwarding failed")
                    || forwardR.output.contains("administratively prohibited")),
            "\(forwardR.status) \(forwardR.output)")
        // The plain host block drops forwardings on the client side: no request is sent.
        let plainR = try runCommand(
            "/usr/bin/ssh",
            sshOptions + ["-v", "-R", "\(portR + 1):127.0.0.1:22", "aviary", "echo CONNECTED"],
            environment: env)
        check(
            "D9-27", "with the plain host block ssh -R sends no forward request",
            plainR.status == 0 && lines(plainR.output).contains("CONNECTED")
                && !plainR.output.lowercased().contains("remote forward"),
            "\(plainR.status) \(plainR.output)")
        // -A: a real local agent on a short socket path, so the request is sent. The VM must
        // get no agent socket.
        let socket = "/tmp/aviary-sd-\(UUID().uuidString.prefix(6))"
        let agent = try runCommand(
            "/bin/sh",
            [
                "-c",
                "S=$1; shift; eval \"$(/usr/bin/ssh-agent -a \"$S\" -s)\" >/dev/null; "
                    + "/usr/bin/ssh \"$@\"; /usr/bin/ssh-agent -k >/dev/null; rm -f \"$S\"",
                "sh", socket,
            ] + sshOptions + [
                "-o", "ForwardAgent=yes", "-A", "aviary",
                "echo CONNECTED; echo SOCK=${SSH_AUTH_SOCK:-none}",
            ],
            environment: env)
        check(
            "D9-17", "ssh -A gives the VM no agent socket",
            lines(agent.output).contains("CONNECTED") && lines(agent.output).contains("SOCK=none"),
            agent.output)

        // The VM listens on no TCP port, and the Mac's dot folder is not in the roots' view.
        // Only the two loopback resolver ports of systemd-resolved are allowed (there from boot),
        // and the agent browser's address on loopback.
        let listenNow = try ssh("echo CONNECTED; ss -ltn")
        let allowed: Set<String> = [
            "127.0.0.53%lo:53", "127.0.0.54:53", "127.0.0.1:9222",
        ]
        let listenLocals = lines(listenNow.output).filter { $0 != "CONNECTED" }.dropFirst()
            .compactMap {
                $0.split(whereSeparator: \.isWhitespace).map(String.init).dropFirst(3).first
            }
        check(
            "D9-18",
            "nothing in the VM listens but the resolver and the agent browser, on loopback",
            listenNow.status == 0 && lines(listenNow.output).contains("CONNECTED")
                && !listenLocals.contains { $0.hasSuffix(":22") }
                && Set(listenLocals).isSubset(of: allowed),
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
            return attempt.status != 0 && lines(attempt.output).contains("CONNECTED")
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
            scrubLast = "\(attempt.status) connected=\(lines(attempt.output).contains("CONNECTED"))"
            return attempt.status == 1 && lines(attempt.output).contains("CONNECTED")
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

        // The roots are read-only until the person allows a folder. A fake Desktop
        // process (a copy of sleep under ~/.claude/remote/) with its working folder in a root
        // raises a `path` request. No token or secret is involved.
        let fakeCli = "/home/agent/.claude/remote/fake-cli/claude"
        func startFake(in folder: String) throws -> CommandResult {
            try ssh(
                "mkdir -p /home/agent/.claude/remote/fake-cli && "
                    + "{ [ -x \(fakeCli) ] || cp /bin/sleep \(fakeCli); } && "
                    + "cd '\(folder)' && { nohup \(fakeCli) 600 >/dev/null 2>&1 </dev/null & } "
                    + "&& echo STARTED")
        }
        /// The path requests of `aviary access list` as (id, target).
        func pathRequests() throws -> [(id: String, target: String)] {
            let list = try runCommand(cli, ["access", "list"], environment: env)
            return lines(list.output).compactMap { line in
                let fields = line.split(whereSeparator: \.isWhitespace).map(String.init)
                guard fields.count >= 4, fields[2] == "path" else { return nil }
                return (fields[0], fields[3])
            }
        }
        func request(for folder: String, within seconds: Int) async throws -> String? {
            var found: String?
            _ = try await poll(seconds) {
                found = try pathRequests().first { $0.target == folder }?.id
                return found != nil
            }
            return found
        }
        /// "writable" when a file can be made and removed in `folder`, "refused" when the
        /// session connected but the write failed, "no connection" otherwise.
        func probe(_ folder: String) throws -> String {
            let attempt = try ssh(
                "echo CONNECTED; touch '\(folder)/g3-probe' && rm -f '\(folder)/g3-probe' "
                    + "&& echo WROTE")
            if !lines(attempt.output).contains("CONNECTED") { return "no connection" }
            return lines(attempt.output).contains("WROTE") ? "writable" : "refused"
        }
        /// Mounts and identity in the VM, only when a folder that should be read-only was
        /// writable (the guest console is deleted at the end of the run).
        func evidence(_ state: String, _ folder: String) -> String {
            guard state == "writable" else { return "" }
            let shown = try? ssh(
                "grep -E 'rootA|rootB|/mnt/share' /proc/self/mountinfo; findmnt -T '\(folder)'; id")
            return " [mounts: " + (shown?.output ?? "ssh failed") + "]"
        }
        let consoleCopy = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(".build/d9-guest-console.log")
        try? manager.removeItem(at: consoleCopy)
        /// Appends the guest lines of the newest VM console log to `.build/d9-guest-console.log`.
        func saveConsole(_ label: String) {
            let vms = session.layout.dataRoot.appendingPathComponent("vms")
            let logs = ((try? manager.contentsOfDirectory(atPath: vms.path)) ?? []).map {
                vms.appendingPathComponent($0).appendingPathComponent("console.log")
            }.compactMap { url -> (URL, Date)? in
                guard
                    let date = try? url.resourceValues(forKeys: [.contentModificationDateKey])
                        .contentModificationDate
                else { return nil }
                return (url, date)
            }
            guard let newest = logs.max(by: { $0.1 < $1.1 }),
                let text = try? String(contentsOf: newest.0, encoding: .utf8)
            else { return }
            let kept = lines(text).filter { $0.contains("aviary-guest") }
            let block = "== \(label) (\(newest.0.path))\n" + kept.joined(separator: "\n") + "\n"
            let old = (try? String(contentsOf: consoleCopy, encoding: .utf8)) ?? ""
            try? Data((old + block).utf8).write(to: consoleCopy)
        }
        func waitFor(_ state: String, _ folder: String, _ seconds: Int) async throws -> Bool {
            try await poll(seconds) { try probe(folder) == state }
        }
        func answer(_ id: String, _ word: String) throws -> CommandResult {
            try runCommand(cli, ["access", "answer", id, word], environment: env)
        }

        // (b) a fake process in rootA/repo raises one request for that folder.
        let started = try startFake(in: repo.path)
        let repoRequest = try await request(for: repo.path, within: 15)
        let repoCount = try pathRequests().filter { $0.target == repo.path }.count
        check(
            "D9-22", "a Desktop process in a root folder raises one path request",
            lines(started.output).contains("STARTED") && repoRequest != nil && repoCount == 1,
            "\(started.output) requests: \(repoCount)")

        // (c) answered `session`: that folder is writable, rootB and the repository's .git not.
        if let repoRequest {
            let said = try answer(repoRequest, "session")
            let open = try await waitFor("writable", repo.path, 15)
            let others = try probe(rootB.path)
            var gitLast = ""
            let gitConfig = try ssh(
                "echo CONNECTED; sh -c ': >> \"$0\"' '\(repo.path)/.git/config'")
            gitLast = "\(gitConfig.status) \(gitConfig.output)"
            check(
                "D9-23", "answer session: the folder is writable, rootB and .git/config are not",
                said.status == 0 && open && others == "refused"
                    && gitConfig.status != 0 && lines(gitConfig.output).contains("CONNECTED"),
                "answer \(said.status) \(said.output); rootB \(others); \(gitLast)"
                    + evidence(others, rootB.path))
        } else {
            check("D9-23", "answer session: the folder is writable", false, "no request")
        }

        // (d) a process in rootB, answered deny: still refused, and no second request.
        _ = try startFake(in: rootB.path)
        let denyRequest = try await request(for: rootB.path, within: 15)
        var denied = false
        if let denyRequest {
            denied = try answer(denyRequest, "deny").status == 0
        }
        _ = try startFake(in: rootB.path)
        try await Task.sleep(for: .seconds(10))
        let again = try pathRequests().filter { $0.target == rootB.path }.count
        let stillRefused = try probe(rootB.path)
        check(
            "D9-24", "answer deny: rootB stays read-only and is not asked again in this run",
            denyRequest != nil && denied && again == 0 && stillRefused == "refused",
            "request \(denyRequest != nil) denied \(denied) again \(again) rootB \(stillRefused)"
                + evidence(stillRefused, rootB.path))

        // (e) answered `always` (the word `project`): stored as writable and kept for a new run.
        let always = rootA.appendingPathComponent("always-dir", isDirectory: true)
        try manager.createDirectory(at: always, withIntermediateDirectories: true)
        _ = try startFake(in: always.path)
        let alwaysRequest = try await request(for: always.path, within: 15)
        var alwaysSaid = false
        if let alwaysRequest {
            alwaysSaid = try answer(alwaysRequest, "project").status == 0
        }
        let settingsFile = session.layout.dataRoot.appendingPathComponent("desktop.json")
        func storedWritable() -> [String] {
            guard let data = try? Data(contentsOf: settingsFile),
                let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { return [] }
            return object["writable"] as? [String] ?? []
        }
        let stored = try await poll(15) { storedWritable().contains(always.path) }
        check(
            "D9-25", "answer always: desktop.json lists the folder as writable",
            alwaysRequest != nil && alwaysSaid && stored,
            "request \(alwaysRequest != nil) said \(alwaysSaid) writable \(storedWritable())")

        saveConsole("before the first stop")
        // Stop the Desktop run, connect again (a new run): the folder is writable at once.
        if let id = try runList().first?.split(separator: " ").first.map(String.init) {
            _ = try runCommand(cli, ["stop", id], environment: env)
        }
        let stopped = try await poll(60) { try runList().isEmpty }
        try? manager.removeItem(atPath: knownHosts)
        let second = try ssh("id -un")
        let nowWritable = try probe(always.path)
        let rootBAgain = try probe(rootB.path)
        _ = try startFake(in: always.path)
        try await Task.sleep(for: .seconds(10))
        let newRequests = try pathRequests().filter { $0.target == always.path }.count
        check(
            "D9-26", "a new Desktop run: the always folder is writable at once, no new request",
            stopped && lines(second.output).contains("agent") && nowWritable == "writable"
                && rootBAgain == "refused" && newRequests == 0,
            "stopped \(stopped) ssh \(second.status) folder \(nowWritable) "
                + "rootB \(rootBAgain) requests \(newRequests)"
                + evidence(rootBAgain, rootB.path))

        saveConsole("before the final stop")
        // End: stop the Desktop run and check it is gone.
        let current = try runList()
        if let id = current.first?.split(separator: " ").first.map(String.init) {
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
