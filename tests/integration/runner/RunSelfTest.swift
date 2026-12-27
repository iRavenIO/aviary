import AviaryKit
import Foundation
import Synchronization

/// Self-test cases: the gate and the roots of the run scenarios, the pty
/// driver on harmless system programs, and the teardown. None boots a VM, starts `aviary` or
/// touches the real `~/.aviary`.
enum RunSelfTest {
    static let cases: [SelfTest.Case] =
        gateCases + layoutCases + driverCases + keyCases + teardownCases

    private static let shell = "/bin/sh"
    private static let environment = ["PATH": "/usr/bin:/bin", "TERM": "xterm-256color"]

    // MARK: Gate and catalog

    static let gateCases: [SelfTest.Case] = [
        SelfTest.Case(name: "the eight run scenarios are listed, gated and hosted") {
            let list = Catalog.listing()
            for name in Catalog.m2Names + Catalog.m2bNames {
                guard let scenario = Catalog.find(name) else {
                    throw ScenarioFailure("\(name) is not in the catalog")
                }
                try require(list.contains(name), "\(name) is not in --list")
                // Or the later ones.
                let task =
                    Catalog.m2bWaveCNames.contains(name)
                    ? 18 : Catalog.m2bNames.contains(name) ? 9 : 17
                try require(scenario.info.boots && scenario.info.task == task, "\(name) info wrong")
                try require(scenario is any HostScenario, "\(name) is not hosted")
                try require(
                    VMGate.refusal(for: scenario.info, environment: [:]) != nil,
                    "\(name) has no gate")
            }
            try require(Catalog.m2Names.count == 8, "\(Catalog.m2Names.count) names")
            try require(Catalog.m2bNames.count == 4, "\(Catalog.m2bNames.count) M2b names")
        },
        SelfTest.Case(name: "a run scenario refuses without AVIARY_ALLOW_VM with exit 64") {
            let home = try SelfTest.temporaryFolder()
            defer { try? FileManager.default.removeItem(at: home) }
            for name in Catalog.m2Names + Catalog.m2bNames {
                let code = await RunnerCommand.main([name], environment: [:], home: home)
                try require(code == 64, "\(name) exited \(code)")
            }
            try require(
                !FileManager.default.fileExists(
                    atPath: home.appendingPathComponent("Library").path),
                "a refused scenario made files")
        },
    ]

    // MARK: Layout

    private static func layout(home: URL, roots: IntegrationRoots) -> RunLayout {
        RunLayout(home: home, scenario: "run-test", token: "abcd1234", agent: .bash, roots: roots)
    }

    static let layoutCases: [SelfTest.Case] = [
        SelfTest.Case(name: "a run root is accepted outside and refused inside the real folders") {
            let home = try SelfTest.temporaryFolder()
            defer { try? FileManager.default.removeItem(at: home) }
            let fine = layout(home: home, roots: IntegrationRoots(home: home))
            try require(fine.refusal() == nil, "refused: \(fine.refusal() ?? "")")
            try require(
                fine.base.path.hasPrefix(home.standardizedFileURL.path + "/Library/Caches/"),
                "the root is not under the caches folder")
            for inside in [".aviary", "Library/Application Support/Aviary"] {
                let moved = IntegrationRoots(home: home.appendingPathComponent(inside))
                let refused = layout(home: home, roots: moved)
                try require(
                    refused.refusal()?.contains("real folder") == true,
                    "\(inside): no refusal (\(refused.refusal() ?? "nil"))")
            }
        },
        SelfTest.Case(name: "the service name and the daemon plist follow the naming rule") {
            let home = try SelfTest.temporaryFolder()
            defer { try? FileManager.default.removeItem(at: home) }
            let item = layout(home: home, roots: IntegrationRoots(home: home))
            try require(
                item.service == ServiceName.debug(root: item.configRoot.standardized.path),
                "the service name differs from the CLI's")
            try require(item.service.hasPrefix("com.iraven.aviary.daemon.dev."), item.service)
            let plist = item.daemonPlist(aviaryd: "/x/aviaryd")
            let arguments = plist["ProgramArguments"] as? [String] ?? []
            try require(
                Array(arguments.prefix(4)) == [
                    "/x/aviaryd", "serve", "--root", item.configRoot.path,
                ],
                "\(arguments)")
            try require(
                (plist["MachServices"] as? [String: Bool])?[item.service] == true,
                "no MachServices entry")
            try require(plist["ExitTimeOut"] as? Int == 20, "no exit time out")
            try require(
                !arguments.contains { $0.contains("/.aviary") }, "the plist names the real folder")
        },
        SelfTest.Case(name: "the test definition changes launch only") {
            let real = Data(
                """
                {"id":"claude-code","install":{"script":"s","version":"1.2.3","verify":"v"},
                 "launch":{"argv":["claude"],"rootEnv":{"IS_SANDBOX":"1"}}}
                """.utf8)
            let same = try RunLayout.definition(real: real, agent: .real)
            try require(same == real, "the real definition was changed")
            let changed = try RunLayout.definition(real: real, agent: .bash)
            let object = try JSONSerialization.jsonObject(with: changed) as? [String: Any]
            let launch = object?["launch"] as? [String: Any]
            try require(launch?["argv"] as? [String] == ["/bin/bash"], "argv not bash")
            let install = object?["install"] as? [String: Any]
            try require(install?["version"] as? String == "1.2.3", "the install part changed")
            var refused = false
            do {
                _ = try RunLayout.definition(real: Data("{}".utf8), agent: .bash)
            } catch {
                refused = "\(error)".contains("no launch")
            }
            try require(refused, "a definition without launch was accepted")
        },
    ]

