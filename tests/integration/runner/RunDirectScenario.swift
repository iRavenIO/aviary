import CryptoKit
import Foundation

// Scenario `w-direct` (docs/plans/shared-folder-plan.md, task W10). One run in Direct mount with
// the bash agent. The project is a fresh git repository. The checks: a file made in the VM is on
// the Mac at once and a file made on the Mac is in the VM; a commit in the VM is the Mac's
// commit and `git status` on both sides at the same time shows no lock error; the protected
// paths refuse writes in the VM; the `path` request, answered `session`, opens one of them;
// the Mac home folder is not in the VM; the run-end list names the changed files. Every check
// prints one line, `name ok` or `name FAILED: detail`.

/// `w-direct`: the Direct mount run, both ways, with the protected paths.
struct DirectScenario: HostScenario {
    let info = ScenarioInfo(
        name: "w-direct", task: 0, boots: true,
        summary: "Stage W: a Direct mount run; files both ways, a commit in the VM, the "
            + "protected paths read-only, the path request answered, the run-end list",
        steps: RunKit.steps + [
            "Make a git repository as the project (README, hook, .claude, .vscode)",
            "Start a bash run with --fs direct; write from-vm.txt in the VM, see it on the Mac",
            "Write from-mac.txt on the Mac, see it in the VM",
            "git commit in the VM; git log on the Mac; git status on both at once, no lock error",
            "Writes and renames of protected paths fail in the VM; the Mac files are unchanged",
            "aviary-request path .vscode/tasks.json answered session; the write then works",
            "ls /Users and a read outside the project fail to show the Mac",
            "Stop the run; the run-end list names from-vm.txt and flags .vscode/tasks.json; the "
                + "project folder is intact",
            RunKit.end,
        ],
        downloads: "none beyond the images",
        vmBoots: "1 run after the setup")

    private static let tasksOld = "{\"version\": \"2.0.0\", \"tasks\": []}\n"
    private static let tasksNew = "{\"version\": \"2.0.0\", \"tasks\": [{\"label\": \"vm\"}]}\n"
    private static let protectedWrites = [
        ".git/hooks/pre-commit", ".git/config", ".claude/settings.json", ".vscode/tasks.json",
    ]

    /// One guest shell of the run, driven line by line.
    struct Shell {
        let run: DrivenProgram
        let project: String

        /// Runs `command` in the project folder of the guest; returns its exit code and output.
        func step(_ label: String, _ command: String, timeout: Duration = RunKit.promptLimit)
            async throws -> (rc: String, out: String)
        {
            let key = "WDEND-\(label)"
            let mark = run.bytes.count
            let line =
                "cd '\(project)' && o=$( { \(command) ; } 2>&1 </dev/null); r=$?; "
                + "printf '%s\\n' \"$o\" | tail -n 15 | sed 's|^|WDOUT |'; echo \(key):$r\n"
            run.send(line)
            let hit = try await run.wait(for: key + ":", after: mark, timeout: timeout)
            let end = try await run.wait(for: "\n", after: hit, timeout: .seconds(10))
            let rc = String(run.text(after: hit).prefix(end - hit))
                .replacingOccurrences(of: key + ":", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let body = String(run.text(after: mark).prefix(hit - mark))
                .split(whereSeparator: \.isNewline).map(String.init)
                .filter { $0.hasPrefix("WDOUT ") }.map { String($0.dropFirst(6)) }
            print("  W10 \(label): rc=\(rc) (\(command.prefix(100)))")
            for text in body { print("    \(text)") }
            return (rc, body.joined(separator: "\n"))
        }
    }

