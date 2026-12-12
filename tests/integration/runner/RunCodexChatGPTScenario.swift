import Darwin
import Foundation
import Synchronization

// Next version plan, task F5. A real Codex run with the Mac's ChatGPT sign-in (`chatgpt-mac`).
// The daemon reads the real `~/.codex/auth.json` of this Mac user at run start. The scenario
// reads the same file only to take a marker from the token's signature part; no value of the
// file is printed, logged or put in an argument list. Nothing here touches `~/.aviary` or
// `~/Library/Application Support/Aviary`.

/// `f5-codex-chatgpt`: one prompt through the gateway with a ChatGPT sign-in, and no token in
/// the VM's disk files.
struct CodexChatGPTScenario: HostScenario {
    let info = ScenarioInfo(
        name: "f5-codex-chatgpt", task: 0, boots: true,
        summary:
            "Codex answers through the gateway with the Mac's ChatGPT sign-in; no token in the VM (F5)",
        steps: RunKit.steps + [
            "Read ~/.codex/auth.json for a marker of the access token (never printed or logged)",
            "aviary sign-in --agent codex --way chatgpt-mac, then aviary run --agent codex "
                + "--sign-in chatgpt-mac -- exec <prompt>: answer \"ready\" and quote the guide's first line",
            "While the run lives and after it, search the VM disk files for the marker "
                + "(grep -F -f - reads the marker from standard input)",
            "Read the run's network events: POST chatgpt.com /backend-api/codex/responses is 200; "
                + "no auth.openai.com exchange succeeded",
            "Print the result table",
            RunKit.end,
        ],
        downloads: "the Codex install and the Mac's real model calls of one short prompt",
        vmBoots: "1 warm-up run and 1 Codex run after the setup")

    static let prompt =
        "Reply with two lines. Line 1 is exactly the single word ready. Line 2 quotes, word for "
        + "word, the first line of your AGENTS.md instructions. Run no commands."
    static let guideLine = "# Where you run (Aviary)"

    func runHosted(_ host: HostContext) async throws {
        let marker = try Self.marker(home: host.home)
        // The warm-up runs Codex too, so the sign-in is stored before it.
        let signIn = Mutex<(status: Int32, text: String)>((0, ""))
        let session = try await HostSession.open(
            host: host, agent: .real, warmUp: ["--version"],
            warmUpOptions: ["--agent", "codex", "--sign-in", "chatgpt-mac"]
        ) { session in
            let result = try await WaveCKit.run(
                session, ["sign-in", "--agent", "codex", "--way", "chatgpt-mac"],
                timeout: .seconds(120))
            signIn.withLock { $0 = (result.status, result.out + result.err) }
        }
        defer { session.closeNow() }
        let checks = Checks(log: host.log)
        let dataRoot = session.layout.dataRoot

        let stored = signIn.withLock { $0 }
        let link = (status: stored.status, out: stored.text, err: "")
        checks.expect(
            link.status == 0, "F5", "aviary sign-in --way chatgpt-mac ends 0",
            measured: "status \(link.status) \((link.out + link.err).suffix(200))")
        guard link.status == 0 else {
            try checks.finish()
            return
        }

        let run = try session.spawn(
            [
                "run", "--agent", "codex", "--sign-in", "chatgpt-mac", "--wait-image",
                "--no-banner", "--", "exec", "--skip-git-repo-check", Self.prompt,
            ], mode: .pipes)
        run.closeInput()

        // The disk files of the run's VM are gone when it ends, so they are searched while it lives.
        let live = Mutex(false)
        let stop = Mutex(false)
        let scanner = Task.detached {
            let vms = dataRoot.appendingPathComponent("vms")
            while !stop.withLock({ $0 }) {
                // Review of the first real runs: a VM disk is a large sparse file, and a search
                // of it can take minutes. The search ends as soon as the run does.
                if (try? Self.search(marker: marker, in: vms, until: stop)) == true {
                    live.withLock { $0 = true }
                }
                try? await Task.sleep(for: .seconds(10))
            }
        }
        let exit: ProgramExit
        do {
            exit = try await run.waitForExit(timeout: .seconds(600))
        } catch {
            stop.withLock { $0 = true }
            await scanner.value
            // What the run printed so far, so a hang can be told from a refusal.
            print("  info F5: the run did not end; stdout tail: \(String(run.text.suffix(600)))")
            print("  info F5: stderr tail: \(String(run.errorText.suffix(600)))")
            throw error
        }
        stop.withLock { $0 = true }
        await scanner.value
        let answer = run.text
        let lines = answer.split(whereSeparator: \.isNewline).map {
            $0.trimmingCharacters(in: CharacterSet(charactersIn: " \t`*\"'."))
                .lowercased()
        }
        let ready = lines.contains("ready")
        let guide = answer.contains(Self.guideLine)

        checks.expect(
            exit.shellStatus == 0, "F5", "the Codex run ends 0",
            measured: "\(exit) \(exit.shellStatus == 0 ? "" : String(run.errorText.suffix(400)))")
        checks.expect(
            ready, "F5", "the answer holds a line that is the word ready",
            measured: ready ? "yes" : String(answer.suffix(300)))
        print("  info F5: the answer quotes the guide's first line: \(guide ? "yes" : "no")")

        // The network records of the run.
        let database = dataRoot.appendingPathComponent("aviary.sqlite").path
        let rows = try runCommand(
            "/usr/bin/sqlite3",
            [
                "-readonly", "-separator", "|", database,
                "SELECT coalesce(json_extract(attrs,'$.method'),'') , "
                    + "coalesce(json_extract(attrs,'$.host'),''), "
                    + "coalesce(json_extract(attrs,'$.path'),''), "
                    + "coalesce(json_extract(attrs,'$.status'),''), kind "
                    + "FROM events WHERE kind IN ('net','blocked') ORDER BY ts, id;",
            ])
        let records = rows.output.split(whereSeparator: \.isNewline).map {
            $0.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        }.filter { $0.count == 5 }
        let post = records.contains {
            $0[0] == "POST" && $0[1] == "chatgpt.com"
                && $0[2].hasPrefix("/backend-api/codex/responses") && $0[3] == "200"
        }
        let authOK = records.contains {
            $0[1] == "auth.openai.com" && $0[4] == "net" && (Int($0[3]) ?? 0) < 400
                && $0[3] != "0"
        }
        let seen = Dictionary(grouping: records, by: { "\($0[0]) \($0[1]) \($0[3])" })
            .mapValues(\.count).sorted { $0.key < $1.key }
        print("  network records (method host status: count):")
        for (key, count) in seen { print("    \(key): \(count)") }
        checks.expect(
            post, "F5", "a POST to chatgpt.com /backend-api/codex/responses answered 200",
            measured: "\(records.count) records")
        checks.expect(
            !authOK, "F5", "no exchange with auth.openai.com succeeded",
            measured: authOK ? "one succeeded" : "none")

        // The disk files, once more after the run (the project image and the base are still there).
        let after = try Self.search(marker: marker, in: session.layout.base)
        let during = live.withLock { $0 }
        checks.expect(
            !during && !after, "F5", "no VM disk file holds the access token marker",
            measured:
                "during the run: \(during ? "found" : "not found"); after: \(after ? "found" : "not found")"
        )

        print("  result:")
        print("    run exit 0            \(exit.shellStatus == 0 ? "yes" : "NO")")
        print("    answer ready          \(ready ? "yes" : "NO")")
        print("    guide quoted (info)   \(guide ? "yes" : "no")")
        print("    POST responses 200    \(post ? "yes" : "NO")")
        print("    auth.openai.com ok    \(authOK ? "YES (bad)" : "none")")
        print("    token in VM disk      \(during || after ? "FOUND" : "not found")")
        try checks.finish()
    }

