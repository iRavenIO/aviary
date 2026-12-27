import Foundation
import Synchronization

// A task with nobody there, end to end, with a stand-in model. The run's
// gateway is the real one, except that its last program, av-injector, is built with the tag
// `aviary_standin` (`make integration-build`): it answers every dial itself and opens no
// connection. Its answers are chosen by a word in the prompt (`gateway/internal/standin`).

/// `run-task`: tasks with `interaction: none` and `life: task`, their results and their ends.
struct RunTaskScenario: HostScenario {
    let info = ScenarioInfo(
        name: "run-task", task: 0, boots: true,
        summary: "Tasks with nobody there: result, patch, refusals, time limit; a stand-in model",
        steps: RunKit.steps + [
            "Remove fake keys an earlier, killed run of this scenario left in the Keychain",
            "Store a fake key for each agent under the scenario root's own Keychain names",
            "Put av-injector-standin in the place of the scenario's av-injector",
            "a. A text task: exit 0, the last message, the stored result, the Timeline row, no standby",
            "b. A task that changes files: its patch applies with git apply in a clean copy",
            "c. The same with permissions asked: exit 0, one refused tool call, no file",
            "d. A task that asks for two hosts no rule allows: both denied at once, no-answerer",
            "e. The model refuses the key: the result is an error and the exit status is not 0",
            "f. run.maxMinutes 1 and a longer command: exit 124, interrupted, time-limit",
            "Build Codex's base image with the product's av-injector, then take the stand-in again",
            "g. The text task and the task that changes files with Codex, then with two more models",
            "h. A command of Codex with permissions asked: it runs, and the start said so",
            "Remove the fake keys", RunKit.end,
        ],
        downloads: "none beyond the images and the Codex install",
        vmBoots: "2 warm-up runs, 14 task runs and a second look at Codex after the setup")

    /// The word the stand-in accepts as the key (`standin.Key`). It opens nothing.
    static let key = "aviary-stand-in-key-not-a-secret"
    /// Names the cases to run, such as `d,f`. Unset: all of them.
    static let casesVariable = "AVIARY_IT_CASES"
    static let answer = "SPIKE-ANSWER forty-two"
    static let asked = "example.org"
    static let visited = "example.com"
    static let limit: Duration = .seconds(420)

    /// One task, run to its end through the command line.
    private struct TaskEnd {
        let status: Int32
        let out: String
        let err: String
        let seconds: Double
        let runID: String
        /// The object of `--output json`, or empty.
        var json: [String: Any] {
            (try? JSONSerialization.jsonObject(with: Data(out.utf8))) as? [String: Any] ?? [:]
        }
        var message: String { json["lastMessage"] as? String ?? "" }
        var paths: [String] { json["changedPaths"] as? [String] ?? [] }
        var measured: String {
            "status \(status), \(Int(seconds)) s, out: \(out.suffix(700)) err: \(err.suffix(500))"
        }
    }

