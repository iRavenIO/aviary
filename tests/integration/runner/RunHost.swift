import AviaryKit
import Darwin
import Foundation
import Synchronization

// What the run scenarios of plan task 17 share: the scenario's own temporary root, the daemon
// as the runner's service (ruling R3), the test agent definition (R17), and the built `aviary`
// started through the pty driver. The daemon and the root are removed again when the scenario
// ends, passed or failed, and when the runner is interrupted.

/// A scenario that runs the built `aviary` and `aviaryd` and so needs no in-process harness.
protocol HostScenario: Scenario {
    func runHosted(_ host: HostContext) async throws
}

extension HostScenario {
    /// A hosted scenario never gets the in-process harness: `RunnerCommand` calls `runHosted`.
    func run(_ harness: Harness) async throws {
        throw ScenarioFailure("\(info.name) runs through runHosted, not the in-process harness.")
    }
}

/// What a hosted scenario is given.
struct HostContext: Sendable {
    let info: ScenarioInfo
    let environment: [String: String]
    let home: URL
    let roots: IntegrationRoots
    let repo: RepoPaths
    let log: ResultLog
    let guardian: BootGuard
}

/// Where one scenario keeps its files. All paths are plain values, so the self test can check
/// the refusals without creating anything.
struct RunLayout: Sendable, Equatable {
    /// The agent used for the run: bash through the real install part (R17), or the real one.
    enum Agent: String, Sendable { case bash, real }

    let home: URL
    let scenario: String
    let token: String
    let agent: Agent
    /// The data folder. It is shared between scenarios so the base and project images are built
    /// once; it is never inside the real folders.
    let dataRoot: URL
    let projectRoot: URL

    init(home: URL, scenario: String, token: String, agent: Agent, roots: IntegrationRoots) {
        self.home = home.standardizedFileURL
        self.scenario = scenario
        self.token = token
        self.agent = agent
        dataRoot = roots.root
        projectRoot = roots.projects.appendingPathComponent("run-project", isDirectory: true)
    }

    /// `~/Library/Caches/aviary-m2-<scenario>-<token>/`: removed when the scenario ends.
    var base: URL {
        home.appendingPathComponent(
            "Library/Caches/aviary-m2-\(scenario)-\(token)", isDirectory: true)
    }
    /// The configuration root: `aviaryd serve --root` and `AVIARY_ROOT`.
    var configRoot: URL { base.appendingPathComponent("root", isDirectory: true) }
    var contents: URL { base.appendingPathComponent("app-contents", isDirectory: true) }
    /// The home the driven `aviary` sees, so it cannot read the real one.
    var cliHome: URL { base.appendingPathComponent("home", isDirectory: true) }
    /// A file outside the project that the guest must never see (FS-5).
    var outside: URL { base.appendingPathComponent("outside", isDirectory: true) }
    var plist: URL { base.appendingPathComponent("daemon.plist") }
    var daemonLog: URL { base.appendingPathComponent("daemon.log") }
    var label: String { "com.iraven.aviary.test.\(token)" }
    /// The Mach service name the daemon and the CLI both compute from the root (R3).
    var service: String { ServiceName.debug(root: configRoot.standardized.path) }

    /// Nil when every path is clear of the real folders and of each other.
    func refusal() -> String? {
        let roots = IntegrationRoots(home: home)
        for url in [base, dataRoot, projectRoot] {
            for real in roots.forbidden
            where IntegrationRoots.isInside(url, real) || IntegrationRoots.isInside(real, url) {
                return "The path \(url.path) overlaps the real folder \(real.path)."
            }
        }
        if IntegrationRoots.isInside(projectRoot, base)
            || IntegrationRoots.isInside(base, projectRoot)
        {
            return "The project folder and the scenario root must not contain each other."
        }
        if IntegrationRoots.isInside(projectRoot, dataRoot)
            || IntegrationRoots.isInside(projectRoot, configRoot)
        {
            return "The project folder \(projectRoot.path) is inside a data or configuration root."
        }
        return nil
    }

