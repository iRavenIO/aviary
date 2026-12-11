import Foundation

// Next version plan, task C9: the access request of an agent, answered by the person. A run in
// allow-list mode meets a host that is reachable but not allowed. The harness plays the person
// with `aviary access list` and `aviary access answer`, which call the daemon over XPC. The
// agent is a bash that reads commands from standard input, so the scenario steers the guest.

/// What the two access scenarios share.
enum AccessKit {
    static let host = "example.com"

    static let allowlist = """

        run:
          network:
            mode: allowlist
            allow:
              - id: npm-ping
                host: registry.npmjs.org
                paths: ["/-/ping"]
        """

    /// One open request as `aviary access list` prints it: id, run, kind, target, source.
    struct Open {
        let id: String
        let target: String
        let source: String
    }

    /// The scenario's state after the setup: the run's guest shell and the session.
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

        /// The HTTP code and curl status of one request for the host, as `code/status`.
        func curl(_ name: String) async throws -> String {
            try await ask("c \(name)", key: "CURL-\(name)")
        }

        /// The open requests of the run for the host.
        func open() async throws -> [Open] {
            let list = try await WaveCKit.run(session, ["access", "list"], timeout: .seconds(30))
            guard list.status == 0 else {
                throw ScenarioFailure("`aviary access list` ended with \(list.status): \(list.err)")
            }
            return list.out.split(whereSeparator: \.isNewline).compactMap { line in
                let parts = line.split(separator: " ", omittingEmptySubsequences: true)
                guard parts.count >= 5, parts[2] == "host", parts[3].hasPrefix(AccessKit.host)
                else { return nil }
                return Open(
                    id: String(parts[0]), target: String(parts[3]), source: String(parts[4]))
            }
        }

        /// Polls up to `seconds` for a request to the host; with `prefer` an agent one wins.
        func waitOpen(seconds: Int, preferAgent: Bool) async throws -> [Open] {
            var seen: [Open] = []
            for _ in 0..<(seconds * 4) {
                seen = try await open()
                if !seen.isEmpty && (!preferAgent || seen.contains { $0.source == "agent" }) {
                    return seen
                }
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

        /// Starts `aviary-request` in the background as number `n`.
        func startRequest(_ n: Int) {
            run.send("rq \(n)\n")
        }

        /// The exit status and words of background request `n`.
        func finishRequest(_ n: Int, timeout: Duration = RunKit.promptLimit) async throws
            -> (status: String, words: String)
        {
            let value = try await ask("rqwait \(n)", key: "RQ-\(n)", timeout: timeout)
            let parts = value.split(separator: "/", maxSplits: 1).map(String.init)
            return (
                parts.first ?? "?",
                parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespaces) : ""
            )
        }
    }

    /// Starts the run in allow-list mode and defines the guest's helper functions.
    static func start(_ host: HostContext, body: (Guest, Checks) async throws -> Void) async throws
    {
        let session = try await HostSession.open(host: host, agent: .bash, warmUp: ["-c", "true"])
        defer { session.closeNow() }
        let checks = Checks(log: host.log)
        let file = try WaveCKit.projectFile(session)
        let plain = try String(contentsOf: file, encoding: .utf8)
        try Data((plain + allowlist).utf8).write(to: file)
        defer { try? Data(plain.utf8).write(to: file) }

        let loop = "while IFS= read -r cmd; do eval \"$cmd\"; done"
        let run = try session.spawn(
            ["run", "--wait-image", "--no-banner", "--", "-c", loop], mode: .pipes)
        let guest = Guest(session: session, run: run)
        run.send(
            "c() { code=$(curl -sS -m 20 -o /dev/null -w '%{http_code}' https://\(Self.host)/ "
                + "2>/dev/null); rc=$?; echo \"CURL-$1:$code/$rc\"; }\n")
        run.send(
            "rq() { rm -f /tmp/rq$1.rc /tmp/rq$1.out; ( aviary-request host \(Self.host) "
                + "--reason test </dev/null >/tmp/rq$1.out 2>&1; echo $? >/tmp/rq$1.rc ) & }\n")
        run.send(
            "rqwait() { n=0; while [ ! -s /tmp/rq$1.rc ] && [ $n -lt 1500 ]; do sleep 0.1; "
                + "n=$((n+1)); done; echo \"RQ-$1:$(cat /tmp/rq$1.rc 2>/dev/null)/"
                + "$(tr '\\n' ' ' </tmp/rq$1.out 2>/dev/null)\"; }\n")
        _ = try await guest.ask("echo SETUP:ok", key: "SETUP")

        try await body(guest, checks)

        run.closeInput()
        let status = try await run.waitForExit(timeout: RunKit.exitLimit)
        print("  guest shell ended: \(status)")

        // The events of the run: `step|answer|source` of each access-request event.
        let database = session.layout.dataRoot.appendingPathComponent("aviary.sqlite").path
        let rows = try runCommand(
            "/usr/bin/sqlite3",
            [
                "-readonly", database,
                "SELECT json_extract(attrs,'$.step') || '|' || "
                    + "coalesce(json_extract(attrs,'$.answer'), '') || '|' || "
                    + "json_extract(attrs,'$.target') || '|' || json_extract(attrs,'$.source') "
                    + "FROM events WHERE json_extract(attrs,'$.note') = 'access-request' "
                    + "ORDER BY ts, id;",
            ]
        ).output
        let events = rows.split(whereSeparator: \.isNewline).map(String.init)
        print("  access-request events: \(events)")
        checks.expect(
            events.contains { $0.hasPrefix("raised|") && $0.contains("|\(Self.host)") }, "C9",
            "the run's events hold a raised access-request event", measured: "\(events)")
        let wanted = AccessKit.expectedAnswer
        checks.expect(
            events.contains { $0.hasPrefix("answered|\(wanted)|") && $0.contains("|\(Self.host)") },
            "C9", "the run's events hold an answered event with \(wanted)", measured: "\(events)")
        try checks.finish()
    }

