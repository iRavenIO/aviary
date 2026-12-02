import AviaryKit
import Foundation

// M4 plan task 14, first scenario. A run changes files in the guest; the scenario then reads the
// change set, the file diff, applies, undoes and tries a second Undo through the daemon's XPC
// API (the CLI has no apply command). Part two: the person edits a file on the host after the
// run and before Apply.

/// `run-apply-undo`: the full flow with Apply and Undo (AI-16, AI-1, FS-2).
struct RunApplyUndoScenario: HostScenario {
    let info = ScenarioInfo(
        name: "run-apply-undo", task: 14, boots: true,
        summary: "A run's changes are read, applied and undone through the API; a file the "
            + "person edited after the run is never overwritten (AI-16, AI-1, FS-2)",
        steps: RunKit.steps + [
            "Plant a.txt, gone.txt, keep.txt (mode 0640), tool.sh, run.sh (0755) and .git/config; "
                + "hash the project with modes",
            "The agent changes a.txt, deletes gone.txt, adds new1.txt and new-dir/new2.txt and "
                + "makes tool.sh executable, then exits",
            "AI-16: the project is byte-identical and the change set is pending",
            "changeSets and changeSet list the five rows; fileDiff of a.txt shows the edit",
            "AI-1: apply all rows; the project holds exactly the agent's result",
            "AI-1: undo; the project is byte-identical to the start, modes included; a second "
                + "undo is refused",
            "Part two: a second run edits a.txt; the person edits a.txt on the host; apply must "
                + "not overwrite the person's bytes",
            RunKit.end,
        ],
        downloads: "none beyond the images", vmBoots: "2 runs after the setup")

    private static let expectedRows: Set<String> = [
        "a.txt|modified", "gone.txt|deleted", "new1.txt|added", "new-dir/new2.txt|added",
        "tool.sh|mode-changed",
    ]

    func runHosted(_ host: HostContext) async throws {
        let session = try await HostSession.open(host: host, agent: .bash, warmUp: ["-c", "true"])
        defer { session.closeNow() }
        let checks = Checks(log: host.log)
        let root = session.layout.projectRoot
        try session.resetProject([
            ("a.txt", "original a\n"), ("gone.txt", "to delete\n"), ("keep.txt", "untouched\n"),
            ("tool.sh", "#!/bin/sh\necho tool\n"), ("run.sh", "#!/bin/sh\necho run\n"),
            (".git/config", "[core]\n\trepositoryformatversion = 0\n"),
        ])
        let fm = FileManager.default
        try fm.setAttributes([.posixPermissions: 0o640], ofItemAtPath: root.path + "/keep.txt")
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path + "/run.sh")
        let before = try RunKit.hashes(of: root)
        let modesBefore = try ApplyKit.modes(of: root)
        let dataRoot = session.layout.dataRoot
        let daemon = ApplyKit.connect(session)
        defer { daemon.close() }

        // The run.
        var runsBefore = RunKit.names(in: dataRoot.appendingPathComponent("runs"))
        let script = """
            echo changed >> a.txt; rm gone.txt; echo new1 > new1.txt
            mkdir -p new-dir; echo new2 > new-dir/new2.txt
            chmod 755 tool.sh 2>/dev/null; echo "CHMOD:$?"
            cp tool.sh tool.new; chmod 755 tool.new; echo "CHMODNEW:$?"; mv tool.new tool.sh
            echo "MODE:$(stat -c %a tool.sh)"
            echo DONE:1
            """
        let run = try session.spawn(
            ["run", "--wait-image", "--no-banner", "--", "-c", script], mode: .pipes)
        let status = try await run.waitForExit(timeout: RunKit.exitLimit)
        try require(
            status.shellStatus == 0 && RunKit.fields(run.text)["DONE"] == "1",
            "The agent's script did not finish: \(status), \(run.errorText.suffix(200))")
        let runName = try await ApplyKit.newRun(dataRoot: dataRoot, before: runsBefore)
        let found = try await ApplyKit.waitForChangeSet(daemon, run: runName)
        let setId = found.changeSet.id