    /// The plist that registers the daemon with launchd under the service name.
    func daemonPlist(aviaryd: String) -> [String: Any] {
        [
            "Label": label,
            "ProgramArguments": [
                aviaryd, "serve", "--root", configRoot.path, "--data-root", dataRoot.path,
                "--app-contents", contents.path,
            ],
            "MachServices": [service: true],
            "RunAtLoad": true,
            "KeepAlive": false,
            // launchd sends SIGTERM when the job is removed, and SIGKILL after this many seconds.
            "ExitTimeOut": 20,
            "StandardOutPath": daemonLog.path,
            "StandardErrorPath": daemonLog.path,
        ]
    }

    /// The definition the daemon reads: the real file, or the real file with `launch` changed
    /// to `/bin/bash` (R17). The install part is never changed.
    static func definition(real: Data, agent: Agent) throws -> Data {
        guard agent == .bash else { return real }
        guard var object = try JSONSerialization.jsonObject(with: real) as? [String: Any],
            var launch = object["launch"] as? [String: Any]
        else { throw ScenarioFailure("The agent definition has no launch object.") }
        launch["argv"] = ["/bin/bash"]
        launch["rootEnv"] = [:] as [String: String]
        object["launch"] = launch
        return try JSONSerialization.data(
            withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
    }
}

/// One scenario's daemon and root.
final class HostSession: @unchecked Sendable {
    let layout: RunLayout
    let host: HostContext
    private let closed = Mutex(false)
    private let programs = Mutex<[DrivenProgram]>([])
    private let sources = Mutex<[any DispatchSourceSignal]>([])
    private let registered = Mutex(false)

    var aviaryd: URL { host.repo.cli.deletingLastPathComponent().appendingPathComponent("aviaryd") }
    var userID: uid_t { getuid() }

    init(layout: RunLayout, host: HostContext) {
        self.layout = layout
        self.host = host
    }

    /// Makes the root, starts the daemon and waits until `aviary ps` answers. On any failure the
    /// session is closed before the error leaves.
    static func open(host: HostContext, agent: RunLayout.Agent, warmUp: [String]) async throws
        -> HostSession
    {
        let token = String(UUID().uuidString.lowercased().prefix(8))
        let layout = RunLayout(
            home: host.home, scenario: host.info.name, token: token, agent: agent,
            roots: host.roots)
        if let refusal = layout.refusal() { throw ScenarioFailure(refusal) }
        let session = HostSession(layout: layout, host: host)
        session.watchSignals()
        do {
            try await session.start(warmUp: warmUp)
        } catch {
            session.closeNow()
            throw error
        }
        return session
    }