    // MARK: Driver

    static let driverCases: [SelfTest.Case] = [
        SelfTest.Case(name: "the driver keeps bytes, error text and the exit apart on pipes") {
            let program = try DrivenProgram.start(
                shell, ["-c", "cat; echo err-text >&2; exit 3"], environment: environment,
                mode: .pipes)
            let line = "{\"u\":\"caf\u{e9}\"}\n"
            program.send(line)
            program.closeInput()
            let exit = try await program.waitForExit(timeout: .seconds(10))
            try require(exit.shellStatus == 3, "\(exit)")
            try require(program.bytes == Array(line.utf8), "bytes: \(program.bytes)")
            try require(program.errorText == "err-text\n", "stderr: \(program.errorText)")
        },
        SelfTest.Case(name: "the driver reads a signal death as 128 plus the number") {
            let program = try DrivenProgram.start(
                shell, ["-c", "kill -TERM $$"], environment: environment, mode: .pipes)
            let exit = try await program.waitForExit(timeout: .seconds(10))
            try require(exit.signal == 15 && exit.shellStatus == 143, "\(exit)")
        },
        SelfTest.Case(name: "a pty gives the program a size, a resize reaches it, a signal works") {
            let program = try DrivenProgram.start(
                shell,
                [
                    "-c",
                    "trap 'echo WINCH $(stty size)' WINCH; echo SIZE0 $(stty size); "
                        + "while true; do sleep 0.1; done",
                ], environment: environment, mode: .pty(rows: 24, columns: 80))
            do {
                let mark = try await program.wait(for: "SIZE0 24 80", timeout: .seconds(10))
                program.resize(rows: 40, columns: 120)
                try await program.wait(for: "WINCH 40 120", after: mark, timeout: .seconds(10))
                program.signal(SIGTERM)
                let exit = try await program.waitForExit(timeout: .seconds(10))
                try require(exit.signal == SIGTERM, "\(exit)")
            } catch {
                await program.terminate()
                throw error
            }
        },
        SelfTest.Case(name: "a pty is the controlling terminal of a program that is not a shell") {
            // Without a controlling terminal /dev/tty cannot be opened, and no SIGWINCH arrives.
            let program = try DrivenProgram.start(
                "/bin/stty", ["-f", "/dev/tty", "size"], environment: environment,
                mode: .pty(rows: 24, columns: 80))
            do {
                try await program.wait(for: "24 80", timeout: .seconds(10))
                let exit = try await program.waitForExit(timeout: .seconds(10))
                try require(exit.shellStatus == 0, "\(exit)")
            } catch {
                await program.terminate()
                throw error
            }
        },
        SelfTest.Case(name: "a pty turns a typed byte into input and Ctrl-C into an interrupt") {
            let program = try DrivenProgram.start(
                shell,
                [
                    "-c",
                    "trap 'echo GOT-INT; exit 5' INT; read line; echo LINE-$line; "
                        + "while true; do sleep 0.1; done",
                ], environment: environment, mode: .pty(rows: 24, columns: 80))
            do {
                program.send("typed\n")
                let mark = try await program.wait(for: "LINE-typed", timeout: .seconds(10))
                program.send([0x03])
                try await program.wait(for: "GOT-INT", after: mark, timeout: .seconds(10))
                let exit = try await program.waitForExit(timeout: .seconds(10))
                try require(exit.shellStatus == 5, "\(exit)")
            } catch {
                await program.terminate()
                throw error
            }
        },
        SelfTest.Case(name: "a wait ends at its deadline with the tail of the output") {
            let program = try DrivenProgram.start(
                shell, ["-c", "echo early; sleep 30"], environment: environment, mode: .pipes)
            defer { kill(program.pid, SIGKILL) }
            do {
                try await program.wait(for: "never-appears", timeout: .milliseconds(400))
                throw ScenarioFailure("the wait did not fail")
            } catch let failure as ScenarioFailure {
                try require(
                    failure.message.contains("no answer in time")
                        && failure.message.contains("early"),
                    failure.message)
            }
        },
        SelfTest.Case(name: "terminate ends a program that ignores SIGTERM with SIGKILL") {
            let program = try DrivenProgram.start(
                shell, ["-c", "trap '' TERM; echo up; while true; do sleep 0.1; done"],
                environment: environment, mode: .pipes)
            try await program.wait(for: "up", timeout: .seconds(10))
            await program.terminate(grace: .milliseconds(300))
            try require(program.exited?.signal == SIGKILL, "\(String(describing: program.exited))")
        },
    ]