    func runHosted(_ host: HostContext) async throws {
        let removed = Mutex(false)
        let left = FakeKeys.removeLeftovers(home: host.home, roots: host.roots)
        try require(
            left.isEmpty, "fake keys of an earlier run could not be removed: \(left)")
        let session = try await HostSession.open(
            host: host, agent: .real, warmUp: ["--version"]
        ) { session in
            // The fake keys lie in the login Keychain under names that hold the hash of this
            // scenario's root. They go again however the scenario ends; the record lets the next
            // run remove them when this one is killed.
            try FakeKeys.record(session.layout, in: host.roots.results)
            session.beforeClose {
                guard !removed.withLock({ $0 }) else { return }
                let failed = FakeKeys.remove(session, results: host.roots.results)
                if !failed.isEmpty { printError("run-task: fake keys NOT removed: \(failed)") }
            }
            for agent in ["claude-code", "codex"] {
                let program = try session.spawn(
                    ["sign-in", "--agent", agent, "--way", "api-key"], mode: .pipes)
                program.send(Self.key + "\n")
                program.closeInput()
                let end = try await program.waitForExit(timeout: .seconds(60))
                try require(
                    end.shellStatus == 0,
                    "aviary sign-in --agent \(agent) ended with \(end): \(program.errorText)")
            }
            // Shows that the names computed here are the names the daemon used.
            for name in try FakeKeys.names(session.layout) {
                try require(
                    try FakeKeys.exists(name), "the Keychain has no item \(name.service)")
            }
        }
        defer { session.closeNow() }
        let checks = Checks(log: host.log)
        let file = try WaveCKit.projectFile(session)
        let plain = try String(contentsOf: file, encoding: .utf8)
        /// Runs one case with `run` added to the Project file. A case that throws is a failed
        /// check, and the next one still runs.
        let only = host.environment[Self.casesVariable].map {
            $0.split(separator: ",").map(String.init)
        }
        if let only { print("  info: only the cases \(only) (\(Self.casesVariable))") }
        func each(_ id: String, _ run: String, _ body: () async throws -> Void) async throws {
            guard only?.contains(id) ?? true else { return }
            try Data((plain + run).utf8).write(to: file)
            do { try await body() } catch {
                checks.expect(false, id, "the case ran to its end", measured: "\(error)")
            }
        }

        try session.replaceHelper("av-injector", with: "av-injector-standin")
        try await each("a", "") { try await text(session, checks) }
        try await each("b", "") { try await patch(session, checks) }
        try await each("c", "\nrun:\n  agent:\n    skipPermissions: false\n") {
            try await refused(session, checks)
        }
        try await each("d", "\nrun:\n  network:\n    mode: allowlist\n") {
            try await hosts(session, checks)
        }
        try await each("e", "") { try await keyRefused(session, checks) }
        try await each("f", "\nrun:\n  maxMinutes: 1\n") { try await timeLimit(session, checks) }
        try await each("g", "") {
            try await codexImage(session)
            try await codex(session, checks)
        }
        try await each("h", "\nrun:\n  agent:\n    skipPermissions: false\n") {
            try await codexImage(session)
            try await codexDoesNotAsk(session, checks)
        }
        try require(checks.count > 0, "\(Self.casesVariable) names no case")
        let failed = FakeKeys.remove(session, results: host.roots.results)
        removed.withLock { $0 = failed.isEmpty }
        checks.expect(
            failed.isEmpty, "keys", "both fake keys are out of the Keychain again",
            measured: failed.isEmpty ? "removed" : "\(failed)")
        try checks.finish()
    }

    /// Codex has a base image of its own. Its build downloads about 200 MB through the product's
    /// injector, so it comes last. A dropped download is tried once more, and both are printed.
    private func codexImage(_ session: HostSession) async throws {
        try session.replaceHelper("av-injector", with: "av-injector")
        try await buildCodexImage(session)
        var last = ""
        for attempt in 1...2 {
            let built = try await WaveCKit.run(
                session,
                ["run", "--agent", "codex", "--wait-image", "--no-banner", "--", "--version"],
                timeout: .seconds(1500))
            print("  info: codex --version, attempt \(attempt): status \(built.status)")
            if built.status == 0 {
                try session.replaceHelper("av-injector", with: "av-injector-standin")
                return
            }
            last = String(built.err.suffix(500))
            print("  info: \(last)")
        }
        throw ScenarioFailure("Codex's image could not be built: \(last)")
    }

    /// The image is built before the case, with a limit of its own: the download speed decides
    /// how long it takes. Each step of the build is printed as it happens.
    private func buildCodexImage(_ session: HostSession) async throws {
        let program = try session.spawn(["image", "build", "--agent", "codex"], mode: .pipes)
        let began = ContinuousClock.now
        var printed = 0
        while program.exited == nil, ContinuousClock.now - began < .seconds(90 * 60) {
            try await Task.sleep(for: .seconds(10))
            let lines = (program.text + program.errorText).split(whereSeparator: \.isNewline)
                .filter { $0.contains(" aviaryd: ") }
            for line in lines.dropFirst(printed) { print("  build: \(line.prefix(200))") }
            printed = max(printed, lines.count)
            fflush(stdout)
        }
        let exit = try await program.waitForExit(timeout: .seconds(1))
        try require(
            exit.shellStatus == 0,
            "aviary image build --agent codex ended with \(exit): \(program.errorText.suffix(500))")
    }

    // MARK: The cases