    private func start(warmUp: [String]) async throws {
        let fm = FileManager.default
        for binary in [host.repo.cli, aviaryd] {
            try require(
                fm.isExecutableFile(atPath: binary.path),
                "\(binary.path) is missing; run `swift build --product aviary --product aviaryd`.")
        }
        try host.guardian.check(.build, what: "\(host.info.name) setup")
        for url in [
            layout.base, layout.configRoot, layout.cliHome, layout.outside, layout.dataRoot,
        ] {
            try fm.createDirectory(
                at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        try makeContents()
        // The daemon needs the virtualization entitlement, as the runner itself does.
        let sign = try runCommand(
            "/usr/bin/codesign",
            [
                "--force", "--sign", "-", "--entitlements",
                host.repo.root.appendingPathComponent("packaging/aviaryd.entitlements").path,
                aviaryd.path,
            ])
        try require(sign.status == 0, "codesign of aviaryd failed: \(sign.output)")

        // The base image, with the real guest. The daemon is not running yet, so it can take the
        // data folder's lock.
        let base = try DrivenProgram.start(
            aviaryd.path,
            [
                "base", "build", "--root", layout.configRoot.path, "--data-root",
                layout.dataRoot.path, "--app-contents", layout.contents.path,
            ], environment: cliEnvironment(), mode: .pipes)
        track(base)
        let began = ContinuousClock.now
        let baseExit = try await base.waitForExit(timeout: .seconds(3600))
        host.log.event(
            "base-image",
            [
                "status": .int(Int64(baseExit.shellStatus)),
                "seconds": .seconds(ContinuousClock.now - began),
            ])
        try require(
            baseExit.shellStatus == 0,
            "aviaryd base build ended with \(baseExit): \(base.text.suffix(400)) \(base.errorText.suffix(400))"
        )

        try resetProject([("README.md", "Aviary run scenario project\n")])
        try await startDaemon()
        // Warm-up: builds the project image and proves the path once, outside every timing.
        let warm = try spawn(["run", "--wait-image", "--no-banner", "--"] + warmUp, mode: .pipes)
        let warmBegan = ContinuousClock.now
        let warmExit = try await warm.waitForExit(timeout: .seconds(3600))
        host.log.event(
            "warm-up",
            [
                "status": .int(Int64(warmExit.shellStatus)),
                "seconds": .seconds(ContinuousClock.now - warmBegan),
            ])
        try require(
            warmExit.shellStatus == 0,
            "The warm-up run ended with \(warmExit): \(warm.text.suffix(400)) \(warm.errorText.suffix(600))"
        )
    }

    /// Empties the project folder and writes `files` (relative path, text) into it.
    func resetProject(_ files: [(String, String)]) throws {
        let fm = FileManager.default
        try? fm.removeItem(at: layout.projectRoot)
        try fm.createDirectory(
            at: layout.projectRoot, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        for (path, text) in files {
            let url = layout.projectRoot.appendingPathComponent(path)
            try fm.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }
    }

    /// The symlinks of an app's `Contents` folder, pointing at the built files (R17).
    private func makeContents() throws {
        let fm = FileManager.default
        let repo = host.repo
        let go = repo.root.appendingPathComponent(".build/go", isDirectory: true)
        let guest = layout.contents.appendingPathComponent("Resources/guest", isDirectory: true)
        let agents = layout.contents.appendingPathComponent("Resources/agents", isDirectory: true)
        let helpers = layout.contents.appendingPathComponent("Helpers", isDirectory: true)
        for url in [guest, agents, helpers] {
            try fm.createDirectory(at: url, withIntermediateDirectories: true)
        }
        let links: [(URL, URL)] = [
            (
                guest.appendingPathComponent("aviary-guest-linux-arm64"),
                go.appendingPathComponent("aviary-guest")
            ),
            (guest.appendingPathComponent("aviary-guest.service"), repo.guestUnit),
            (layout.contents.appendingPathComponent("Resources/cloud-init"), repo.templates),
            (helpers.appendingPathComponent("avx-imagebuilder"), repo.imageBuilder),
            (helpers.appendingPathComponent("av-netstack"), repo.netstack),
        ]
        for (link, target) in links {
            try require(
                fm.fileExists(atPath: target.path),
                "\(target.path) is missing; run `make build-go`.")
            try fm.createSymbolicLink(at: link, withDestinationURL: target)
        }
        let real = try Data(contentsOf: repo.agents.appendingPathComponent("claude-code.json"))
        let used = try RunLayout.definition(real: real, agent: layout.agent)
        try used.write(to: agents.appendingPathComponent("claude-code.json"))
    }

    private func startDaemon() async throws {
        let plist = try PropertyListSerialization.data(
            fromPropertyList: layout.daemonPlist(aviaryd: aviaryd.path), format: .xml, options: 0)
        try plist.write(to: layout.plist)
        registered.withLock { $0 = true }
        let boot = try runCommand(
            "/bin/launchctl", ["bootstrap", "gui/\(userID)", layout.plist.path])
        try require(boot.status == 0, "launchctl bootstrap failed: \(boot.output)")
        host.log.event(
            "daemon", ["service": .string(layout.service), "label": .string(layout.label)])
        let clock = ContinuousClock()
        let end = clock.now.advanced(by: .seconds(60))
        var last = ""
        while clock.now < end {
            let ps = try spawn(["ps"], mode: .pipes)
            if let status = try? await ps.waitForExit(timeout: .seconds(15)),
                status.shellStatus == 0
            {
                return
            }
            last = ps.errorText + ps.text
            try await Task.sleep(for: .milliseconds(500))
        }
        let log = (try? String(contentsOf: layout.daemonLog, encoding: .utf8)) ?? ""
        throw ScenarioFailure(
            "`aviary ps` did not answer in 60 s: \(last.suffix(300)) Daemon log: \(log.suffix(600))"
        )
    }

    // MARK: Driving

    /// The environment of the driven `aviary`: the scenario's root and home, nothing else.
    func cliEnvironment() -> [String: String] {
        [
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": layout.cliHome.path,
            "AVIARY_ROOT": layout.configRoot.path, "TERM": "xterm-256color",
            "LANG": "en_US.UTF-8",
        ]
    }

    func track(_ program: DrivenProgram) { programs.withLock { $0.append(program) } }

    /// Starts `aviary <arguments>` in the project folder (or `directory`).
    func spawn(_ arguments: [String], mode: DriverMode, directory: URL? = nil) throws
        -> DrivenProgram
    {
        let program = try DrivenProgram.start(
            host.repo.cli.path, arguments, environment: cliEnvironment(),
            directory: directory ?? layout.projectRoot, mode: mode)
        track(program)
        return program
    }

    /// The ids in the first column of `aviary ps`.
    func activeRunIDs() async throws -> [String] {
        let ps = try spawn(["ps"], mode: .pipes)
        let status = try await ps.waitForExit(timeout: .seconds(20))
        try require(status.shellStatus == 0, "`aviary ps` ended with \(status): \(ps.errorText)")
        return ps.text.split(separator: "\n").dropFirst().compactMap {
            $0.split(separator: " ").first.map(String.init)
        }.filter { $0 != "No" }
    }

    // MARK: Ending

    /// Stops the daemon and removes the root. Safe to call twice and from a signal handler.
    func closeNow() {
        guard
            closed.withLock({ state -> Bool in
                defer { state = true }
                return !state
            })
        else { return }
        for program in programs.withLock({ $0 }) where program.exited == nil {
            kill(program.pid, SIGKILL)
        }
        if registered.withLock({ $0 }) {
            // launchd sends SIGTERM and SIGKILL after the plist's ExitTimeOut.
            _ = try? runCommand("/bin/launchctl", ["bootout", "gui/\(userID)/\(layout.label)"])
        }
        // A last check: nothing started from this root may be left.
        _ = try? runCommand(
            "/usr/bin/pkill", ["-KILL", "-f", "serve --root \(layout.configRoot.path)"])
        try? FileManager.default.removeItem(at: layout.base)
        try? FileManager.default.removeItem(at: layout.projectRoot)
        for source in sources.withLock({ $0 }) { source.cancel() }
    }

    func close() async { closeNow() }

    /// SIGINT and SIGTERM end the daemon and remove the root before the runner exits.
    private func watchSignals() {
        let made = [SIGINT, SIGTERM].map { number -> any DispatchSourceSignal in
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
            source.setEventHandler { [self] in
                printError(
                    "\(host.info.name): interrupted; stopping the daemon and removing the root")
                closeNow()
                exit(130)
            }
            source.resume()
            return source
        }
        sources.withLock { $0 = made }
    }
}

extension RunnerCommand {
    /// Runs a hosted scenario: no in-process harness, only the roots of R3 and a result file.
    static func runHosted(_ scenario: any HostScenario, environment: [String: String], home: URL)
        async -> Int32
    {
        let info = scenario.info
        let roots = IntegrationRoots(home: home)
        if let refusal = roots.refusal() {
            printError(refusal)
            return 64
        }
        do {
            for url in [roots.root, roots.results, roots.work] {
                try FileManager.default.createDirectory(
                    at: url, withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700])
            }
            let file = roots.results.appendingPathComponent(
                "\(info.name)-\(UUID().uuidString.lowercased()).jsonl")
            let log = try ResultLog(scenario: info.name, file: file)
            defer { log.close() }
            let repo = try RepoPaths.locate(environment)
            let host = HostContext(
                info: info, environment: environment, home: home, roots: roots, repo: repo,
                log: log,
                guardian: BootGuard(
                    load: SystemLoad(), disk: SystemDisk(), folder: roots.root, log: log))
            do {
                try await scenario.runHosted(host)
            } catch {
                log.event("end", ["passed": false, "problems": .list([String(describing: error)])])
                printError("\(info.name): FAILED\n  - \(error)\nResult file: \(file.path)")
                return 1
            }
            log.event("end", ["passed": true])
            print("\(info.name): passed\nResult file: \(file.path)")
            return 0
        } catch {
            printError("\(info.name): could not start: \(error)")
            return 1
        }
    }
}