    // MARK: Teardown

    /// A `security` that deletes nothing and keeps the names it was asked for.
    private final class FakeSecurity: Sendable {
        let services = Mutex<[String]>([])
        let status: Int32
        init(status: Int32 = 44) { self.status = status }
        var run: TestRootKeys.Security {
            { arguments in
                try require(
                    arguments.first == "delete-generic-password" && arguments.contains("-s"),
                    "another call: \(arguments)")
                self.services.withLock { $0.append(arguments[2]) }
                return CommandResult(status: self.status, output: "")
            }
        }
    }

    static let keyCases: [SelfTest.Case] = [
        SelfTest.Case(name: "the Keychain names of a test root are the daemon's") {
            let home = URL(fileURLWithPath: "/Users/someone")
            let item = layout(home: home, roots: IntegrationRoots(home: home))
            let keys = try TestRootKeys(root: item.configRoot, home: home)
            // `printf %s <path> | shasum -a 256`, as KeychainScope names a root.
            let hash = "fdb98bd28416a812"
            try require(keys.hash == hash, keys.hash)
            let services = Set(keys.items.map(\.service))
            for service in [
                "com.iraven.aviary.credential.root-\(hash).browser.key",
                "com.iraven.aviary.seal.root-\(hash)",
                "com.iraven.aviary.credential.root-\(hash).anthropic-api-key",
            ] { try require(services.contains(service), "\(service) is not removed") }
            try require(
                services.allSatisfy { $0.contains(".root-\(hash)") }, "a name of another root")
        },
        SelfTest.Case(name: "the Keychain items of the real root and the installed app are refused")
        {
            let home = try SelfTest.temporaryFolder()
            defer { try? FileManager.default.removeItem(at: home) }
            let caches = "Library/Caches"
            for path in [
                ".aviary", ".aviary-preview", ".aviary-preview/root", "\(caches)/aviary-m1",
                "\(caches)/aviary-m2-run-stop-xyz/root", "\(caches)/aviary-m2-run-stop-0a1b2c3d",
                "\(caches)/aviary-m2-run-stop-0a1b2c3d/root/../../../../.aviary",
            ] {
                let fake = FakeSecurity(status: 0)
                let left = RunSweep.removeKeys(
                    root: home.appendingPathComponent(path), home: home, security: fake.run)
                try require(!left.isEmpty, "\(path) is not refused")
                try require(fake.services.withLock { $0.isEmpty }, "\(path): security was called")
            }
            for (hash, kept) in [
                ("07ee7d93bae7c13e", []), ("0123456789abcdef", ["0123456789abcdef"]), ("", []),
            ] {
                var refused = false
                do { try TestRootKeys.refuse(hash: hash, kept: kept) } catch { refused = true }
                try require(refused, "root-\(hash) is not refused")
            }
        },
        SelfTest.Case(name: "the sweep removes the Keychain items of a killed run") {
            let home = try SelfTest.temporaryFolder().standardizedFileURL
            defer { try? FileManager.default.removeItem(at: home) }
            let fm = FileManager.default
            func make(_ token: String, pid: pid_t) throws -> URL {
                let folder = home.appendingPathComponent(
                    "Library/Caches/aviary-m2-run-stop-\(token)", isDirectory: true)
                try fm.createDirectory(
                    at: folder.appendingPathComponent("root"), withIntermediateDirectories: true)
                try Data("\(pid)\n".utf8).write(to: folder.appendingPathComponent("runner.pid"))
                try Data("x".utf8).write(to: folder.appendingPathComponent("daemon.plist"))
                return folder
            }
            // A pid above the system's limit belongs to no process.
            let dead = try make("0a1b2c3d", pid: 9_999_999)
            let live = try make("1a1b2c3d", pid: getpid())
            let log = try SelfTest.memoryLog()
            let locked = FakeSecurity(status: 36)
            RunSweep.sweep(home: home, uid: getuid(), log: log, security: locked.run)
            try require(fm.fileExists(atPath: dead.path), "the record of a kept item is gone")
            let fake = FakeSecurity()
            RunSweep.sweep(home: home, uid: getuid(), log: log, security: fake.run)
            let keys = try TestRootKeys(root: dead.appendingPathComponent("root"), home: home)
            try require(
                fake.services.withLock { $0 } == keys.items.map(\.service),
                "the wrong items: \(fake.services.withLock { $0 })")
            try require(!fm.fileExists(atPath: dead.path), "the dead run's folder is left")
            try require(fm.fileExists(atPath: live.path), "a live run's folder is gone")
        },
        SelfTest.Case(name: "the sign-in slots are those of the agent definitions") {
            let agents = try RepoPaths.locate([:]).agents
            var slots: Set<String> = []
            for file in try FileManager.default.contentsOfDirectory(atPath: agents.path)
            where file.hasSuffix(".json") {
                let data = try Data(contentsOf: agents.appendingPathComponent(file))
                let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
                for entry in object?["credentials"] as? [[String: Any]] ?? [] {
                    for choice in entry["choices"] as? [[String: Any]] ?? [] {
                        slots.insert("\(entry["slot"] ?? "")-\(choice["id"] ?? "")")
                    }
                }
            }
            try require(slots == Set(TestRootKeys.slots), "the definitions have \(slots.sorted())")
        },
    ]