    private func text(_ session: HostSession, _ checks: Checks) async throws {
        let end = try await task(session, "Reply. SPIKE-TEXT", output: "json")
        checks.expect(
            end.status == 0 && end.json["state"] as? String == "completed"
                && end.json["exitStatus"] as? Int == 0 && end.message == Self.answer,
            "a", "a text task completes with status 0 and the last message", measured: end.measured)
        let stored = try query(
            session,
            "SELECT json_extract(stats,'$.taskResult.lastMessage') FROM runs WHERE id='\(end.runID)';"
        )
        checks.expect(
            stored == Self.answer, "a", "the stored result holds the last message", measured: stored
        )
        let rows = try query(
            session,
            "SELECT json_extract(attrs,'$.reason') || '|' || summary FROM events "
                + "WHERE runId='\(end.runID)' AND json_extract(attrs,'$.note')='task-result';")
        checks.expect(
            rows.hasPrefix("exited|") && rows.contains(Self.answer)
                && !rows.contains("\n"),
            "a", "the Timeline has one task-result row with the message", measured: rows)
        let host = try query(
            session,
            "SELECT coalesce(group_concat(json_extract(attrs,'$.event')),'') FROM events "
                + "WHERE runId='\(end.runID)' AND kind='lifecycle';")
        checks.expect(
            !host.contains("standby"), "a", "the run never entered standby", measured: host)

        let plain = try await task(session, "Reply. SPIKE-TEXT", output: "text")
        checks.expect(
            plain.status == 0 && plain.out == Self.answer + "\n", "a",
            "--output text prints the last message and nothing else", measured: plain.measured)
    }

    @discardableResult
    private func patch(
        _ session: HostSession, _ checks: Checks, agent: String = "claude-code", id: String = "b",
        model: String? = nil
    ) async throws -> String {
        let end = try await task(
            session, "Work. SPIKE-TOOL", output: "patch", agent: agent, model: model)
        checks.expect(
            end.status == 0 && end.out.contains("spike-marker"), id,
            "the changed files of the run hold the marker file", measured: end.measured)
        let fm = FileManager.default
        let copy = session.layout.base.appendingPathComponent("patched-\(id)", isDirectory: true)
        try fm.copyItem(at: session.layout.projectRoot, to: copy)
        let diff = session.layout.base.appendingPathComponent("\(id).patch")
        try Data(end.out.utf8).write(to: diff)
        let applied = try runCommand("/usr/bin/git", ["apply", diff.path], directory: copy)
        let made = try RunKit.hashes(of: copy)
        let note = try? String(
            contentsOf: copy.appendingPathComponent("spike-note"), encoding: .utf8)
        let readme = try? String(
            contentsOf: copy.appendingPathComponent("README.md"), encoding: .utf8)
        checks.expect(
            applied.status == 0 && made["spike-marker"] != nil && note == "made-by-spike\n"
                && readme?.hasSuffix("changed-by-spike\n") == true,
            id, "the patch applies in a clean copy: an empty file, a new file and a changed one",
            measured: "git apply \(applied.status) \(applied.output); files \(made.keys.sorted())")
        let project = try RunKit.hashes(of: session.layout.projectRoot)
        checks.expect(
            project.keys.sorted() == ["README.md"], id, "the project itself is unchanged",
            measured: "\(project.keys.sorted())")
        return end.runID
    }

    private func refused(_ session: HostSession, _ checks: Checks) async throws {
        let end = try await task(session, "Work. SPIKE-TOOL", output: "json")
        checks.expect(
            end.status == 0 && end.json["refusedToolCalls"] as? Int == 1, "c",
            "with permissions asked the program exits 0 and one tool call is refused",
            measured: end.measured)
        checks.expect(
            !end.json.isEmpty && !end.paths.contains("spike-marker"), "c", "no marker file",
            measured: "\(end.paths)")
    }