    /// 12 characters from the signature part of the access token (the first 12 characters of a
    /// JWT are its header, which the placeholder files share). Never printed.
    static func marker(home: URL) throws -> String {
        let file = home.appendingPathComponent(".codex/auth.json")
        guard let data = try? Data(contentsOf: file),
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let tokens = object["tokens"] as? [String: Any],
            let token = tokens["access_token"] as? String
        else {
            throw ScenarioFailure(
                "This Mac has no usable ~/.codex/auth.json. Run `codex login` and start again.")
        }
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[2].count >= 12 else {
            throw ScenarioFailure("The access token in ~/.codex/auth.json is not a JWT.")
        }
        return String(parts[2].prefix(12))
    }

    /// True when a file below `folder` holds `marker`. The marker goes to grep through standard
    /// input; the output is file names only and is never printed.
    static func search(marker: String, in folder: URL) throws -> Bool {
        guard let process = try start(marker: marker, in: folder) else { return false }
        let data = process.output.fileHandleForReading.readDataToEndOfFile()
        process.process.waitUntilExit()
        return !data.isEmpty
    }

    /// The same search, ended at once when `stop` is set (a VM disk is a large sparse file and a
    /// search of it can take minutes; the run must not wait for it). Only file names reach the
    /// pipe, so it never fills before grep ends.
    static func search(marker: String, in folder: URL, until stop: borrowing Mutex<Bool>) throws
        -> Bool
    {
        guard let process = try start(marker: marker, in: folder) else { return false }
        while process.process.isRunning {
            if stop.withLock({ $0 }) {
                process.process.terminate()
                process.process.waitUntilExit()
                return false
            }
            usleep(500_000)
        }
        return !process.output.fileHandleForReading.readDataToEndOfFile().isEmpty
    }

    private static func start(marker: String, in folder: URL) throws
        -> (process: Process, output: Pipe)?
    {
        guard FileManager.default.fileExists(atPath: folder.path) else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/grep")
        process.arguments = ["-r", "-a", "-F", "-l", "-f", "-", folder.path]
        let input = Pipe()
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        input.fileHandleForWriting.write(Data((marker + "\n").utf8))
        try input.fileHandleForWriting.close()
        return (process, output)
    }
}