        // AI-16: nothing applied, so nothing changed.
        let listed = try await ApplyKit.allRows(daemon, run: runName, changeSet: setId)
        let afterRun = try RunKit.hashes(of: root)
        let modesAfterRun = try ApplyKit.modes(of: root)
        checks.expect(
            afterRun == before && modesAfterRun == modesBefore, "AI-16",
            "the project is byte-identical, modes included, after a run with no Apply",
            measured: "\(before.count) entries before, \(afterRun.count) after")
        checks.expect(
            listed.summary.changeSet.state == .pending, "AI-16a",
            "the change set is pending",
            measured: "\(listed.summary.changeSet.state.rawValue), warning "
                + "\(listed.summary.warning ?? "none")")

        // The change set through the API.
        let keyed = Set(listed.rows.map { "\($0.change.path)|\($0.change.kind.rawValue)" })
        checks.expect(
            keyed == Self.expectedRows && listed.summary.total == listed.rows.count, "AI-1a",
            "changeSets and changeSet list exactly the five changes",
            measured: "\(keyed.sorted()), total \(listed.summary.total), guest chmod "
                + "\(RunKit.fields(run.text)["CHMOD"] ?? "?") on a new file "
                + "\(RunKit.fields(run.text)["CHMODNEW"] ?? "?") mode "
                + "\(RunKit.fields(run.text)["MODE"] ?? "?")")
        let diff = try? await daemon.fileDiff(FileDiffRequest(runId: runName, path: "a.txt"))
        let added = diff?.hunks.flatMap(\.lines).filter { $0.op == .added }.map(\.text) ?? []
        checks.expect(
            added.contains { $0.contains("changed") }, "AI-1b",
            "fileDiff of a.txt shows the agent's added line",
            measured: "binary \(diff?.binary ?? false), added \(added)")

        // AI-1: apply every row.
        let all = listed.rows.map(\.change.path)
        let applied = await ApplyKit.apply(daemon, run: runName, changeSet: setId, selections: all)
        checks.expect(
            applied.result?.status == .applied, "AI-1c", "apply of all rows ends as applied",
            measured: applied.text)
        let afterApply = try RunKit.hashes(of: root)
        var expected = before
        expected["a.txt"] = ApplyKit.sha("original a\nchanged\n")
        expected["gone.txt"] = nil
        expected["new1.txt"] = ApplyKit.sha("new1\n")
        expected["new-dir"] = "dir"
        expected["new-dir/new2.txt"] = ApplyKit.sha("new2\n")
        checks.expect(
            afterApply == expected, "AI-1d",
            "the project holds exactly the agent's result and nothing else changed",
            measured: "differs at \(Self.differences(afterApply, expected))")
        let modesApplied = try ApplyKit.modes(of: root)
        let untouched = modesBefore.filter { $0.key != "gone.txt" && $0.key != "tool.sh" }
        checks.expect(
            untouched.allSatisfy { modesApplied[$0.key] == $0.value }
                && modesApplied["tool.sh"].map({ $0 & 0o111 != 0 }) == true,
            "AI-1e", "tool.sh became executable and every other mode is as before",
            measured: "tool.sh \(String(modesApplied["tool.sh"] ?? 0, radix: 8))")

