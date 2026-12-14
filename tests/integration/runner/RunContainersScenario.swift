import Foundation

// Scenario `k-containers` (docs/plans/remaining-tasks.md, "K9"). Two runs with the bash agent in
// Open network mode; the base image has Podman and Compose (K1), so no root is asked for.
// Run A starts two Compose services; the host sees both running through `aviary containers`
// (which is also the proof of K4's guest container socket) and reads a log line of one. Run B
// pulls the same image; the Mac's registry cache must serve it with no new blob and no blob
// GET to Docker Hub. Stopping run A must leave the cache blobs in place. Every measurement is
// printed.

/// `k-containers`: Compose in a run, the host's container list and log, the shared image cache.
struct ContainersScenario: HostScenario {
    let info = ScenarioInfo(
        name: "k-containers", task: 0, boots: true,
        summary: "Stage K: docker compose up of two services in a run, the host's list and "
            + "log, a second run pulls from the shared cache, the cache outlives the run",
        steps: RunKit.steps + [
            "Start run A with a bash agent in Open network mode",
            "docker compose up -d of nginx:alpine (8080) and redis:alpine in run A",
            "Poll aviary containers --json until both are running; read the web log after a curl",
            "Count the cache blobs and print the hosts the gateway recorded for run A",
            "Start run B; podman pull docker.io/library/nginx:alpine; no new blob, no hub blob GET",
            "Stop run A; the cache blobs remain",
            RunKit.end,
        ],
        downloads: "Two container images, in the VM, through the gateway and the registry cache",
        vmBoots: "2 runs after the setup")

    private static let open = """

        run:
          network:
            mode: open
        """

    /// The hosts of Docker Hub's registry, its token service and its blob store.
    static let hubHosts: Set<String> = [
        "docker.io", "registry-1.docker.io", "auth.docker.io", "index.docker.io",
        "production.cloudflare.docker.com",
    ]

    private static let pullLimit = Duration.seconds(15 * 60)
    private static let listLimit = Duration.seconds(60)

    private static let compose =
        "services:\n  web:\n    image: nginx:alpine\n    ports:\n      - \"8080:80\"\n"
        + "  cache:\n    image: redis:alpine\n"

    /// One guest shell of a run, driven line by line.
    struct Shell {
        let run: DrivenProgram

        /// Runs `command` in the guest, prints its output with `label`, returns its exit code
        /// and output. The output is read between the mark and the end line.
        func step(_ label: String, _ command: String, timeout: Duration = RunKit.promptLimit)
            async throws -> (rc: String, out: String)
        {
            let key = "K9END-\(label)"
            let mark = run.bytes.count
            run.send(
                "o=$( { \(command) ; } 2>&1 </dev/null); r=$?; printf '%s\\n' \"$o\" | tail -n 15"
                    + " | sed 's|^|K9OUT |'; echo \(key):$r\n")
            let hit = try await run.wait(for: key + ":", after: mark, timeout: timeout)
            let end = try await run.wait(for: "\n", after: hit, timeout: .seconds(10))
            let rc = String(run.text(after: hit).prefix(end - hit))
                .replacingOccurrences(of: key + ":", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let body = String(run.text(after: mark).prefix(hit - mark))
                .split(whereSeparator: \.isNewline).map(String.init)
                .filter { $0.hasPrefix("K9OUT ") }.map { String($0.dropFirst(6)) }
            print("  K9 \(label): rc=\(rc) (\(command))")
            for line in body { print("    \(line)") }
            return (rc, body.joined(separator: "\n"))
        }
    }

