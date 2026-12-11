import AviaryKit
import Foundation

// Next version plan, stage E7. One run with the default (copy) workspace. The agent is a bash that
// reads commands from standard input. The scenario changes the project on the Mac and reads the
// workspace in the guest; the conflict list comes from the run's `mac-copy-changed` notices over
// XPC. Everything happens in the scenario's own root, never in the real `~/.aviary`.

/// `e7-mac-sync`: a Mac change reaches the VM, a change on both sides is a conflict, the Mac's
/// version can be taken, and apply still works afterwards.
struct MacSyncScenario: HostScenario {
    let info = ScenarioInfo(
        name: "e7-mac-sync", task: 0, boots: true,
        summary: "A file changed on the Mac reaches the VM; a change on both sides is a "
            + "conflict; the Mac's version can be taken; apply still works (stage E7)",
        steps: RunKit.steps + [
            "Plant notes.txt (\"one\") in the project and start a run with a bash agent",
            "Mac: write \"two\" to notes.txt; the guest reads \"two\" within 5 s (polled)",
            "Guest writes \"guest\" and the Mac writes \"mac\" to notes.txt; the run's notices "
                + "list notes.txt as a conflict",
            "The guest still reads \"guest\"",
            "takeMacVersion for notes.txt; the guest reads \"mac\"",
            "Guest creates new.txt; stop the run; apply; the project on the Mac has new.txt",
            RunKit.end,
        ],
        downloads: "none beyond the images", vmBoots: "1 run after the setup")

    private static let syncLimit = Duration.seconds(5)
    private static let conflictLimit = Duration.seconds(150)

    func runHosted(_ host: HostContext) async throws {
        let session = try await HostSession.open(host: host, agent: .bash, warmUp: ["-c", "true"])
        defer { session.closeNow() }
        let checks = Checks(log: host.log)
        let root = session.layout.projectRoot
        let notes = root.appendingPathComponent("notes.txt")
        try session.resetProject([("notes.txt", "one\n")])
        let dataRoot = session.layout.dataRoot
        let daemon = ApplyKit.connect(session)
        defer { daemon.close() }

        // 1. The run.
        let runsBefore = RunKit.names(in: dataRoot.appendingPathComponent("runs"))
        let loop = "while IFS= read -r cmd; do eval \"$cmd\"; done"
        let run = try session.spawn(
            ["run", "--wait-image", "--no-banner", "--", "-c", loop], mode: .pipes)
        let mark = run.bytes.count
        run.send("echo START:$(cat notes.txt)\n")
        _ = try await run.wait(for: "START:", after: mark, timeout: RunKit.promptLimit)
        let runName = try await ApplyKit.newRun(dataRoot: dataRoot, before: runsBefore)

        // 2. A Mac change reaches the guest within 5 seconds.
        try Data("two\n".utf8).write(to: notes)
        let began = ContinuousClock.now
        var seen = ""
        while ContinuousClock.now - began < Self.syncLimit {
            seen = try await Self.read(run, "notes.txt")
            if seen == "two" { break }
            try await Task.sleep(for: .milliseconds(250))
        }
        let ms = Int((ContinuousClock.now - began) / .milliseconds(1))
        checks.expect(
            seen == "two", "E7-1", "a Mac change is read in the guest within 5 s",
            measured: "guest read \"\(seen)\" after \(ms) ms")

        // 3. A change on both sides is a conflict.
        _ = try await Self.read(run, "notes.txt", writing: "guest")
        try Data("mac\n".utf8).write(to: notes)
        var conflict: String?
        let waitStart = ContinuousClock.now
        while ContinuousClock.now - waitStart < Self.conflictLimit {
            conflict = await Self.conflicts(daemon, run: runName).first {
                $0.hasSuffix("/notes.txt")
            }
            if conflict != nil { break }
            try await Task.sleep(for: .milliseconds(250))
        }
        checks.expect(
            conflict != nil, "E7-2", "the run's conflict list holds notes.txt",
            measured: conflict ?? "no conflict in \(Self.conflictLimit)")

        // 4. A conflict never overwrites the VM's file.
        let kept = try await Self.read(run, "notes.txt")
        checks.expect(
            kept == "guest", "E7-3", "the guest still reads its own version",
            measured: "guest read \"\(kept)\"")

        // 5. Take the Mac's version.
        var tookText = "no conflict path to take"
        if let conflict {
            do {
                let done = try await daemon.takeMacVersion(
                    TakeMacVersionRequest(runId: runName, path: conflict))
                tookText = "took \(done.path)"
            } catch {
                tookText = "refused: \(error)"
            }
        }
        var taken = ""
        let takeStart = ContinuousClock.now
        while ContinuousClock.now - takeStart < Self.syncLimit {
            taken = try await Self.read(run, "notes.txt")
            if taken == "mac" { break }
            try await Task.sleep(for: .milliseconds(250))
        }
        checks.expect(
            taken == "mac", "E7-4", "after takeMacVersion the guest reads the Mac's version",
            measured: "\(tookText); guest read \"\(taken)\"")

        // 6. A new file in the guest, stop, apply.
        run.send("echo fresh > new.txt; sync; echo NEW-OK\n")
        _ = try await run.wait(
            for: "NEW-OK", after: run.bytes.count - 1, timeout: RunKit.promptLimit)
        run.closeInput()
        let status = try await run.waitForExit(timeout: RunKit.exitLimit)
        print("  guest shell ended: \(status)")
        let found = try await ApplyKit.waitForChangeSet(daemon, run: runName)
        let listed = try await ApplyKit.allRows(
            daemon, run: runName, changeSet: found.changeSet.id)
        let paths = listed.rows.map(\.change.path)
        checks.expect(
            paths.contains("new.txt"), "E7-5", "the change set holds new.txt",
            measured: "\(paths)")
        let applied = await ApplyKit.apply(
            daemon, run: runName, changeSet: found.changeSet.id, selections: ["new.txt"])
        let there =
            (try? String(contentsOf: root.appendingPathComponent("new.txt"), encoding: .utf8))
        checks.expect(
            applied.result?.status == .applied && there == "fresh\n", "E7-6",
            "apply puts new.txt in the project on the Mac",
            measured: "\(applied.text); new.txt \(there.map { "\"\($0)\"" } ?? "missing")")
        try checks.finish()
    }

    /// The paths changed on both sides, from the run's newest notice. A failed read gives none.
    private static func conflicts(_ daemon: DaemonConnection, run: String) async -> [String] {
        let request = EventsRequest(
            runId: run, limit: EventsRequest.maxLimit, kinds: [.system],
            tail: EventsRequest.maxTail)
        guard let page = try? await daemon.events(request) else { return [] }
        return MacCopyChange.notices(in: page.events).last?.conflicts ?? []
    }

    /// `cat` of a workspace file in the guest, trimmed. With `writing`, the guest first writes it.
    private static func read(_ run: DrivenProgram, _ file: String, writing: String? = nil)
        async throws -> String
    {
        let mark = run.bytes.count
        let write = writing.map { "echo \($0) > \(file); " } ?? ""
        run.send("\(write)echo CAT:$(cat \(file) 2>/dev/null)\n")
        let hit = try await run.wait(for: "CAT:", after: mark, timeout: RunKit.promptLimit)
        let end = try await run.wait(for: "\n", after: hit, timeout: .seconds(10))
        return String(run.text(after: hit).prefix(end - hit))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
