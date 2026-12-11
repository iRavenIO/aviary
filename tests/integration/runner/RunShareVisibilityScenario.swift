import Darwin
import Foundation

// Next version plan, spike SE-1. One run with the default (copy) workspace. The agent is a bash
// that reads commands from standard input, so the scenario can change files in the run's share
// folder on the host (`vms/<vm-id>/share/workspace`, inside the scenario root) between guest
// steps. It prints a table of what the guest saw and how fast.

/// `se1-share-visibility`: does the guest see host changes in the share at once?
struct ShareVisibilityScenario: HostScenario {
    let info = ScenarioInfo(
        name: "se1-share-visibility", task: 0, boots: true,
        summary: "Host changes in the share reach the guest: in place, new file, rename (SE-1)",
        steps: RunKit.steps + [
            "In the guest: write probe/open.txt (\"v1\") and keep a descriptor open on it",
            "Host: overwrite probe/open.txt in place with \"v2\"; the guest polls up to 5 s by "
                + "path and through the open descriptor",
            "Host: create probe/new.txt; the guest polls for it",
            "Host: write probe/.tmp and rename it over probe/open.txt (\"v3\"); the guest polls",
            "Print the table; pass when the by-path, new file and rename cases are seen in 5 s",
            RunKit.end,
        ],
        downloads: "none beyond the images", vmBoots: "1 run after the setup")

    private static let limitMs = 5000

    private struct Row {
        let name: String
        let seen: Bool
        let ms: Int
        let required: Bool
    }