    func runHosted(_ host: HostContext) async throws {
        let session = try await HostSession.open(host: host, agent: .bash, warmUp: ["-c", "true"])
        defer { session.closeNow() }
        let checks = Checks(log: host.log)
        let file = try WaveCKit.projectFile(session)
        let plain = try String(contentsOf: file, encoding: .utf8)
        try Data((plain + Self.open).utf8).write(to: file)
        defer { try? Data(plain.utf8).write(to: file) }

        let cache = session.layout.dataRoot.appendingPathComponent(
            "registry-cache", isDirectory: true)
        print("  K9 cache: \(cache.path)")
        let before = Self.blobs(in: cache)
        print("  K9 cache blobs before run A: \(before.count)")

        // Run A.
        let loop = "while IFS= read -r cmd; do eval \"$cmd\"; done"
        let before0 = Set(try await session.activeRunIDs())
        let runA = try session.spawn(
            ["run", "--wait-image", "--no-banner", "--", "-c", loop], mode: .pipes)
        let a = Shell(run: runA)
        _ = try await a.step("A-ready", "echo ok")
        let idA = try await Self.newRun(session, besides: before0)
        print("  K9 run A: \(idA)")
        _ = try await a.step(
            "A-versions", "docker --version; docker compose version; podman --version")
        let composeFile = Data(Self.compose.utf8).base64EncodedString()
        _ = try await a.step(
            "A-compose-file",
            "mkdir -p /tmp/k9 && cd /tmp/k9 && echo \(composeFile) | base64 -d >compose.yaml "
                + "&& cat compose.yaml")
        let up = try await a.step(
            "A-up", "cd /tmp/k9 && docker compose up -d", timeout: Self.pullLimit)
        checks.expect(up.rc == "0", "K9", "docker compose up -d succeeds in run A", measured: up.rc)
        _ = try await a.step("A-ps", "docker ps")

        // The host's list: both services running. Its arrival proves the guest socket (K4).
        let began = ContinuousClock.now
        var rows: [[String: Any]] = []
        var lastList = ""
        while ContinuousClock.now - began < Self.listLimit {
            let list = try await WaveCKit.run(
                session, ["containers", idA, "--json"], timeout: .seconds(30))
            lastList = list.status == 0 ? list.out : "exit \(list.status): \(list.err)"
            rows = Self.rows(list.out)
            if rows.filter({ ($0["state"] as? String) == "running" }).count >= 2 { break }
            try await Task.sleep(for: .seconds(2))
        }
        let waited = Int((ContinuousClock.now - began) / .seconds(1))
        print("  K9 containers list after \(waited) s, \(rows.count) rows:")
        for row in rows {
            print(
                "    \(row["name"] ?? "?") \(row["state"] ?? "?") \(row["image"] ?? "?") "
                    + "\(row["ports"] ?? "") project=\(row["project"] ?? "")")
        }
        let running = rows.filter { ($0["state"] as? String) == "running" }
        let webRow = running.first { (($0["image"] as? String) ?? "").contains("nginx") }
        let cacheRow = running.first { (($0["image"] as? String) ?? "").contains("redis") }
        checks.expect(
            webRow != nil && cacheRow != nil, "K9",
            "the host's list shows the nginx and redis services running (guest socket, K4)",
            measured: String(lastList.prefix(800)))

        // A log line of the web service after a request.
        _ = try await a.step(
            "A-curl", "curl -s --noproxy '*' -o /dev/null -w '%{http_code}' http://localhost:8080")
        try await Task.sleep(for: .seconds(2))
        if let name = webRow?["name"] as? String {
            let log = try await WaveCKit.run(
                session, ["containers", "logs", idA, name], timeout: .seconds(30))
            let lines = log.out.split(whereSeparator: \.isNewline)
            print("  K9 log of \(name): exit \(log.status), \(lines.count) lines")
            for line in lines.suffix(5) { print("    \(line)") }
            checks.expect(
                log.status == 0 && !lines.isEmpty, "K9",
                "aviary containers logs returns at least one line of the web service",
                measured: "exit \(log.status), \(lines.count) lines \(log.err.prefix(300))")
        } else {
            checks.expect(false, "K9", "a web service to read the log of", measured: "none")
        }

        // The cache and the gateway after run A.
        let afterA = Self.blobs(in: cache)
        print(
            "  K9 cache blobs after run A: \(afterA.count) (\(Self.bytes(afterA, in: cache)) bytes)"
        )
        checks.expect(
            // The cache outlives scenario runs, so a second run finds the blobs already there.
            !afterA.isEmpty && afterA.count >= before.count, "K9",
            "the registry cache holds run A's blobs",
            measured: "\(before.count) -> \(afterA.count)")
        try await Task.sleep(for: .seconds(3))
        let recordsA = try Self.records(session, run: idA)
        Self.printHosts(recordsA, label: "run A")
        let mirror = recordsA.contains { $0.host == "registry.aviary.internal" }
        let hubA = recordsA.filter { Self.hubHosts.contains($0.host) }
        if mirror {
            print("  K9 run A: the gateway forwarded registry.aviary.internal (mirror used)")
        } else {
            print("  K9 run A: registry.aviary.internal was not seen in the gateway records")
        }
        if !hubA.isEmpty {
            print(
                "  K9 FINDING: run A reached Docker Hub hosts directly, \(hubA.count) records: "
                    + Set(hubA.map(\.host)).sorted().joined(separator: ", "))
        }

        // Run B: the same image again.
        let runB = try session.spawn(
            ["run", "--wait-image", "--no-banner", "--", "-c", loop], mode: .pipes)
        let b = Shell(run: runB)
        _ = try await b.step("B-ready", "echo ok")
        let idB = try await Self.newRun(session, besides: before0.union([idA]))
        print("  K9 run B: \(idB)")
        let pull = try await b.step(
            "B-pull", "podman pull docker.io/library/nginx:alpine", timeout: Self.pullLimit)
        checks.expect(
            pull.rc == "0", "K9", "podman pull nginx:alpine succeeds in run B", measured: pull.rc)
        let afterB = Self.blobs(in: cache)
        let added = afterB.subtracting(afterA)
        print("  K9 cache blobs after run B: \(afterB.count), new: \(added.count)")
        checks.expect(
            added.isEmpty, "K9", "run B's pull added no blob to the cache",
            measured: added.sorted().joined(separator: " "))
        try await Task.sleep(for: .seconds(3))
        let recordsB = try Self.records(session, run: idB)
        Self.printHosts(recordsB, label: "run B")
        let hubBlobs = recordsB.filter {
            Self.hubHosts.contains($0.host) && $0.path.contains("/blobs/")
        }
        checks.expect(
            hubBlobs.isEmpty, "K9", "the gateway saw no blob GET to Docker Hub for run B",
            measured: hubBlobs.map { "\($0.method) \($0.host)\($0.path)" }.joined(separator: "; "))
        runB.closeInput()
        print("  K9 run B shell ended: \(try await runB.waitForExit(timeout: RunKit.exitLimit))")

        // Stop run A; the cache stays.
        let stop = try await WaveCKit.run(session, ["stop", idA], timeout: .seconds(120))
        print("  K9 aviary stop \(idA): exit \(stop.status) \(stop.err.prefix(300))")
        runA.closeInput()
        print("  K9 run A shell ended: \(try await runA.waitForExit(timeout: RunKit.exitLimit))")
        let left = try await session.activeRunIDs()
        print("  K9 runs left: \(left)")
        let afterStop = Self.blobs(in: cache)
        print("  K9 cache blobs after run A was stopped: \(afterStop.count)")
        checks.expect(
            !left.contains(idA) && afterStop.isSuperset(of: afterA) && !afterA.isEmpty, "K9",
            "run A is gone and every cache blob remains",
            measured: "runs \(left), blobs \(afterA.count) -> \(afterStop.count)")

        try checks.finish()
    }