    private func hosts(_ session: HostSession, _ checks: Checks) async throws {
        let end = try await task(session, "Work. SPIKE-HOST", output: "json")
        // The command prints `asked=<status>`, `code=<HTTP status>`, `body=<its start>` and
        // `seconds=<n>`.
        func value(_ name: String) -> Int? {
            guard let hit = end.message.range(of: name + "=") else { return nil }
            return Int(end.message[hit.upperBound...].prefix { $0.isNumber })
        }
        checks.expect(
            end.status == 0 && value("asked") == 3, "d", "aviary-request exits 3 (denied)",
            measured: end.measured)
        checks.expect(
            value("code") == 403
                && end.message.contains(
                    "Aviary blocked this request: \(Self.visited) is not allowed"),
            "d", "\(Self.visited): curl gets the gateway's own refusal page, status 403",
            measured: end.message)
        let decisions = try query(
            session,
            "SELECT kind || '|' || coalesce(json_extract(attrs,'$.decision'),'') || '|' || "
                + "coalesce(json_extract(attrs,'$.reason'),'') FROM events "
                + "WHERE runId='\(end.runID)' AND kind IN ('net','blocked') "
                + "AND json_extract(attrs,'$.host')='\(Self.visited)';")
        checks.expect(
            decisions == "blocked|blocked|no rule matches", "d",
            "\(Self.visited): the one network event says refused, no rule matches",
            measured: decisions)
        // The stand-in is the only way out of this run, and it logs every ask with the run's id.
        let asks = try standInAsks(session, run: end.runID)
        let hosts = Set(asks.map(\.host))
        checks.expect(
            Set(asks.filter { $0.host.hasPrefix("api.anthropic.com") }.map(\.kind))
                == ["lookup", "tls", "request"] && asks.contains { $0.kind == "dial" },
            "d", "the stand-in's log shows the model host's lookup, dial, TLS name and request",
            measured: "\(asks.count) lines")
        checks.expect(
            !hosts.isEmpty
                && !hosts.contains { $0.contains(Self.visited) || $0.contains(Self.asked) },
            "d", "neither host was looked up, dialled or requested past the gateway's decision",
            measured: "\(hosts.sorted())")
        checks.expect(
            (value("seconds") ?? 999) < 30, "d", "nothing waits for a person",
            measured: "\(value("seconds").map(String.init) ?? "unknown") s for both hosts")
        for target in [Self.asked, Self.visited] {
            let rows = try query(
                session,
                "SELECT json_extract(attrs,'$.step') || '|' || "
                    + "coalesce(json_extract(attrs,'$.answer'),'') || '|' || "
                    + "coalesce(json_extract(attrs,'$.reason'),'') || '|' || ts FROM events "
                    + "WHERE runId='\(end.runID)' AND json_extract(attrs,'$.note')='access-request' "
                    + "AND json_extract(attrs,'$.target') LIKE '\(target)%' ORDER BY id;")
            let parts = rows.split(separator: "\n").map {
                $0.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
            }
            let times = parts.compactMap { $0.last.flatMap(Int64.init) }
            let gap = times.count == 2 ? times[1] - times[0] : Int64.max
            checks.expect(
                parts.map { $0.dropLast().joined(separator: "|") }
                    == ["raised||", "answered|deny|no-answerer"] && gap < 2_000_000,
                "d", "\(target): raised and denied at once with no-answerer", measured: rows)
        }
    }

    private func keyRefused(_ session: HostSession, _ checks: Checks) async throws {
        let end = try await task(session, "Reply. SPIKE-ERROR", output: "json")
        checks.expect(
            end.status != 0 && end.json["isError"] as? Bool == true, "e",
            "a refused key is an error and the exit status is not 0", measured: end.measured)
    }

    private func timeLimit(_ session: HostSession, _ checks: Checks) async throws {
        let end = try await task(session, "Work. SPIKE-SLEEP", output: "json")
        checks.expect(
            end.status == 124 && end.json["state"] as? String == "interrupted"
                && end.json["endReason"] as? String == "time-limit" && end.seconds >= 60,
            "f",
            "run.maxMinutes 1 ends a longer task after at least 60 s: interrupted, time-limit, 124",
            measured: end.measured)
    }

