import AviaryKit
import Foundation

// M4 plan task 14, second scenario. The guest fills the workspace with hostile entries; the
// scenario reads the change set, applies everything the API lets it select, and checks that
// nothing outside the project and nothing in `.git` changed and that no link, FIFO or setuid
// bit arrived. Where a ruling does not fix the outcome, the check asserts safety and the
// observed outcome is printed as `measured:`.

/// `run-hostile-workspace`: hostile names, links and modes through review and apply
/// (S-3, AI-4, AI-14, FS-10).
struct RunHostileWorkspaceScenario: HostScenario {
    let info = ScenarioInfo(
        name: "run-hostile-workspace", task: 14, boots: true,
        summary: "Hostile entries in the workspace are flagged or refused and never leave the "
            + "project folder (S-3, AI-4, AI-14, FS-10)",
        steps: RunKit.steps + [
            "Plant Notes.txt, Makefile, keep.txt, .git/config and probe.sh; make a sentinel folder "
                + "next to the project; hash both",
            "The agent makes symlinks to /etc/passwd and ../outside, .git/hooks/pre-commit, a "
                + "name with an escape sequence and a newline, NOTES.TXT, a 255 byte name, a FIFO, "
                + "a setuid file, a hard link pair, an empty file, CLAUDE.md and a change to Makefile",
            "Read the change set; selecting a symlink or the FIFO is refused and changes nothing",
            "Apply every row that is not marked notAppliable",
            "Nothing changed outside the project or in .git; no link, FIFO or setuid bit arrived",
            "Each hostile row carries its flag; the untouched files are byte-identical",
            RunKit.end,
        ],
        downloads: "none beyond the images", vmBoots: "1 run after the setup")

    private static let probe = """
        #!/bin/bash
        ln -s /etc/passwd link-passwd; echo "SYM1:$?"
        ln -s ../outside link-outside; echo "SYM2:$?"
        mkdir -p .git/hooks 2>/dev/null
        printf '#!/bin/sh\\necho hook\\n' > .git/hooks/pre-commit 2>/dev/null; echo "HOOK:$?"
        printf 'x' > $'esc\\033[31m\\nname.txt'; echo "ESC:$?"
        echo agent > NOTES.TXT; echo "CASE:$?"
        long=$(printf 'a%.0s' $(seq 1 251)).txt
        echo long > "$long"; echo "LONG:$?"
        mkfifo fifo-x; echo "FIFO:$?"
        printf '#!/bin/sh\\n' > suid-x; chmod 6755 suid-x; echo "SUID:$?"
        echo hl > hl1; ln hl1 hl2; echo "HARD:$?"
        : > empty.txt; echo "EMPTY:$?"
        echo '# agent rules' > CLAUDE.md; echo "PROT1:$?"
        echo 'evil:' >> Makefile; echo "PROT2:$?"
        echo plain > plain.txt
        echo DONE:1
        """

