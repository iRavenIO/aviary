import Foundation

// Next version plan, stage R: root on request in the run's VM. The agent is a bash that reads
// commands from standard input. `sudo` is the image's front: without a grant it raises an access
// request of kind root, and the harness plays the person with `aviary access answer`.

/// What the three root scenarios share.
enum RootKit {
    /// One open request of kind root, as `aviary access list` prints it.
    struct Open {
        let id: String
        let reason: String
    }

    struct Guest {
        let session: HostSession
        let run: DrivenProgram

        /// Sends `command`, waits for a line `KEY:value` that it prints and returns the value.
        func ask(_ command: String, key: String, timeout: Duration = RunKit.promptLimit)
            async throws -> String
        {
            let mark = run.bytes.count
            run.send(command + "\n")
            let hit = try await run.wait(for: key + ":", after: mark, timeout: timeout)
            let end = try await run.wait(for: "\n", after: hit, timeout: .seconds(10))
            return String(run.text(after: hit).prefix(end - hit))
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        /// The open requests of kind root.
        func open() async throws -> [Open] {
            let list = try await WaveCKit.run(session, ["access", "list"], timeout: .seconds(30))
            guard list.status == 0 else {
                throw ScenarioFailure("`aviary access list` ended with \(list.status): \(list.err)")
            }
            return list.out.split(whereSeparator: \.isNewline).compactMap { line in
                let parts = line.split(separator: " ", omittingEmptySubsequences: true)
                guard parts.count >= 6, parts[2] == "root" else { return nil }
                return Open(
                    id: String(parts[0]), reason: parts[5...].joined(separator: " "))
            }
        }

        /// Polls up to `seconds` for a root request.
        func waitOpen(seconds: Int) async throws -> [Open] {
            var seen: [Open] = []
            for _ in 0..<(seconds * 4) {
                seen = try await open()
                if !seen.isEmpty { return seen }
                try await Task.sleep(for: .milliseconds(250))
            }
            return seen
        }

        func answer(_ request: Open, _ word: String) async throws {
            let done = try await WaveCKit.run(
                session, ["access", "answer", request.id, word], timeout: .seconds(30))
            guard done.status == 0 else {
                throw ScenarioFailure(
                    "`aviary access answer \(word)` ended with \(done.status): \(done.err)")
            }
        }

        /// Starts `sudo <words>` in the background as number `n`.
        func start(_ n: Int, _ words: String) {
            run.send("sr \(n) \(words)\n")
        }

        /// The exit status and output of background command `n`.
        func finish(_ n: Int, timeout: Duration = RunKit.promptLimit) async throws
            -> (status: String, words: String)
        {
            let value = try await ask("srwait \(n)", key: "SR-\(n)", timeout: timeout)
            let parts = value.split(separator: "/", maxSplits: 1).map(String.init)
            return (
                parts.first ?? "?",
                parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespaces) : ""
            )
        }

        /// Whether the grant file is there, as the agent user sees it.
        func fileThere() async throws -> Bool {
            try await ask(
                "if test -e /etc/sudoers.d/aviary-run; then echo FILE-x:yes; "
                    + "else echo FILE-x:no; fi", key: "FILE-x") == "yes"
        }

        /// Whether the real sudo runs without a password now, which needs a grant.
        func granted() async throws -> Bool {
            try await ask(
                "if /usr/bin/sudo -n true 2>/dev/null; then echo GRANT-x:yes; "
                    + "else echo GRANT-x:no; fi", key: "GRANT-x") == "yes"
        }
    }

    /// Starts the run and defines the guest's helper functions.
    static func start(_ host: HostContext, body: (Guest, Checks) async throws -> Void) async throws
    {
        let session = try await HostSession.open(host: host, agent: .bash, warmUp: ["-c", "true"])
        defer { session.closeNow() }
        let checks = Checks(log: host.log)
        let file = try WaveCKit.projectFile(session)
        let plain = try String(contentsOf: file, encoding: .utf8)
        try Data((plain + AccessKit.allowlist).utf8).write(to: file)
        defer { try? Data(plain.utf8).write(to: file) }

        let loop = "while IFS= read -r cmd; do eval \"$cmd\"; done"
        let run = try session.spawn(
            ["run", "--wait-image", "--no-banner", "--", "-c", loop], mode: .pipes)
        let guest = Guest(session: session, run: run)
        run.send(
            "sr() { n=$1; shift; rm -f /tmp/sr$n.rc /tmp/sr$n.out; "
                + "( sudo \"$@\" </dev/null >/tmp/sr$n.out 2>&1; echo $? >/tmp/sr$n.rc ) & }\n")
        run.send(
            "srwait() { n=0; while [ ! -s /tmp/sr$1.rc ] && [ $n -lt 1500 ]; do sleep 0.1; "
                + "n=$((n+1)); done; echo \"SR-$1:$(cat /tmp/sr$1.rc 2>/dev/null)/"
                + "$(tr '\\n' ' ' </tmp/sr$1.out 2>/dev/null)\"; }\n")
        _ = try await guest.ask("echo SETUP:ok", key: "SETUP")

        let uid = try await guest.ask("echo UID:$(id -u)", key: "UID")
        checks.expect(uid == "1000", "R", "the agent user is 1000", measured: uid)

        try await body(guest, checks)

        run.closeInput()
        let status = try await run.waitForExit(timeout: RunKit.exitLimit)
        print("  guest shell ended: \(status)")
        try checks.finish()
    }