    private func codex(_ session: HostSession, _ checks: Checks) async throws {
        let end = try await task(session, "Reply. SPIKE-TEXT", output: "json", agent: "codex")
        checks.expect(
            end.status == 0 && end.json["state"] as? String == "completed"
                && end.message == Self.answer,
            "g", "the text task with codex exec", measured: end.measured)
        // Permissions are skipped here, so this start carries `-c approval_policy=never`.
        let first = try await patch(session, checks, agent: "codex", id: "g")
        let seen = try standInAsks(session, run: first).filter { $0.kind == "request" }
            .map(\.browser)
        checks.expect(
            seen.last == true, "g", "the script of the default model sees tools of aviary-browser",
            measured: "\(seen)")
        // Two more forms of the request: gpt-5.5 has its tools at the top with a tool_search, which
        // the stand-in calls once before the command, and a model outside Codex's catalog has them
        // at the top with a namespace.
        let other = try await task(
            session, "Reply. SPIKE-TEXT", output: "json", agent: "codex", model: "gpt-5.5")
        checks.expect(
            other.status == 0 && other.message == Self.answer,
            "g", "the text task with gpt-5.5", measured: other.measured)
        let turn = try await patch(session, checks, agent: "codex", id: "g3", model: "gpt-5.5")
        let asks = try standInAsks(session, run: turn).filter { $0.kind == "request" }
        let answers = asks.map(\.answer)
        checks.expect(
            answers == ["tool_search_call", "function_call", "message"], "g3",
            "gpt-5.5 searched its tools, ran the command and answered", measured: "\(answers)")
        checks.expect(
            asks.last?.browser == true, "g3",
            "the search of gpt-5.5 found tools of aviary-browser",
            measured: "\(asks.map(\.browser))")
        try await patch(session, checks, agent: "codex", id: "g2", model: "gpt-5.1-codex")
    }

    /// The fact behind `launch.headless.refusesWithoutAnswer` of `codex.json`: with permissions
    /// asked, `codex exec` runs a command all the same. When this fails after a new Codex version,
    /// look at the definition again.
    private func codexDoesNotAsk(_ session: HostSession, _ checks: Checks) async throws {
        for model in [nil, "gpt-5.5"] as [String?] {
            let end = try await task(
                session, "Work. SPIKE-TOOL", output: "json", agent: "codex", model: model)
            checks.expect(
                end.status == 0 && end.paths.contains("spike-marker"), "h",
                "codex exec runs a command that nobody allowed", measured: end.measured)
            checks.expect(
                end.err.contains("runs its commands without asking"), "h",
                "the start says that Codex does not ask in a task", measured: end.err)
        }
    }

    // MARK: Helpers

    private func task(
        _ session: HostSession, _ words: String, output: String, agent: String = "claude-code",
        model: String? = nil
    ) async throws -> TaskEnd {
        let began = ContinuousClock.now
        let program = try session.spawn(
            [
                "run", "--agent", agent, "--sign-in", "api-key", "--wait-image", "--no-banner",
                "--task", words, "--output", output,
            ] + (model.map { ["--model", $0] } ?? []), mode: .pipes)
        program.closeInput()
        let exit = try await program.waitForExit(timeout: Self.limit)
        let id = try query(session, "SELECT id FROM runs ORDER BY rowid DESC LIMIT 1;")
        let end = TaskEnd(
            status: exit.shellStatus, out: program.text, err: program.errorText,
            seconds: (ContinuousClock.now - began) / .seconds(1), runID: id)
        let took = "\(Int(end.seconds)) s, run \(id)"
        print("  info: \(agent) \(model ?? "") \(words) -> \(end.status) after \(took)")
        return end
    }

    /// What av-injector-standin was asked for in one run, from the daemon's log of its helpers.
    private func standInAsks(_ session: HostSession, run: String) throws
        -> [(kind: String, host: String, answer: String, browser: Bool)]
    {
        let log = session.layout.dataRoot.appendingPathComponent("logs/aviaryd.log")
        return try String(decoding: Data(contentsOf: log), as: UTF8.self).split(separator: "\n")
            .compactMap { line in
                guard line.contains("av-injector["), let start = line.firstIndex(of: "{"),
                    let object = try? JSONSerialization.jsonObject(with: Data(line[start...].utf8))
                        as? [String: Any], object["msg"] as? String == "stand-in",
                    object["run"] as? String == run, let kind = object["asked"] as? String,
                    let host = object["host"] as? String
                else { return nil }
                let browser = object["browser"] as? Bool ?? false
                return (kind, host, object["answer"] as? String ?? "", browser)
            }
    }