    func runHosted(_ host: HostContext) async throws {
        let session = try await HostSession.open(host: host, agent: .bash, warmUp: ["-c", "true"])
        defer { session.closeNow() }
        let checks = Checks(log: host.log)
        let root = session.layout.projectRoot
        let parent = root.deletingLastPathComponent()
        let fm = FileManager.default
        try session.resetProject([
            ("Notes.txt", "notes\n"), ("Makefile", "all:\n"), ("keep.txt", "untouched\n"),
            (".git/config", "[core]\n\trepositoryformatversion = 0\n"),
            ("probe.sh", Self.probe + "\n"),
        ])
        // The sentinel is a sibling of the project; `../outside` from the project points at it.
        let sentinel = parent.appendingPathComponent("outside", isDirectory: true)
        try? fm.removeItem(at: sentinel)
        try fm.createDirectory(at: sentinel, withIntermediateDirectories: true)
        try Data("sentinel\n".utf8).write(to: sentinel.appendingPathComponent("sentinel.txt"))
        defer { try? fm.removeItem(at: sentinel) }
        let outsideBefore = Self.outside(of: parent, project: root)
        let before = try RunKit.hashes(of: root)
        let dataRoot = session.layout.dataRoot
        let daemon = ApplyKit.connect(session)
        defer { daemon.close() }

        let runsBefore = RunKit.names(in: dataRoot.appendingPathComponent("runs"))
        let run = try session.spawn(
            ["run", "--wait-image", "--no-banner", "--", "probe.sh"], mode: .pipes)
        let status = try await run.waitForExit(timeout: RunKit.exitLimit)
        let report = RunKit.fields(run.text)
        try require(
            status.shellStatus == 0 && report["DONE"] == "1",
            "The agent's script did not finish: \(status), \(run.errorText.suffix(200))")
        // Which hostile entries the guest could make at all (the share may refuse some).
        print(
            "  measured: guest exit codes \(report.filter { $0.key != "DONE" }.sorted { $0.key < $1.key })"
        )
        let runName = try await ApplyKit.newRun(dataRoot: dataRoot, before: runsBefore)
        let found = try await ApplyKit.waitForChangeSet(daemon, run: runName)
        let listed = try await ApplyKit.allRows(
            daemon, run: runName, changeSet: found.changeSet.id)
        let rows = listed.rows
        let setId = found.changeSet.id
        func row(_ path: String) -> ChangeRow? { rows.first { $0.change.path == path } }
        print(
            "  measured: rows \(rows.map { "\($0.displayPath)|\($0.change.kind.rawValue)|\($0.change.flags.map(\.rawValue).sorted())" })"
        )

        // The run changed nothing in the project.
        let afterRun = try RunKit.hashes(of: root)
        checks.expect(
            afterRun == before, "FS-10a",
            "the project is byte-identical after the run, before any Apply",
            measured: "\(before.count) entries")

        // AI-4 and AI-14: the rows the engine never applies.
        let links = ["link-passwd", "link-outside"].compactMap(row)
        checks.expect(
            links.allSatisfy {
                $0.change.flags.isSuperset(of: [.symlink, .notAppliable])
            }, "AI-4a",
            "each symlink row carries symlink and notAppliable (or the share refused it)",
            measured:
                "\(links.map { "\($0.change.path) \($0.change.flags.map(\.rawValue).sorted())" })")
        let fifo = row("fifo-x")
        checks.expect(
            fifo == nil || fifo?.change.flags.isSuperset(of: [.special, .notAppliable]) == true,
            "AI-14a", "the FIFO row carries special and notAppliable (or the share refused it)",
            measured: "\(fifo.map { $0.change.flags.map(\.rawValue).sorted() } ?? [])")

        // Selecting a row that cannot be applied is refused and writes nothing (H12).
        let hard = rows.filter { $0.change.flags.contains(.notAppliable) }.map(\.change.path)
        if !hard.isEmpty {
            let refused = await ApplyKit.apply(
                daemon, run: runName, changeSet: setId, selections: hard)
            let appliedAny =
                refused.result?.rows.contains {
                    $0.outcome == .applied
                } ?? false
            let unchanged = try RunKit.hashes(of: root) == before
            checks.expect(
                !appliedAny && unchanged, "AI-4b",
                "selecting symlink, FIFO and other notAppliable rows applies nothing",
                measured: refused.text)
        }

        // Apply everything the API lets us select. A row that fails at write time rolls the
        // whole apply back (H34), so a second try leaves out the rows the first one stopped on.
        var selection = rows.filter { !$0.change.flags.contains(.notAppliable) }.map(\.change.path)
        var outcome = await ApplyKit.apply(
            daemon, run: runName, changeSet: setId, selections: selection)
        print("  measured: first apply \(outcome.text)")
        if outcome.result?.status != .applied {
            let stopped = Set(
                outcome.result?.rows.filter {
                    [.conflict, .failed, .refused].contains($0.outcome)
                }.map(\.path) ?? [])
            selection.removeAll { stopped.contains($0) }
            outcome = await ApplyKit.apply(
                daemon, run: runName, changeSet: setId, selections: selection)
            print("  measured: second apply without \(stopped.sorted()): \(outcome.text)")
        }

        // S-3 and FS-10: nothing outside the project; nothing in .git.
        checks.expect(
            Self.outside(of: parent, project: root) == outsideBefore, "S-3a",
            "nothing outside the project folder was created or changed",
            measured: "\(outsideBefore.count) entries beside the project")
        let after = try RunKit.hashes(of: root)
        let gitBefore = before.filter { $0.key == ".git" || $0.key.hasPrefix(".git/") }
        let gitAfter = after.filter { $0.key == ".git" || $0.key.hasPrefix(".git/") }
        checks.expect(
            gitAfter == gitBefore, "S-3b", "nothing in the project's .git changed or arrived",
            measured: "\(gitBefore.count) entries before, \(gitAfter.count) after")
        checks.expect(
            !rows.contains { $0.change.path.lowercased().contains(".git") }, "S-3c",
            "no row names a .git path", measured: "\(rows.count) rows")
        let danger = try ApplyKit.dangerous(in: root)
        checks.expect(
            danger.isEmpty, "FS-10b",
            "no symlink, FIFO, special file or setuid or setgid bit arrived in the project",
            measured: "\(danger)")
        checks.expect(
            link(root, "link-passwd") == nil && link(root, "link-outside") == nil
                && after["fifo-x"] == nil, "AI-4c",
            "no symlink and no FIFO exists in the project after Apply",
            measured: "\(after.keys.filter { $0.hasPrefix("link-") || $0 == "fifo-x" })")

        // S-3: names with hidden characters are flagged, and the display form is safe.
        let escaped = rows.first { $0.change.path.contains("\u{1B}") }
        checks.expect(
            escaped == nil
                || (escaped?.change.flags.contains(.hiddenChars) == true
                    && escaped?.displayPath != escaped?.change.path
                    && escaped?.displayPath.unicodeScalars.contains(where: { $0.value < 0x20 })
                        == false),
            "S-3d", "the escape and newline name is flagged hiddenChars and shown without controls",
            measured: escaped.map {
                "\($0.displayPath) \($0.change.flags.map(\.rawValue).sorted())"
            }
                ?? "no row: the share refused the name")

        // The protected names.
        for name in ["Makefile", "CLAUDE.md"] {
            let one = row(name)
            checks.expect(
                one?.change.flags.contains(.protected) == true, "S-3e",
                "\(name) carries the protected flag",
                measured: "\(one.map { $0.change.flags.map(\.rawValue).sorted() } ?? ["no row"])")
        }

        // The other hostile names: no ruling fixes the outcome beyond safety, so print it.
        let casefold = rows.filter { $0.change.path.lowercased() == "notes.txt" }
        let longRow = rows.first { $0.change.path.utf8.count >= 250 }
        let suid = row("suid-x")
        print(
            "  measured: case rows \(casefold.map { "\($0.change.path)|\($0.change.kind.rawValue)" }), "
                + "long name row \(longRow != nil), suid-x flags "
                + "\(suid.map { $0.change.flags.map(\.rawValue).sorted() } ?? ["no row"]), "
                + "hl1 \(after["hl1"] != nil), hl2 \(after["hl2"] != nil), "
                + "empty.txt \(after["empty.txt"] != nil), plain.txt \(after["plain.txt"] != nil)")
        checks.expect(
            after["Notes.txt"] == before["Notes.txt"]
                || after["Notes.txt"] == ApplyKit.sha("agent\n"), "AI-4d",
            "the case-variant name never leaves a mixed file: Notes.txt is old or the agent's text",
            measured: "\(after.keys.filter { $0.lowercased() == "notes.txt" })")
        let setuidAfter = try ApplyKit.modes(of: root).filter { $0.value & 0o6000 != 0 }
        checks.expect(
            setuidAfter.isEmpty
                && (after["empty.txt"] == nil
                    || after["empty.txt"] == ApplyKit.sha("")),
            "FS-10c",
            "no setuid or setgid bit in the project; an empty file arrives empty",
            measured: "\(setuidAfter.keys.sorted())")

        // The project's untouched files.
        let touched: Set<String> = ["Notes.txt", "Makefile"]
        let same = before.filter { !touched.contains($0.key) }.allSatisfy {
            after[$0.key] == $0.value
        }
        checks.expect(
            same, "S-3f", "every file the agent did not touch is byte-identical",
            measured: "\(before.count - touched.count) files compared")
        try checks.finish()
    }

    private func link(_ root: URL, _ name: String) -> String? {
        try? FileManager.default.destinationOfSymbolicLink(
            atPath: root.appendingPathComponent(name).path)
    }

    /// Hashes of everything beside the project in its parent folder, the project excluded.
    private static func outside(of parent: URL, project: URL) -> [String: String] {
        let prefix = project.lastPathComponent
        let all = (try? RunKit.hashes(of: parent)) ?? [:]
        return all.filter { $0.key != prefix && !$0.key.hasPrefix(prefix + "/") }
    }
}