    func runHosted(_ host: HostContext) async throws {
        let session = try await HostSession.open(host: host, agent: .bash, warmUp: ["-c", "true"])
        defer { session.closeNow() }
        let checks = Checks(log: host.log)
        let vms = session.layout.dataRoot.appendingPathComponent("vms")

        // The agent runs the lines it reads from standard input in one shell, so the open
        // descriptor lives as long as the run.
        let loop = "while IFS= read -r cmd; do eval \"$cmd\"; done"
        let run = try session.spawn(
            ["run", "--wait-image", "--no-banner", "--", "-c", loop], mode: .pipes)

        // poll NAME FILE WANT: prints START-NAME, then SEEN-NAME:yes or :no within 5 s.
        run.send(
            "poll() { n=$1; f=$2; w=$3; echo START-$n; "
                + "end=$(( $(date +%s%N) / 1000000 + \(Self.limitMs) )); "
                + "while [ $(( $(date +%s%N) / 1000000 )) -lt $end ]; do "
                + "if [ \"$(cat \"$f\" 2>/dev/null)\" = \"$w\" ]; then echo SEEN-$n:yes; return; fi; "
                + "sleep 0.005; done; echo SEEN-$n:no; }\n")
        run.send("mkdir -p probe; echo v1 > probe/open.txt; exec 3<probe/open.txt; echo SETUP-OK\n")
        try await run.wait(for: "SETUP-OK", timeout: RunKit.promptLimit, what: "Guest setup")

        let hostFile = try await Self.findShare(vms: vms)
        let probe = hostFile.deletingLastPathComponent()
        let hostOpen = hostFile
        var rows: [Row] = []

        /// Starts a guest poll, changes the host with `change`, and times the answer.
        func probeCase(
            _ name: String, file: String, want: String, required: Bool,
            change: () throws -> Void
        ) async throws {
            var mark = run.bytes.count
            run.send("poll \(name) \(file) \(want)\n")
            mark = try await run.wait(
                for: "START-\(name)", after: mark, timeout: RunKit.promptLimit)
            try await Task.sleep(for: .milliseconds(200))
            let began = ContinuousClock.now
            try change()
            let after = try await run.wait(
                for: "SEEN-\(name):", after: mark, timeout: .seconds(Self.limitMs / 1000 + 30))
            let end = try await run.wait(for: "\n", after: after, timeout: .seconds(10))
            let ms = Int((ContinuousClock.now - began) / .milliseconds(1))
            let answer = String(run.text(after: after).prefix(end - after))
            rows.append(
                Row(
                    name: name, seen: answer.hasPrefix("yes"), ms: ms, required: required))
        }

        try await probeCase(
            "inplace-by-path", file: "probe/open.txt", want: "v2", required: true
        ) { try Self.overwrite(hostOpen, "v2\n") }
        // The host file is already "v2", so this one measures the open descriptor's inode only.
        try await probeCase(
            "inplace-open-fd", file: "/proc/self/fd/3", want: "v2", required: false
        ) {}
        try await probeCase(
            "new-file", file: "probe/new.txt", want: "new", required: true
        ) { try Data("new\n".utf8).write(to: probe.appendingPathComponent("new.txt")) }
        try await probeCase(
            "rename-by-path", file: "probe/open.txt", want: "v3", required: true
        ) {
            let tmp = probe.appendingPathComponent(".tmp")
            try Data("v3\n".utf8).write(to: tmp)
            try Self.rename(tmp, to: hostOpen)
        }
        // After the rename the old descriptor still names the old file: information only.
        let mark = run.bytes.count
        run.send("echo FD-AFTER:$(cat /proc/self/fd/3); echo END-OK\n")
        let fdAfter = try await run.wait(for: "END-OK", after: mark, timeout: RunKit.promptLimit)
        let fdText = RunKit.fields(run.text(after: mark))["FD-AFTER"] ?? "?"
        _ = fdAfter

        run.closeInput()
        let status = try await run.waitForExit(timeout: RunKit.exitLimit)
        print("  guest shell ended: \(status)")

        print("\n  case                 seen   ms")
        for row in rows {
            let name = row.name.padding(toLength: 20, withPad: " ", startingAt: 0)
            let note = row.required ? "" : "  (info)"
            print("  \(name) \(row.seen ? "yes " : "no  ") \(row.ms)\(note)")
        }
        print("  open descriptor after the rename reads: \"\(fdText)\" (old file is \"v2\")\n")

        for row in rows {
            let detail = "\(row.seen ? "seen" : "not seen") after \(row.ms) ms"
            if row.required {
                checks.expect(
                    row.seen && row.ms <= Self.limitMs + 500, "SE-1", "\(row.name) is seen in 5 s",
                    measured: detail)
            } else {
                print("  info SE-1: \(row.name): \(detail)")
            }
        }
        try checks.finish()
    }

    /// The host side of the run's share: `vms/<vm-id>/share/workspace/probe/open.txt`.
    private static func findShare(vms: URL) async throws -> URL {
        let fm = FileManager.default
        let clock = ContinuousClock()
        let end = clock.now.advanced(by: .seconds(60))
        while clock.now < end {
            for vm in (try? fm.contentsOfDirectory(atPath: vms.path)) ?? [] {
                let file = vms.appendingPathComponent(vm)
                    .appendingPathComponent("share/workspace/probe/open.txt")
                if fm.fileExists(atPath: file.path) { return file }
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw ScenarioFailure("The guest's probe/open.txt never appeared under \(vms.path).")
    }

    /// Writes into the existing file without replacing it (same inode, no truncation).
    private static func overwrite(_ url: URL, _ text: String) throws {
        let fd = open(url.path, O_WRONLY)
        guard fd >= 0 else { throw ScenarioFailure("open \(url.path): errno \(errno)") }
        defer { close(fd) }
        let bytes = Array(text.utf8)
        guard write(fd, bytes, bytes.count) == bytes.count else {
            throw ScenarioFailure("write \(url.path): errno \(errno)")
        }
    }

    private static func rename(_ from: URL, to: URL) throws {
        guard Darwin.rename(from.path, to.path) == 0 else {
            throw ScenarioFailure("rename to \(to.path): errno \(errno)")
        }
    }
}