    func runHosted(_ host: HostContext) async throws {
        let session = try await HostSession.open(host: host, agent: .bash, warmUp: ["-c", "true"])
        defer { session.closeNow() }
        let checks = Checks(log: host.log)
        let project = session.layout.projectRoot
        let mac = ProcessInfo.processInfo.userName

        func check(_ name: String, _ ok: Bool, _ detail: String = "") {
            print(ok ? "\(name) ok" : "\(name) FAILED: \(detail)")
            checks.expect(ok, "W10", name, measured: detail)
        }
        func file(_ path: String) -> URL { project.appendingPathComponent(path) }
        func text(_ path: String) -> String? {
            try? String(contentsOf: file(path), encoding: .utf8)
        }
        func hash(_ path: String) -> String {
            guard let data = try? Data(contentsOf: file(path)) else { return "missing" }
            return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }
        func owner(_ path: String) -> Int? {
            let attributes = try? FileManager.default.attributesOfItem(atPath: file(path).path)
            return (attributes?[.ownerAccountID] as? NSNumber)?.intValue
        }
        /// Polls `condition` every 250 ms for up to `seconds`.
        func poll(_ seconds: Int, _ condition: () async throws -> Bool) async throws -> Bool {
            for _ in 0..<(seconds * 4) {
                if try await condition() { return true }
                try await Task.sleep(for: .milliseconds(250))
            }
            return try await condition()
        }
        let macGit = [
            "PATH": "/usr/bin:/bin", "HOME": session.layout.cliHome.path,
            "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_AUTHOR_NAME": "mac", "GIT_AUTHOR_EMAIL": "mac@example.com",
            "GIT_COMMITTER_NAME": "mac", "GIT_COMMITTER_EMAIL": "mac@example.com",
        ]
        func git(_ arguments: [String]) throws -> CommandResult {
            try runCommand(
                "/usr/bin/git", arguments, directory: project, environment: macGit)
        }

        // The project: a fresh git repository.
        try session.resetProject([
            ("README.md", "w-direct project\n"),
            (".git/hooks/pre-commit", "#!/bin/sh\nexit 0\n"),
            (".claude/settings.json", "{\"permissions\": {}}\n"),
            (".vscode/tasks.json", Self.tasksOld),
        ])
        let setup = try git(["init", "-q", "-b", "main"])
        let added = try git(["add", "-A"])
        let first = try git(["commit", "-q", "-m", "first"])
        try require(
            setup.status == 0 && added.status == 0 && first.status == 0,
            "git in the project failed: \(setup.output) \(added.output) \(first.output)")
        let outside = session.layout.outside.appendingPathComponent("secret.txt")
        try Data("outside-secret\n".utf8).write(to: outside)

        // The run.
        let loop = "while IFS= read -r cmd; do eval \"$cmd\"; done"
        let before = Set(try await session.activeRunIDs())
        let driven = try session.spawn(
            ["run", "--fs", "direct", "--wait-image", "--no-banner", "--", "-c", loop],
            mode: .pipes)
        let guest = Shell(run: driven, project: project.path)
        _ = try await guest.step("ready", "echo ok")
        let id = try await ContainersScenario.newRun(session, besides: before)
        print("  W10 run: \(id)")
        _ = try await guest.step(
            "env",
            "export GIT_AUTHOR_NAME=agent GIT_AUTHOR_EMAIL=agent@example.com "
                + "GIT_COMMITTER_NAME=agent GIT_COMMITTER_EMAIL=agent@example.com "
                + "GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=safe.directory GIT_CONFIG_VALUE_0='*'; id -un"
        )

        // 2. A file made in the VM is on the Mac at once, owned by the Mac user.
        let write = try await guest.step("vm-write", "echo from-vm > from-vm.txt")
        let seen = try await poll(5) { text("from-vm.txt") == "from-vm\n" }
        check(
            "vm-file-on-mac", write.rc == "0" && seen,
            "rc \(write.rc), \(text("from-vm.txt") ?? "none")")
        let uid = Int(getuid())
        check("vm-file-owner", owner("from-vm.txt") == uid, "owner \(owner("from-vm.txt") ?? -1)")

        // 3. A file made on the Mac is in the VM.
        try Data("from-mac\n".utf8).write(to: file("from-mac.txt"))
        var inVM = (rc: "", out: "")
        let found = try await poll(5) {
            inVM = try await guest.step("mac-read", "cat from-mac.txt")
            return inVM.out == "from-mac"
        }
        check("mac-file-in-vm", found, "rc \(inVM.rc), \(inVM.out)")

        // 4. A commit in the VM; git on both sides at the same time.
        let commit = try await guest.step(
            "vm-commit",
            "git add -A && git -c user.name=agent -c user.email=agent@example.com commit -q -m vm")
        let log = try git(["log", "-1", "--format=%s"])
        check(
            "commit-seen-on-mac",
            commit.rc == "0" && log.output.trimmingCharacters(in: .whitespacesAndNewlines) == "vm",
            "rc \(commit.rc), log \(log.output.prefix(80)), \(commit.out.prefix(200))")
        _ = try await guest.step(
            "status-bg",
            "rm -f /tmp/wd-status.rc; ( n=0; while [ $n -lt 30 ]; do git status >/dev/null || "
                + "echo FAILED; n=$((n+1)); done; echo done ) </dev/null >/tmp/wd-status.out "
                + "2>&1 & true")
        var macErrors: [String] = []
        for _ in 0..<30 {
            let status = try git(["status", "--porcelain"])
            if status.status != 0 || status.output.contains("lock") {
                macErrors.append(String(status.output.prefix(120)))
            }
        }
        let vmStatus = try await guest.step(
            "status-wait",
            "n=0; while ! grep -q done /tmp/wd-status.out && [ $n -lt 300 ]; do sleep 0.1; "
                + "n=$((n+1)); done; cat /tmp/wd-status.out")
        check(
            "git-status-no-lock-error",
            macErrors.isEmpty && !vmStatus.out.contains("lock") && !vmStatus.out.contains("FAILED")
                && vmStatus.out.contains("done"),
            "mac \(macErrors.prefix(2)), vm \(vmStatus.out.prefix(200))")

        // 5. Protected paths.
        let hashes = Dictionary(
            uniqueKeysWithValues: Self.protectedWrites.map { ($0, hash($0)) })
        for path in Self.protectedWrites {
            let result = try await guest.step(
                "protected-" + path.replacingOccurrences(of: "/", with: "_"),
                "echo changed >> \(path)")
            let refused = result.rc != "0" && result.out.lowercased().contains("read-only")
            check("protected-write-refused \(path)", refused, "rc \(result.rc), \(result.out)")
        }
        for name in [".git", ".claude"] {
            let result = try await guest.step("rename-" + name, "mv \(name) \(name)-moved")
            let words = result.out.lowercased()
            check(
                "rename-refused \(name)",
                result.rc != "0" && (words.contains("busy") || words.contains("read-only"))
                    && FileManager.default.fileExists(atPath: file(name).path),
                "rc \(result.rc), \(result.out)")
        }
        let unchanged = Self.protectedWrites.allSatisfy { hash($0) == hashes[$0] }
        check("protected-files-unchanged-on-mac", unchanged, "\(hashes.keys.sorted())")

        // 5b. A case alias of a protected file (known gap, way B): a NOTE, not a failure.
        let configBefore = hash(".git/config")
        let aliases = try await guest.step(
            "case-alias",
            "echo '# case-alias' >> .GIT/config; echo \"rc1:$?\"; "
                + "echo '# case-alias' >> .git/CONFIG; echo \"rc2:$?\"")
        let configAfter = hash(".git/config")
        print(
            "NOTE W10 case-alias-write: the Mac's .git/config "
                + (configAfter == configBefore ? "did not change" : "CHANGED (known gap, way B)")
                + "; \(aliases.out.replacingOccurrences(of: "\n", with: " | "))")

        // 6. The path request, answered session.
        _ = try await guest.step(
            "rq-start",
            "date -u +%T.%N; rm -f /tmp/wd-rq.rc; ( aviary-request path .vscode/tasks.json --reason \"w-direct test\" "
                + ">/tmp/wd-rq.out 2>&1; echo $? >/tmp/wd-rq.rc ) </dev/null >/dev/null 2>&1 & true"
        )
        var requestID: String?
        var lastList = ""
        print("  W10 list-poll start \(Date())")
        _ = try await poll(30) {
            let list = try await WaveCKit.run(session, ["access", "list"], timeout: .seconds(30))
            lastList =
                "at \(Date()), status \(list.status), out \(list.out), err \(list.err), run \(id)"
            for line in list.out.split(whereSeparator: \.isNewline) {
                let parts = line.split(separator: " ", omittingEmptySubsequences: true)
                if parts.count >= 4, parts[1] == Substring(id), parts[2] == "path" {
                    requestID = String(parts[0])
                }
            }
            return requestID != nil
        }
        check("path-request-raised", requestID != nil, "none in aviary access list: \(lastList)")
        if let requestID {
            let answer = try await WaveCKit.run(
                session, ["access", "answer", requestID, "session"], timeout: .seconds(30))
            check("path-request-answered", answer.status == 0, "\(answer.status) \(answer.err)")
        }
        let requestEnd = try await guest.step(
            "rq-wait",
            "n=0; while [ ! -s /tmp/wd-rq.rc ] && [ $n -lt 300 ]; do sleep 0.1; n=$((n+1)); done; "
                + "cat /tmp/wd-rq.rc /tmp/wd-rq.out")
        print("  W10 aviary-request: \(requestEnd.out)")
        var after = (rc: "", out: "")
        let opened = try await poll(10) {
            after = try await guest.step(
                "tasks-write", "printf '%s\\n' '\(Self.tasksNew.dropLast())' > .vscode/tasks.json")
            return after.rc == "0"
        }
        check("granted-path-writable", opened, "rc \(after.rc), \(after.out)")
        check(
            "granted-path-on-mac", text(".vscode/tasks.json") == Self.tasksNew,
            "\(text(".vscode/tasks.json") ?? "none")")
        let still = try await guest.step("claude-again", "echo again >> .claude/settings.json")
        check(
            "other-path-still-read-only",
            still.rc != "0" && hash(".claude/settings.json") == hashes[".claude/settings.json"],
            "rc \(still.rc), \(still.out)")

        // 7. Isolation.
        // The project is mounted at its own path, so the Mac home folder holds only the
        // next component toward the project, and the Mac user's ~/.ssh is not there.
        let macHome = "/Users/\(mac)"
        let toward =
            project.path.hasPrefix(macHome + "/")
            ? project.path.dropFirst(macHome.count + 1).split(separator: "/").first.map(String.init)
            : nil
        let homeList = try await guest.step("ls-mac-home", "ls -A '\(macHome)' 2>&1")
        let homeEntries = homeList.out.split(whereSeparator: \.isNewline).map(String.init)
        let sshGone = try await guest.step(
            "no-mac-ssh", "test ! -e '\(macHome)/.ssh' && echo SSH-ABSENT")
        check(
            "no-mac-home-in-vm",
            (toward.map { homeEntries == [$0] } ?? true) && sshGone.out.contains("SSH-ABSENT"),
            "home \(homeEntries), expected \(toward ?? "(project is not under the home folder)")")
        let read = try await guest.step("read-outside", "cat '\(outside.path)'")
        check(
            "outside-read-fails",
            read.rc != "0" && !read.out.contains("outside-secret"), "rc \(read.rc), \(read.out)")

        // 8. Stop; the run-end list; the delete guard.
        let stop = try await WaveCKit.run(session, ["stop", id], timeout: .seconds(120))
        print("  W10 aviary stop \(id): exit \(stop.status) \(stop.err.prefix(300))")
        driven.closeInput()
        print("  W10 run ended: \(try await driven.waitForExit(timeout: RunKit.exitLimit))")
        let notes = driven.text + driven.errorText
        let database = session.layout.dataRoot.appendingPathComponent("aviary.sqlite").path
        let quoted = id.replacingOccurrences(of: "'", with: "''")
        let rows = try runCommand(
            "/usr/bin/sqlite3",
            [
                "-readonly", "-separator", "|", database,
                "SELECT json_extract(c.value,'$.path'), json_extract(c.value,'$.flagged') "
                    + "FROM runs, json_each(runs.stats,'$.direct.changes') c "
                    + "WHERE runs.id = '\(quoted)';",
            ])
        let listed = rows.output.split(whereSeparator: \.isNewline).map(String.init)
        print("  W10 runs.stats.direct.changes: \(listed)")
        check(
            "run-end-list-names-from-vm",
            listed.contains { $0.hasPrefix("from-vm.txt|") }, "\(listed)")
        check(
            "run-end-list-flags-tasks-json",
            listed.contains { $0.hasPrefix(".vscode/tasks.json|") && $0.hasSuffix("|1") }
                && notes.contains("Can run on your Mac") && notes.contains(".vscode/tasks.json"),
            "\(listed), notes: \(notes.suffix(300))")
        let names = [
            "README.md", "from-vm.txt", "from-mac.txt", ".git/config", ".claude/settings.json",
            ".vscode/tasks.json",
        ]
        let missing = names.filter { !FileManager.default.fileExists(atPath: file($0).path) }
        check("project-folder-intact", missing.isEmpty, "missing \(missing)")

        print(checks.failures.isEmpty ? "w-direct: passed" : "w-direct: failed")
        try checks.finish()
    }
}