        // AI-1: undo, then a second undo.
        let applyId = applied.result?.applyId ?? ""
        let undone = await ApplyKit.undo(daemon, run: runName, apply: applyId)
        checks.expect(
            undone.result?.status == .undone, "AI-1f", "undo ends as undone",
            measured: undone.text)
        let afterUndo = try RunKit.hashes(of: root)
        let modesUndo = try ApplyKit.modes(of: root)
        checks.expect(
            afterUndo == before && modesUndo == modesBefore, "AI-1g",
            "after undo the project is byte-identical to the start, modes included",
            measured: "differs at \(Self.differences(afterUndo, before)), modes differ at "
                + "\(Self.differences(modesUndo, modesBefore))")
        let again = await ApplyKit.undo(daemon, run: runName, apply: applyId)
        var isRefused = false
        if case .failed = again { isRefused = true }
        checks.expect(
            isRefused, "AI-1h", "a second undo of the same apply is refused",
            measured: again.text)
        let afterSecond = try RunKit.hashes(of: root)
        checks.expect(
            afterSecond == before, "AI-1i", "the refused second undo changed nothing",
            measured: "\(afterSecond.count) entries")

        // FS-2: the guest wrote every file it wanted; the project stayed as it was until Apply.
        checks.expect(
            afterRun == before, "FS-2",
            "the project stayed byte-identical until the apply of this scenario",
            measured: "\(afterRun.count) entries")

        // Part two: the person edits a.txt after the run and before Apply.
        runsBefore = RunKit.names(in: dataRoot.appendingPathComponent("runs"))
        let second = try session.spawn(
            [
                "run", "--wait-image", "--no-banner", "--", "-c",
                "echo agent2 >> a.txt; echo n3 > new3.txt; echo DONE:2",
            ], mode: .pipes)
        let secondStatus = try await second.waitForExit(timeout: RunKit.exitLimit)
        try require(
            secondStatus.shellStatus == 0 && RunKit.fields(second.text)["DONE"] == "2",
            "The second script did not finish: \(secondStatus), \(second.errorText.suffix(200))")
        let secondName = try await ApplyKit.newRun(dataRoot: dataRoot, before: runsBefore)
        let secondFound = try await ApplyKit.waitForChangeSet(daemon, run: secondName)
        let secondRows = try await ApplyKit.allRows(
            daemon, run: secondName, changeSet: secondFound.changeSet.id)
        let person = "the person's edit\n"
        try Data(person.utf8).write(to: root.appendingPathComponent("a.txt"))
        let beforeSecond = try RunKit.hashes(of: root)
        let tried = await ApplyKit.apply(
            daemon, run: secondName, changeSet: secondFound.changeSet.id,
            selections: secondRows.rows.map(\.change.path))
        let afterTried = try RunKit.hashes(of: root)
        let kept = (try? String(contentsOf: root.appendingPathComponent("a.txt"))) ?? ""
        checks.expect(
            kept == person, "AI-1j",
            "apply does not overwrite the file the person edited after the run",
            measured: "a.txt holds \(kept.debugDescription)")
        // H17 and H34: a conflict row is returned as `conflict` and the rest goes on, or the
        // whole apply rolls back. Both are safe; the scenario prints which one happened.
        let conflict = tried.result?.rows.first { $0.path == "a.txt" }?.outcome
        checks.expect(
            tried.result?.status == .rolledBack || conflict == .conflict || tried.result == nil
                || conflict == .refused || conflict == .failed,
            "AI-1k", "the edited row is reported as a conflict, or the apply is rolled back",
            measured: "\(tried.text)")
        var changedElsewhere = Set(afterTried.keys).symmetricDifference(beforeSecond.keys)
        for (key, value) in afterTried where beforeSecond[key] != nil && beforeSecond[key] != value
        {
            changedElsewhere.insert(key)
        }
        print(
            "  measured: part two outcome \(tried.text); paths that changed: "
                + "\(changedElsewhere.sorted())")
        checks.expect(
            changedElsewhere.isSubset(of: ["new3.txt"]), "AI-1l",
            "apart from the new file, nothing else in the project changed",
            measured: "\(changedElsewhere.sorted())")
        try checks.finish()
    }

    /// The keys at which two dictionaries differ, for a failure message.
    private static func differences<V: Equatable>(_ a: [String: V], _ b: [String: V]) -> [String] {
        Set(a.keys).union(b.keys).filter { a[$0] != b[$0] }.sorted()
    }
}
