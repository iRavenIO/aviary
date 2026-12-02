import Foundation

// M4 plan task 10, the B-check: a run ends, the daemon flushes the guest, pauses the VM, clones
// the workspace into runs/<run-id>/checkpoints/1 and stores a change set made by av-diff. The
// scenario reads the daemon's database in its own temporary data folder, read-only.

/// `run-checkpoint`: the final checkpoint and the change set of one run (H3, H4, H7, H24, H31).
struct RunCheckpointScenario: HostScenario {
    let info = ScenarioInfo(
        name: "run-checkpoint", task: 10, boots: true,
        summary: "A run's end gives a complete checkpoint and a change set; the project is "
            + "unchanged (M4-B-1 to M4-B-5)",
        steps: RunKit.steps + [
            "Plant a.txt (to change), gone.txt (to delete), keep.txt, .git/config and .env; hash "
                + "the project",
            "The agent changes a.txt, deletes gone.txt, adds new.txt and deep/er/new2.txt, tries "
                + "to add .git/hooks/pre-commit, then exits",
            "The run's record shows a complete checkpoint: the flush was answered in time",
            "runs/<run-id>/checkpoints/1 holds the changed and the new files and not the deleted one",
            "The change set lists modified a.txt, deleted gone.txt, added new.txt and "
                + "deep/er/new2.txt, and nothing for keep.txt or .git",
            "The project is byte-identical; the timings of the checkpoint are printed",
            RunKit.end,
        ],
        downloads: "none beyond the images", vmBoots: "1 run after the setup")

    private static let expected: Set<String> = [
        "a.txt|modified", "gone.txt|deleted", "new.txt|added", "deep/er/new2.txt|added",
    ]

    func runHosted(_ host: HostContext) async throws {
        let session = try await HostSession.open(host: host, agent: .bash, warmUp: ["-c", "true"])
        defer { session.closeNow() }
        let checks = Checks(log: host.log)
        try session.resetProject([
            ("a.txt", "original a\n"), ("gone.txt", "to delete\n"), ("keep.txt", "untouched\n"),
            (".git/config", "[core]\n\trepositoryformatversion = 0\n"),
            (".env", "SECRET=host-only\n"),
        ])
        let before = try RunKit.hashes(of: session.layout.projectRoot)
        let dataRoot = session.layout.dataRoot
        let runsBefore = RunKit.names(in: dataRoot.appendingPathComponent("runs"))

        let script = """
            echo changed >> a.txt; rm gone.txt; echo new > new.txt
            mkdir -p deep/er; echo new2 > deep/er/new2.txt
            mkdir -p .git/hooks 2>/dev/null; echo hook > .git/hooks/pre-commit 2>/dev/null
            echo DONE:1
            """
        let run = try session.spawn(
            ["run", "--wait-image", "--no-banner", "--", "-c", script], mode: .pipes)
        let status = try await run.waitForExit(timeout: RunKit.exitLimit)
        let report = RunKit.fields(run.text)
        try require(
            status.shellStatus == 0 && report["DONE"] == "1",
            "The agent's script did not finish: \(status), \(run.errorText.suffix(200))")

        let runName = try await Self.newRun(dataRoot: dataRoot, before: runsBefore)
        let database = dataRoot.appendingPathComponent("aviary.sqlite").path
        let summary = try await Self.checkpointSummary(database: database, run: runName)

        // M4-B-1: complete. `complete` is true only with no incomplete reason, and the guest
        // answered the protocol 2 flush inside its limit, so there is a flush timing and no
        // reason that names the flush.
        let incomplete = summary["incomplete"] as? [Any] ?? []
        let timings = summary["timingsMs"] as? [String: Any] ?? [:]
        checks.expect(
            summary["complete"] as? Bool == true && incomplete.isEmpty
                && timings["flush"] != nil && summary["noChangeSet"] == nil
                && summary["diffFailure"] == nil,
            "M4-B-1", "the run's record shows a complete checkpoint; the flush was answered",
            measured: "\(summary)")

        // M4-B-2: the checkpoint folder.
        let folder = dataRoot.appendingPathComponent("runs/\(runName)/checkpoints/1")
        let clone = (try? RunKit.hashes(of: folder)) ?? [:]
        checks.expect(
            clone["a.txt"] != nil && clone["new.txt"] != nil && clone["deep/er/new2.txt"] != nil
                && clone["keep.txt"] != nil && clone["gone.txt"] == nil,
            "M4-B-2", "checkpoints/1 holds the changed and the new files and not the deleted one",
            measured: "\(clone.keys.sorted())")
        let changed = (try? String(contentsOf: folder.appendingPathComponent("a.txt"))) ?? ""
        checks.expect(
            changed.contains("changed"), "M4-B-2", "the clone's a.txt has the agent's edit",
            measured: changed.trimmingCharacters(in: .whitespacesAndNewlines))

        // M4-B-3: the change set. av-diff never reports a path with a .git part (H7), so the
        // hook shows as no row. The excluded .env may show only as a row that cannot be applied.
        let rows = try Self.changeRows(database: database, run: runName)
        let keyed = Set(
            rows.filter { $0.path != ".env" }.map { "\($0.path)|\($0.kind)" })
        let envRows = rows.filter { $0.path == ".env" }
        checks.expect(
            keyed == Self.expected && envRows.allSatisfy { $0.flags.contains("notAppliable") },
            "M4-B-3", "the change set lists exactly the four changes",
            measured: "\(rows.map { "\($0.path)|\($0.kind)|\($0.flags)" })")
        checks.expect(
            !rows.contains { $0.path.lowercased().contains(".git") }
                && !rows.contains { $0.path == "keep.txt" },
            "M4-B-3", "no row for the untouched file and none for a .git path",
            measured: "\(rows.count) rows")
        checks.expect(
            summary["changeSet"] as? String != nil, "M4-B-3",
            "the run's record names its change set", measured: "\(summary["changeSet"] ?? "none")")

        // M4-B-4: the project.
        let after = try RunKit.hashes(of: session.layout.projectRoot)
        checks.expect(
            after == before, "M4-B-4", "the project is byte-identical after the run",
            measured: "\(before.count) entries before, \(after.count) after")

        // M4-B-5: the timings, measured only. H31 gives no number for a small project.
        checks.expect(
            ["flush", "pause", "clone", "diff"].allSatisfy { timings[$0] != nil }, "M4-B-5",
            "the record holds the four timings",
            measured: "flush \(timings["flush"] ?? "?") ms, pause \(timings["pause"] ?? "?") ms, "
                + "clone \(timings["clone"] ?? "?") ms, diff \(timings["diff"] ?? "?") ms, "
                + "entries \(summary["entries"] ?? "?")")
        try checks.finish()
    }