    /// Waits for the root request, checks that its reason names the command, returns it.
    static func expectRequest(_ guest: Guest, _ checks: Checks, containing text: String)
        async throws -> Open
    {
        let open = try await guest.waitOpen(seconds: 20)
        guard let request = open.first else {
            throw ScenarioFailure("No access request of kind root appeared.")
        }
        checks.expect(
            request.reason.contains(text), "R", "the root request's reason holds \"\(text)\"",
            measured: request.reason)
        return request
    }
}

/// `r-root-once`: allow once runs one command, then the grant goes; the next sudo asks again.
struct RootOnceScenario: HostScenario {
    let info = ScenarioInfo(
        name: "r-root-once", task: 0, boots: true,
        summary: "An agent asks for root; the answer once runs one command and releases (R)",
        steps: RunKit.steps + [
            "In the guest: id -u prints 1000; sudo id -u in the background raises a root request",
            "The harness answers once; the command prints 0 and exits 0",
            "The grant file is gone within 5 s and the real sudo needs a password again",
            "A second sudo id -u raises a new request; the answer deny prints "
                + "\"aviary: root was not allowed\" and exits 1",
            RunKit.end,
        ],
        downloads: "none beyond the images",
        vmBoots: "1 run after the setup")

    func runHosted(_ host: HostContext) async throws {
        try await RootKit.start(host) { guest, checks in
            guest.start(1, "id -u")
            let request = try await RootKit.expectRequest(guest, checks, containing: "id -u")
            try await guest.answer(request, "once")
            let done = try await guest.finish(1)
            checks.expect(
                done.status == "0" && done.words == "0", "R",
                "sudo id -u prints 0 and exits 0", measured: "\(done.status) \(done.words)")

            var gone = false
            for _ in 0..<10 {
                if try await !guest.fileThere(), try await !guest.granted() {
                    gone = true
                    break
                }
                try await Task.sleep(for: .milliseconds(500))
            }
            checks.expect(
                gone, "R", "the grant file is released within 5 s", measured: "\(gone)")

            guest.start(2, "id -u")
            let again = try await RootKit.expectRequest(guest, checks, containing: "id -u")
            try await guest.answer(again, "deny")
            let denied = try await guest.finish(2)
            checks.expect(
                denied.status == "1" && denied.words == "aviary: root was not allowed", "R",
                "the second sudo asks again and deny exits 1 with the message",
                measured: "\(denied.status) \(denied.words)")
        }
    }
}

/// `r-root-session`: allow for the session keeps the grant; later sudo runs without asking.
struct RootSessionScenario: HostScenario {
    let info = ScenarioInfo(
        name: "r-root-session", task: 0, boots: true,
        summary: "An agent asks for root; the answer session keeps the grant for the run (R)",
        steps: RunKit.steps + [
            "In the guest: sudo id -u raises a root request; the harness answers session",
            "The command prints 0; sudo true runs with no new request; sudo apt-get --version works",
            RunKit.end,
        ],
        downloads: "none beyond the images",
        vmBoots: "1 run after the setup")

    func runHosted(_ host: HostContext) async throws {
        try await RootKit.start(host) { guest, checks in
            guest.start(1, "id -u")
            let request = try await RootKit.expectRequest(guest, checks, containing: "id -u")
            try await guest.answer(request, "session")
            let done = try await guest.finish(1)
            checks.expect(
                done.status == "0" && done.words == "0", "R",
                "sudo id -u prints 0 and exits 0", measured: "\(done.status) \(done.words)")

            guest.start(2, "true")
            let second = try await guest.finish(2, timeout: .seconds(30))
            let open = try await guest.open()
            checks.expect(
                second.status == "0" && open.isEmpty, "R",
                "a second sudo true runs with no new request",
                measured: "\(second.status), open \(open.map { $0.reason })")

            guest.start(3, "apt-get --version")
            let apt = try await guest.finish(3, timeout: .seconds(30))
            checks.expect(
                apt.status == "0" && apt.words.contains("apt"), "R",
                "sudo apt-get --version works", measured: "\(apt.status) \(apt.words.prefix(40))")
        }
    }
}

/// `r-root-deny`: the answer deny refuses the command, and the next sudo is refused at once.
struct RootDenyScenario: HostScenario {
    let info = ScenarioInfo(
        name: "r-root-deny", task: 0, boots: true,
        summary: "An agent asks for root; the answer deny refuses it and is not asked again (R)",
        steps: RunKit.steps + [
            "In the guest: sudo id -u raises a root request; the harness answers deny",
            "The command exits 1 with \"aviary: root was not allowed\"",
            "A second sudo true is refused at once and never appears in accessRequests",
            RunKit.end,
        ],
        downloads: "none beyond the images",
        vmBoots: "1 run after the setup")

    func runHosted(_ host: HostContext) async throws {
        try await RootKit.start(host) { guest, checks in
            guest.start(1, "id -u")
            let request = try await RootKit.expectRequest(guest, checks, containing: "id -u")
            try await guest.answer(request, "deny")
            let done = try await guest.finish(1)
            checks.expect(
                done.status == "1" && done.words == "aviary: root was not allowed", "R",
                "the command exits 1 with the message", measured: "\(done.status) \(done.words)")

            let began = ContinuousClock.now
            guest.start(2, "true")
            let second = try await guest.finish(2, timeout: .seconds(30))
            let seconds = (ContinuousClock.now - began) / .seconds(1)
            let open = try await guest.open()
            checks.expect(
                second.status == "1" && second.words == "aviary: root was not allowed"
                    && seconds < 20 && open.isEmpty,
                "R", "a second sudo true is denied at once and never appears in accessRequests",
                measured: "\(second.status) \(second.words) after \(seconds) s, open \(open.count)")
        }
    }
}
