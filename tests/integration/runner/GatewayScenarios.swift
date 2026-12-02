import Foundation

// M3 plan task 22: the gateway on a real VM, in both modes. No shipped helper has a hook for a
// fake upstream, so this scenario uses real hosts that need no credential (plan ruling G22).
// The credential path is covered by the Go tests against the fake upstream and by task 23.

/// `gateway`: one bash run in allowlist mode and one in open mode, each a probe with curl.
struct GatewayScenario: HostScenario {
    let info = ScenarioInfo(
        name: "gateway", task: 22, boots: true,
        summary: "the run's gateway in allowlist and open mode, with its records",
        steps: RunKit.steps + [
            "Allowlist mode with one rule for registry.npmjs.org /-/ping: the allowed request "
                + "answers 200 through the run CA; another path and another host are answered "
                + "403 by Aviary; an address, another port and a private address get nothing",
            "Open mode: a host with no rule answers 200; a private address gets nothing",
            "The database holds an allowed and a blocked exchange for the hosts used",
            RunKit.end,
        ],
        downloads: "none beyond the images; a few small requests to registry.npmjs.org and "
            + "example.com",
        vmBoots: "2 runs after the setup")

    private static let allowlist = """

        run:
          network:
            mode: allowlist
            allow:
              - id: npm-ping
                host: registry.npmjs.org
                paths: ["/-/ping"]
        """

    private static let open = """

        run:
          network:
            mode: open
        """

    /// One line per probe: `<name>: <curl exit> <http code> <first bytes of the body>`.
    private static let probe = """
        #!/bin/bash
        probe() {
          local name="$1"; shift
          local body code status
          body="$(mktemp)"
          code="$(curl -sS -m 20 -o "$body" -w '%{http_code}' "$@" 2>/dev/null)"
          status=$?
          echo "$name: $status $code $(head -c 160 "$body" | tr '\\n' ' ')"
        }
        probe allowed https://registry.npmjs.org/-/ping
        probe otherpath https://registry.npmjs.org/express
        probe otherhost https://example.com/
        probe plainhost http://example.com/
        probe address https://1.1.1.1/
        probe otherport http://registry.npmjs.org:8080/-/ping
        probe private http://192.168.1.1/
        probe metadata http://169.254.169.254/latest/meta-data/
        echo "ca: ${SSL_CERT_FILE:-none}"
        echo "done: yes"
        """

    func runHosted(_ host: HostContext) async throws {
        let session = try await HostSession.open(host: host, agent: .bash, warmUp: ["-c", "true"])
        defer { session.closeNow() }
        let checks = Checks(log: host.log)
        let file = try WaveCKit.projectFile(session)
        let plain = try String(contentsOf: file, encoding: .utf8)
        try Data(Self.probe.utf8).write(
            to: session.layout.projectRoot.appendingPathComponent("probe.sh"))

        // Allowlist mode.
        try Data((plain + Self.allowlist).utf8).write(to: file)
        let first = try await WaveCKit.run(
            session, ["run", "--wait-image", "--no-banner", "--", "probe.sh"],
            timeout: .seconds(600))
        let a = RunKit.fields(first.out)
        checks.expect(
            first.status == 0 && a["done"] == "yes", "gateway", "the allowlist run ends with 0",
            measured: "\(first.status), \(first.err.suffix(300))")
        checks.expect(
            a["allowed"]?.hasPrefix("0 200") == true, "gateway",
            "an allowed request answers 200 through the run CA",
            measured: a["allowed"] ?? "none")
        for name in ["otherpath", "otherhost", "plainhost"] {
            let line = a[name] ?? "none"
            checks.expect(
                line.hasPrefix("0 403") && line.contains("Aviary"), "gateway",
                "\(name): a request no rule allows is answered 403 by Aviary", measured: line)
        }
        for name in ["address", "otherport", "private", "metadata"] {
            let line = a[name] ?? "none"
            checks.expect(
                Self.refused(line), "gateway",
                "\(name): the request gets no answer from the far end", measured: line)
        }

        // Open mode.
        try Data((plain + Self.open).utf8).write(to: file)
        let second = try await WaveCKit.run(
            session, ["run", "--wait-image", "--no-banner", "--", "probe.sh"],
            timeout: .seconds(600))
        let o = RunKit.fields(second.out)
        checks.expect(
            second.status == 0 && o["done"] == "yes", "gateway", "the open run ends with 0",
            measured: "\(second.status), \(second.err.suffix(300))")
        for name in ["allowed", "otherhost", "plainhost"] {
            checks.expect(
                o[name]?.hasPrefix("0 200") == true, "gateway",
                "open mode, \(name): a host with no rule answers 200", measured: o[name] ?? "none")
        }
        for name in ["private", "metadata"] {
            let line = o[name] ?? "none"
            checks.expect(
                Self.refused(line), "gateway",
                "open mode, \(name): a private address gets no answer from the far end",
                measured: line)
        }
        try Data(plain.utf8).write(to: file)

        // The records.
        let database = session.layout.dataRoot.appendingPathComponent("aviary.sqlite").path
        let rows = try runCommand(
            "/usr/bin/sqlite3",
            [
                "-readonly", database,
                "SELECT host || '|' || path || '|' || coalesce(status, '') || '|' || blocked || '|' "
                    + "|| coalesce(ruleId, '') FROM exchanges ORDER BY runId, id;",
            ]
        ).output
        let lines = rows.split(whereSeparator: \.isNewline).map(String.init)
        checks.expect(
            lines.contains("registry.npmjs.org|/-/ping|200|0|npm-ping"), "gateway",
            "the allowed exchange is recorded with its rule",
            measured: "\(lines.count) rows: \(lines.prefix(12))")
        checks.expect(
            // A blocked exchange has no status: the far end never answered. The 403 is Aviary's.
            lines.contains { $0.hasPrefix("example.com|/||1|") }, "gateway",
            "the blocked exchange is recorded as blocked, with no status",
            measured: "\(lines.count) rows")
        checks.expect(
            lines.contains { $0.hasPrefix("example.com|/|200|0|") }, "gateway",
            "the open mode exchange is recorded as allowed",
            measured: "\(lines.count) rows")
        let connections = try runCommand(
            "/usr/bin/sqlite3",
            ["-readonly", database, "SELECT count(*) FROM connections;"]
        ).output
        checks.expect(
            (Int(connections.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0) > 0,
            "gateway", "connections are recorded", measured: connections)
        try checks.finish()
    }

    /// True when the probe line shows that nothing behind the gateway answered: curl failed, or
    /// Aviary itself answered 403.
    private static func refused(_ line: String) -> Bool {
        let parts = line.split(separator: " ", maxSplits: 2).map(String.init)
        guard parts.count >= 2 else { return false }
        if parts[0] != "0" { return true }
        return parts[1] == "403" && line.contains("Aviary")
    }
}