    /// The run folder that appeared in `runs/` after `before`.
    private static func newRun(dataRoot: URL, before: Set<String>) async throws -> String {
        let runs = dataRoot.appendingPathComponent("runs", isDirectory: true)
        let clock = ContinuousClock()
        let end = clock.now.advanced(by: .seconds(60))
        while clock.now < end {
            if let name = RunKit.names(in: runs).subtracting(before).sorted().first { return name }
            try await Task.sleep(for: .milliseconds(250))
        }
        throw ScenarioFailure("No new run folder appeared in \(runs.path).")
    }

    /// `runs.stats.checkpoint` as a dictionary; waits up to 120 seconds for the daemon to
    /// write it, because the checkpoint runs after the agent exits.
    private static func checkpointSummary(database: String, run: String) async throws
        -> [String: Any]
    {
        let clock = ContinuousClock()
        let end = clock.now.advanced(by: .seconds(120))
        while clock.now < end {
            let text = try runCommand(
                "/usr/bin/sqlite3",
                [
                    "-readonly", database,
                    "SELECT json_extract(stats, '$.checkpoint') FROM runs WHERE id = '\(run)';",
                ]
            ).output.trimmingCharacters(in: .whitespacesAndNewlines)
            if let data = text.data(using: .utf8), !text.isEmpty,
                let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            {
                return object
            }
            try await Task.sleep(for: .seconds(1))
        }
        throw ScenarioFailure("runs.stats.checkpoint of \(run) was not written in 120 seconds.")
    }

    private struct Row {
        let path: String
        let kind: String
        let flags: String
    }

    private static func changeRows(database: String, run: String) throws -> [Row] {
        let text = try runCommand(
            "/usr/bin/sqlite3",
            [
                "-readonly", "-separator", "\t", database,
                "SELECT c.path, c.kind, coalesce(c.flags, '') FROM changes c JOIN changesets s "
                    + "ON s.id = c.changesetId WHERE s.runId = '\(run)' ORDER BY c.path;",
            ]
        ).output
        return text.split(whereSeparator: \.isNewline).compactMap { line in
            let parts = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard parts.count == 3 else { return nil }
            return Row(path: String(parts[0]), kind: String(parts[1]), flags: String(parts[2]))
        }
    }
}