    static let teardownCases: [SelfTest.Case] = [
        SelfTest.Case(name: "the sweep reads tokens, pids and stale folders") {
            try require(
                RunSweep.token(ofFolder: "aviary-m2-run-stop-0a1b2c3d") == "0a1b2c3d", "token")
            try require(RunSweep.token(ofFolder: "aviary-m2-run-stop-xyz") == nil, "bad token")
            try require(RunSweep.token(ofFolder: "other-0a1b2c3d") == nil, "prefix")
            try require(RunSweep.isStale(pid: getpid(), age: 99999) == false, "live pid")
            try require(RunSweep.isStale(pid: nil, age: 60) == false, "young, no pid")
            try require(RunSweep.isStale(pid: nil, age: 7200), "old, no pid")
            try require(RunSweep.pid(inPrint: "x = {\n\tpid = 4242\n}") == 4242, "pid line")
            try require(RunSweep.pid(inPrint: "no pid here") == nil, "no pid")
        },
        SelfTest.Case(name: "closing a session kills its programs, removes the root and runs once")
        {
            let home = try SelfTest.temporaryFolder()
            defer { try? FileManager.default.removeItem(at: home) }
            let roots = IntegrationRoots(home: home)
            let log = try SelfTest.memoryLog()
            let host = HostContext(
                info: Catalog.find("run-stop")!.info, environment: [:], home: home, roots: roots,
                repo: RepoPaths(root: home), log: log,
                guardian: BootGuard(
                    load: SelfTest.FakeLoad(value: 0, cpuCount: 8),
                    disk: SelfTest.FakeDisk(bytes: 100 * SelfTest.gigabyte), folder: home, log: log)
            )
            let item = layout(home: home, roots: roots)
            let session = HostSession(layout: item, host: host)
            try FileManager.default.createDirectory(
                at: item.configRoot, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(
                at: item.projectRoot, withIntermediateDirectories: true)
            let program = try DrivenProgram.start(
                shell, ["-c", "sleep 30"], environment: environment, mode: .pipes)
            try session.track(program)
            session.closeNow()
            session.closeNow()
            let late = try DrivenProgram.start(
                shell, ["-c", "sleep 30"], environment: environment, mode: .pipes)
            var refused = false
            do { try session.track(late) } catch { refused = true }
            try require(refused, "a closed session still tracks programs")
            let lateExit = try await late.waitForExit(timeout: .seconds(10))
            try require(lateExit.signal == SIGKILL, "\(lateExit)")
            try require(!FileManager.default.fileExists(atPath: item.base.path), "the root is left")
            try require(
                !FileManager.default.fileExists(atPath: item.projectRoot.path),
                "the project folder is left")
            let exit = try await program.waitForExit(timeout: .seconds(10))
            try require(exit.signal == SIGKILL, "\(exit)")
        },
    ]
}