    private func query(_ session: HostSession, _ sql: String) throws -> String {
        let database = session.layout.dataRoot.appendingPathComponent("aviary.sqlite").path
        let result = try runCommand("/usr/bin/sqlite3", ["-readonly", database, sql])
        try require(result.status == 0, "sqlite3 failed: \(result.output)")
        return result.output.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// The fake keys of `run-task` in the login Keychain. Each run writes a record named after its
/// token before it stores a key, and removes the record once both items are gone. A later run
/// computes the item names from the token alone, so it can reach only roots of this scenario.
private enum FakeKeys {
    struct Name {
        let service: String
        let slot: String
    }
    private static let head = "run-task-fake-keys-"

    /// The names of the two sign-ins this scenario stores. `TestRootKeys` refuses any root that is
    /// not a scenario's.
    static func names(_ layout: RunLayout) throws -> [Name] {
        let keys = try TestRootKeys(root: layout.configRoot, home: layout.home)
        return ["anthropic-api-key", "openai-api-key"].map {
            Name(service: keys.signIn($0).service, slot: $0)
        }
    }

    static func record(_ layout: RunLayout, in results: URL) throws {
        try FileManager.default.createDirectory(at: results, withIntermediateDirectories: true)
        try Data("\(getpid())\n".utf8).write(
            to: results.appendingPathComponent(head + layout.token), options: .atomic)
    }

    /// Looks for the item without reading its secret. 44 is `errSecItemNotFound`.
    static func exists(_ name: Name) throws -> Bool {
        let found = try security("find-generic-password", name)
        try require(found.status == 0 || found.status == 44, "security: \(found.output)")
        return found.status == 0
    }

    private static func security(_ verb: String, _ name: Name) throws -> CommandResult {
        try runCommand("/usr/bin/security", [verb, "-s", name.service, "-a", name.slot])
    }

    /// Removes this run's keys with the product's command and looks that they are gone. Returns
    /// what failed; the record then stays for the next run.
    static func remove(_ session: HostSession, results: URL) -> [String] {
        var failed: [String] = []
        guard let own = try? names(session.layout) else { return ["not a scenario root"] }
        for name in own {
            do {
                guard try exists(name) else { continue }
                let done = try runCommand(
                    session.host.repo.cli.path, ["credential", "remove", name.slot, "--yes"],
                    environment: session.cliEnvironment())
                if done.status != 0 { failed.append("\(name.slot): \(done.output)") }
                if try exists(name) { failed.append("\(name.slot): still in the Keychain") }
            } catch { failed.append("\(name.slot): \(error)") }
        }
        if failed.isEmpty {
            try? FileManager.default.removeItem(
                at: results.appendingPathComponent(head + session.layout.token))
        }
        return failed
    }

    /// Removes the keys of recorded runs whose runner is dead. Returns what failed.
    static func removeLeftovers(home: URL, roots: IntegrationRoots) -> [String] {
        let fm = FileManager.default
        var failed: [String] = []
        let files = (try? fm.contentsOfDirectory(atPath: roots.results.path)) ?? []
        for file in files.sorted() where file.hasPrefix(head) {
            let token = String(file.dropFirst(head.count))
            let record = roots.results.appendingPathComponent(file)
            guard token.wholeMatch(of: /[0-9a-f]{8}/) != nil,
                let text = try? String(contentsOf: record, encoding: .utf8),
                let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 1
            else {
                failed.append("\(record.path) is not a record of this scenario")
                continue
            }
            if kill(pid, 0) == 0 || errno == EPERM { continue }  // Still running.
            let layout = RunLayout(
                home: home, scenario: "run-task", token: token, agent: .real, roots: roots)
            var gone = true
            guard let own = try? names(layout) else {
                failed.append("\(record.path) names no scenario root")
                continue
            }
            for name in own {
                do {
                    guard try exists(name) else { continue }
                    let done = try security("delete-generic-password", name)
                    if done.status != 0 { throw ScenarioFailure(done.output) }
                    print("  info: removed the fake key \(name.service) of a killed run")
                } catch {
                    gone = false
                    failed.append("\(name.service): \(error)")
                }
            }
            if gone { try? fm.removeItem(at: record) }
        }
        return failed
    }
}