    /// Set by the scenario that is running, for the shared event check.
    nonisolated(unsafe) static var expectedAnswer = "session"
}

/// `c9-access-session`: the agent asks, the person answers `session`, the host opens.
struct AccessSessionScenario: HostScenario {
    let info = ScenarioInfo(
        name: "c9-access-session", task: 0, boots: true,
        summary: "An agent asks for a host in allow-list mode; the answer session opens it (C9)",
        steps: RunKit.steps + [
            "Allow-list run: curl to example.com is refused; the gateway request for it is noted",
            "In the guest: aviary-request host example.com in the background; the harness polls "
                + "`aviary access list` and answers session",
            "aviary-request exits 0 with allowed; the same curl answers 200",
            "The run's events hold access-request events raised and answered",
            RunKit.end,
        ],
        downloads: "none beyond the images; a few small requests to example.com",
        vmBoots: "1 run after the setup")

    func runHosted(_ host: HostContext) async throws {
        AccessKit.expectedAnswer = "session"
        try await AccessKit.start(host) { guest, checks in
            let before = try await guest.curl("before")
            checks.expect(
                before.hasPrefix("200/") == false, "C9",
                "the host is refused before the request", measured: before)

            // The gateway's refusal raises a request of its own (R-C4: one per run and target).
            let first = try await guest.waitOpen(seconds: 10, preferAgent: false)
            print("  info C9: open after the refused curl: \(first.map { $0.source })")
            checks.expect(
                first.contains { $0.source == "gateway" }, "C9",
                "the refused curl raised a request with source gateway",
                measured: "\(first.map { $0.source })")

            guest.startRequest(1)
            let open = try await guest.waitOpen(seconds: 20, preferAgent: true)
            guard let request = open.first(where: { $0.source == "agent" }) ?? open.first else {
                throw ScenarioFailure("No access request for \(AccessKit.host) appeared.")
            }
            checks.expect(
                // The refused curl raised the gateway's request first; the agent's ask waits on it.
                ["agent", "gateway"].contains(request.source), "C9",
                "one open request for the host, from the agent or the gateway",
                measured: request.source)
            try await guest.answer(request, "session")

            let done = try await guest.finishRequest(1)
            checks.expect(
                done.status == "0" && done.words == "allowed", "C9",
                "aviary-request exits 0 and prints allowed",
                measured: "\(done.status) \(done.words)")
            // The rule is added a moment after the answer; allow a short wait.
            var after = ""
            for _ in 0..<10 {
                after = try await guest.curl("after")
                if after.hasPrefix("200/") { break }
                try await Task.sleep(for: .seconds(1))
            }
            checks.expect(
                after == "200/0", "C9", "the same curl answers 200 after the answer",
                measured: after)
        }
    }
}

/// `c9-access-deny`: the person answers `deny`; the host stays closed and is not asked again.
struct AccessDenyScenario: HostScenario {
    let info = ScenarioInfo(
        name: "c9-access-deny", task: 0, boots: true,
        summary: "An agent asks for a host in allow-list mode; the answer deny keeps it shut (C9)",
        steps: RunKit.steps + [
            "Allow-list run: aviary-request host example.com in the background; the harness "
                + "answers deny",
            "aviary-request exits 3 with denied; curl is still refused",
            "A second aviary-request for the host ends denied at once and never appears in "
                + "`aviary access list`",
            "The run's events hold access-request events raised and answered",
            RunKit.end,
        ],
        downloads: "none beyond the images; a few small requests to example.com",
        vmBoots: "1 run after the setup")

    func runHosted(_ host: HostContext) async throws {
        AccessKit.expectedAnswer = "deny"
        try await AccessKit.start(host) { guest, checks in
            let before = try await guest.curl("before")
            checks.expect(
                before.hasPrefix("200/") == false, "C9",
                "the host is refused before the request", measured: before)

            guest.startRequest(1)
            let open = try await guest.waitOpen(seconds: 20, preferAgent: true)
            guard let request = open.first(where: { $0.source == "agent" }) ?? open.first else {
                throw ScenarioFailure("No access request for \(AccessKit.host) appeared.")
            }
            print("  info C9: request source: \(request.source)")
            try await guest.answer(request, "deny")

            let done = try await guest.finishRequest(1)
            checks.expect(
                done.status == "3" && done.words == "denied", "C9",
                "aviary-request exits 3 and prints denied",
                measured: "\(done.status) \(done.words)")
            let after = try await guest.curl("after")
            checks.expect(
                after.hasPrefix("200/") == false, "C9", "the same curl is still refused",
                measured: after)

            // R-C4: a denied target is not asked again in the run.
            let began = ContinuousClock.now
            guest.startRequest(2)
            let second = try await guest.finishRequest(2, timeout: .seconds(30))
            let seconds = (ContinuousClock.now - began) / .seconds(1)
            checks.expect(
                second.status == "3" && second.words == "denied" && seconds < 20, "C9",
                "a second request for the host is denied at once",
                measured: "\(second.status) \(second.words) after \(seconds) s")
            let still = try await guest.open()
            checks.expect(
                still.isEmpty, "C9", "the second request never appears in accessRequests",
                measured: "\(still.map { $0.source })")
        }
    }
}