    // MARK: Helpers

    /// Waits up to 60 s for one run id that is not in `besides`.
    static func newRun(_ session: HostSession, besides: Set<String>) async throws -> String {
        for _ in 0..<60 {
            let fresh = try await session.activeRunIDs().filter { !besides.contains($0) }
            if let id = fresh.first { return id }
            try await Task.sleep(for: .seconds(1))
        }
        throw ScenarioFailure("No new run appeared in aviary ps.")
    }

    /// The blob file names in the cache, without the `.repos` side files.
    static func blobs(in cache: URL) -> Set<String> {
        let folder = cache.appendingPathComponent("blobs/sha256", isDirectory: true)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return Set(names.filter { !$0.hasSuffix(".repos") && !$0.hasPrefix(".") })
    }

    static func bytes(_ names: Set<String>, in cache: URL) -> Int {
        let folder = cache.appendingPathComponent("blobs/sha256", isDirectory: true)
        return names.reduce(0) { sum, name in
            let attributes = try? FileManager.default.attributesOfItem(
                atPath: folder.appendingPathComponent(name).path)
            return sum + ((attributes?[.size] as? Int) ?? 0)
        }
    }

    /// The rows of `aviary containers --json`.
    static func rows(_ text: String) -> [[String: Any]] {
        guard let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)),
            let reply = object as? [String: Any],
            let rows = reply["containers"] as? [[String: Any]]
        else { return [] }
        return rows
    }

    struct Record {
        let kind: String
        let host: String
        let method: String
        let path: String
        let status: String
    }

    /// The net and blocked records the gateway wrote for `run`.
    static func records(_ session: HostSession, run: String) throws -> [Record] {
        let database = session.layout.dataRoot.appendingPathComponent("aviary.sqlite").path
        let quoted = run.replacingOccurrences(of: "'", with: "''")
        let rows = try runCommand(
            "/usr/bin/sqlite3",
            [
                "-readonly", "-separator", "\u{1F}", database,
                "SELECT kind, coalesce(json_extract(attrs,'$.host'),''), "
                    + "coalesce(json_extract(attrs,'$.method'),''), "
                    + "coalesce(json_extract(attrs,'$.path'),''), "
                    + "coalesce(json_extract(attrs,'$.status'),'') "
                    + "FROM events WHERE runId = '\(quoted)' AND kind IN ('net','blocked') "
                    + "ORDER BY ts, id;",
            ])
        return rows.output.split(whereSeparator: \.isNewline).compactMap { line in
            let p = line.split(separator: "\u{1F}", omittingEmptySubsequences: false)
                .map(String.init)
            guard p.count == 5 else { return nil }
            return Record(kind: p[0], host: p[1], method: p[2], path: p[3], status: p[4])
        }
    }

    /// Prints the records grouped by kind, host, method and status, and every blob request.
    static func printHosts(_ records: [Record], label: String) {
        let seen = Dictionary(
            grouping: records, by: { "\($0.kind) \($0.host) \($0.method) \($0.status)" }
        ).mapValues(\.count).sorted { $0.key < $1.key }
        print(
            "  K9 gateway records for \(label) (kind host method status: count), \(records.count) in all:"
        )
        for (key, count) in seen { print("    \(key): \(count)") }
        let blobs = records.filter { $0.path.contains("/blobs/") }
        print("  K9 blob requests for \(label): \(blobs.count)")
        for record in blobs.prefix(20) {
            print("    \(record.method) \(record.host) \(record.status) \(record.path.prefix(120))")
        }
    }
}
