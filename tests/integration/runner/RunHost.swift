import AviaryKit
import CryptoKit
import Darwin
import Foundation
import Synchronization

// What the run scenarios share: the scenario's own temporary root, the daemon
// as the runner's service, the test agent definition, and the built `aviary`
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
    /// The agent used for the run: bash through the real install part, or the real one.
    /// `signedOut` is the real definition without its API rules and its sign-in, for a run
    /// that sends nothing to the model API: a run whose rules need a sign-in is refused without
    /// one, and the runner stores no credential.
    enum Agent: String, Sendable { case bash, real, signedOut }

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
    /// The home the driven `aviary` sees. `HOME` and `CFFIXED_USER_HOME` both point here, so
    /// Foundation's `NSHomeDirectory()` cannot fall back to the real one.
    var cliHome: URL { base.appendingPathComponent("home", isDirectory: true) }
    /// A file outside the project that the guest must never see.
    var outside: URL { base.appendingPathComponent("outside", isDirectory: true) }
    var plist: URL { base.appendingPathComponent("daemon.plist") }
    /// The runner's pid, so a later runner can tell a dead scenario from a live one.
    var pidFile: URL { base.appendingPathComponent("runner.pid") }
    var daemonLog: URL { base.appendingPathComponent("daemon.log") }
    var label: String { RunLayout.label(token: token) }
    static let labelPrefix = "com.iraven.aviary.test."
    static func label(token: String) -> String { labelPrefix + token }
    /// The Mach service name the daemon and the CLI both compute from the root.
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
    /// to `/bin/bash`. The install part is never changed.
    static func definition(real: Data, agent: Agent) throws -> Data {
        if agent == .real { return real }
        guard var object = try JSONSerialization.jsonObject(with: real) as? [String: Any],
            var launch = object["launch"] as? [String: Any]
        else { throw ScenarioFailure("The agent definition has no launch object.") }
        if agent == .signedOut {
            object["rules"] = nil
            object["credentials"] = nil
            return try JSONSerialization.data(
                withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
        }
        launch["argv"] = ["/bin/bash"]
        launch["rootEnv"] = [:] as [String: String]
        // The real agent's switches mean nothing to bash (`--dangerously-skip-permissions`
        // would end it at once).
        launch["skipPermissionsArgs"] = [] as [String]
        object["launch"] = launch
        // The real agent's MCP switch (`--mcp-config=<file>`, added for every run for the
        // browser server) ends bash at once, so the bash definition has none.
        if var context = object["context"] as? [String: Any] {
            context["mcpArgs"] = nil
            object["context"] = context
        }
        // Bash sends nothing to the model API, so the definition's own rules and the
        // credential they need are left out.
        object["rules"] = nil
        object["credentials"] = nil
        return try JSONSerialization.data(
            withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
    }
}

/// One scenario's daemon and root.
final class HostSession: @unchecked Sendable {
    let layout: RunLayout
    let host: HostContext
    /// What the clean-up needs, under one lock so a program cannot be added after the snapshot.
    private struct State {
        var closed = false
        var registered = false
        var programs: [DrivenProgram] = []
    }
    private let state = Mutex(State())
    /// Held for the whole clean-up. A second caller waits here until the first has finished.
    private let cleaned = Mutex(false)
    private let sources = Mutex<[any DispatchSourceSignal]>([])
    /// Run first in the clean-up, while the daemon still answers.
    private let closers = Mutex<[@Sendable () -> Void]>([])

    /// The daemon as `swift build` made it, and the copy the scenario runs. The copy lies in
    /// `Contents/MacOS` as in the app bundle, so the daemon finds `Resources/geoip.bin`.
    private var builtAviaryd: URL {
        host.repo.cli.deletingLastPathComponent().appendingPathComponent("aviaryd")
    }
    var aviaryd: URL { layout.contents.appendingPathComponent("MacOS/aviaryd") }
    var userID: uid_t { getuid() }

    init(layout: RunLayout, host: HostContext) {
        self.layout = layout
        self.host = host
        keepConsoles()
    }

    /// A run VM's folder is deleted when the run ends, and its console log is the only trace of
    /// what the guest did. Until the session closes, this copies every VM's console log into
    /// the results folder a few times a second.
    private func keepConsoles() {
        let vms = layout.dataRoot.appendingPathComponent("vms")
        let results = host.roots.results
        let name = host.info.name
        Task.detached { [weak self] in
            let fm = FileManager.default
            while let self, !self.state.withLock({ $0.closed }) {
                for vm in (try? fm.contentsOfDirectory(atPath: vms.path)) ?? [] {
                    let log = vms.appendingPathComponent(vm).appendingPathComponent("console.log")
                    guard let data = try? Data(contentsOf: log) else { continue }
                    try? data.write(
                        to: results.appendingPathComponent("\(name)-\(vm)-console.log"))
                }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    /// Makes the root, starts the daemon and waits until `aviary ps` answers. On any failure the
    /// session is closed before the error leaves.
    static func open(
        host: HostContext, agent: RunLayout.Agent, warmUp: [String],
        warmUpOptions: [String] = [],
        beforeWarmUp: ((HostSession) async throws -> Void)? = nil
    ) async throws
        -> HostSession
    {
        let token = String(UUID().uuidString.lowercased().prefix(8))
        let layout = RunLayout(
            home: host.home, scenario: host.info.name, token: token, agent: agent,
            roots: host.roots)
        if let refusal = layout.refusal() { throw ScenarioFailure(refusal) }
        // Before this session registers anything: remove what dead runners left behind.
        RunSweep.sweep(home: host.home, uid: getuid(), log: host.log)
        let session = HostSession(layout: layout, host: host)
        session.watchSignals()
        do {
            try await session.start(
                warmUp: warmUp, options: warmUpOptions, beforeWarmUp: beforeWarmUp)
        } catch {
            session.closeNow()
            throw error
        }
        return session
    }

    private func start(
        warmUp: [String], options: [String] = [],
        beforeWarmUp: ((HostSession) async throws -> Void)? = nil
    ) async throws {
        let fm = FileManager.default
        for binary in [host.repo.cli, builtAviaryd] {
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
        try Data("\(getpid())\n".utf8).write(to: layout.pidFile)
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

        try await buildBase()

        try resetProject([("README.md", "Aviary run scenario project\n")])
        try await startDaemon()
        // Warm-up: builds the project image and proves the path once, outside every timing.
        // A scenario whose agent needs a sign-in stores it here, before the first run.
        try await beforeWarmUp?(self)
        let warm = try spawn(
            ["run"] + options + ["--wait-image", "--no-banner", "--"] + warmUp, mode: .pipes)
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

    /// Set to 1 to skip the base build when an earlier scenario already built the base from the
    /// same guest, unit, templates and agent definition (`README.md`).
    static let reuseBaseVariable = "AVIARY_IT_REUSE_BASE"

    /// The SHA-256 over what goes into the base image: the guest, its unit, the templates and
    /// the repository's agent definition, whose install part no scenario changes.
    private func baseStamp() throws -> String {
        let fm = FileManager.default
        var hash = SHA256()
        let definition = host.repo.agents.appendingPathComponent("claude-code.json")
        let roots = ["Resources/guest", "Resources/cloud-init"].map {
            layout.contents.appendingPathComponent($0, isDirectory: true)
        }
        var files = [definition]
        for root in roots {
            files += try fm.subpathsOfDirectory(atPath: root.path).sorted()
                .map { root.appendingPathComponent($0) }
        }
        for file in files {
            guard let data = fm.contents(atPath: file.path) else { continue }
            hash.update(data: Data("\(file.lastPathComponent)\n\(data.count)\n".utf8))
            hash.update(data: data)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// The base image, with the real guest. The daemon is not running yet, so it can take the
    /// data folder's lock.
    private func buildBase() async throws {
        let stampFile = layout.dataRoot.appendingPathComponent("it-base-stamp")
        let stamp = try baseStamp()
        if host.environment[Self.reuseBaseVariable] == "1",
            (try? String(contentsOf: stampFile, encoding: .utf8)) == stamp
        {
            host.log.event("base-image", ["reused": .bool(true)])
            return
        }
        let base = try DrivenProgram.start(
            aviaryd.path,
            [
                "base", "build", "--root", layout.configRoot.path, "--data-root",
                layout.dataRoot.path, "--app-contents", layout.contents.path,
            ], environment: cliEnvironment(), mode: .pipes)
        try track(base)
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
        try Data(stamp.utf8).write(to: stampFile)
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

    /// The gateway helpers copied from `.build/go` to `Contents/Helpers`: the same list the app
    /// bundle gets (`project.yml`, the `for h in ...` loop), so the daemon finds each one in
    /// both. A test keeps the two lists equal.
    static let goHelpers = [
        "av-netstack", "av-proxy", "av-injector", "av-diff", "av-registry", "av-remote",
    ]

    /// What else the app bundle holds in `Contents/Resources` that the daemon reads: the name
    /// there and the source in the repository (`project.yml`). A test keeps the two equal.
    static let appResources: [(name: String, source: String)] = [
        ("built-in-rules", "apps/Aviary/Resources/built-in-rules"),
        ("hook-sets", "apps/Aviary/Resources/hook-sets"),
        ("geoip.bin", "apps/Aviary/DesignSystem/Colors.xcassets/GeoIP.dataset/geoip.bin"),
    ]

    /// The copies of an app's `Contents` folder, made from the built files.
    private func makeContents() throws {
        let fm = FileManager.default
        let repo = host.repo
        let go = repo.root.appendingPathComponent(".build/go", isDirectory: true)
        let guest = layout.contents.appendingPathComponent("Resources/guest", isDirectory: true)
        let agents = layout.contents.appendingPathComponent("Resources/agents", isDirectory: true)
        let helpers = layout.contents.appendingPathComponent("Helpers", isDirectory: true)
        let daemon = aviaryd.deletingLastPathComponent()
        for url in [guest, agents, helpers, daemon] {
            try fm.createDirectory(at: url, withIntermediateDirectories: true)
        }
        let copies: [(URL, URL)] =
            [
                (
                    guest.appendingPathComponent("aviary-guest-linux-arm64"),
                    go.appendingPathComponent("aviary-guest")
                ),
                (guest.appendingPathComponent("aviary-guest.service"), repo.guestUnit),
                (layout.contents.appendingPathComponent("Resources/cloud-init"), repo.templates),
                (helpers.appendingPathComponent("avx-imagebuilder"), repo.imageBuilder),
                (layout.contents.appendingPathComponent("Resources/sandbox"), repo.sandbox),
                (layout.contents.appendingPathComponent("Resources/rules"), repo.rules),
                (aviaryd, builtAviaryd),
            ]
            + Self.appResources.map {
                (
                    layout.contents.appendingPathComponent("Resources/\($0.name)"),
                    repo.root.appendingPathComponent($0.source)
                )
            }
            + Self.goHelpers.map {
                (helpers.appendingPathComponent($0), go.appendingPathComponent($0))
            }
        for (link, target) in copies {
            try require(
                fm.fileExists(atPath: target.path),
                "\(target.path) is missing; run `make build-go`.")
            // Copies, not links: the sandboxed image builder and the helpers read only below
            // `Contents`, by real path.
            try fm.copyItem(at: target.resolvingSymlinksInPath(), to: link)
        }
        let real = try Data(contentsOf: repo.agents.appendingPathComponent("claude-code.json"))
        let used = try RunLayout.definition(real: real, agent: layout.agent)
        try used.write(to: agents.appendingPathComponent("claude-code.json"))
        // The real Codex definition too, for the scenarios that run it.
        if layout.agent == .real {
            try fm.copyItem(
                at: repo.agents.appendingPathComponent("codex.json"),
                to: agents.appendingPathComponent("codex.json"))
        }
    }

    /// Puts another build of a helper into this scenario's own `Contents/Helpers`, for the runs
    /// that start from now on. The image builds use the helpers too, so they come first.
    func replaceHelper(_ name: String, with build: String) throws {
        let fm = FileManager.default
        let source = host.repo.root.appendingPathComponent(".build/go/\(build)")
        try require(
            fm.fileExists(atPath: source.path),
            "\(source.path) is missing; run `make integration-build`.")
        let helper = layout.contents.appendingPathComponent("Helpers/\(name)")
        try fm.removeItem(at: helper)
        try fm.copyItem(at: source, to: helper)
        host.log.event("helper", ["name": .string(name), "build": .string(build)])
    }

    private func startDaemon() async throws {
        let plist = try PropertyListSerialization.data(
            fromPropertyList: layout.daemonPlist(aviaryd: aviaryd.path), format: .xml, options: 0)
        try plist.write(to: layout.plist)
        let open = state.withLock { s -> Bool in
            if s.closed { return false }
            s.registered = true
            return true
        }
        try require(open, "The session is closed; the daemon is not started.")
        let boot = try runCommand(
            "/bin/launchctl", ["bootstrap", "gui/\(userID)", layout.plist.path])
        try require(boot.status == 0, "launchctl bootstrap failed: \(boot.output)")
        // A clean-up that ran between the check and the bootstrap missed this job: remove it now.
        if state.withLock({ $0.closed }) {
            RunSweep.stopJob(label: layout.label, uid: userID)
            throw ScenarioFailure("The session was closed while the daemon started.")
        }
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
            "CFFIXED_USER_HOME": layout.cliHome.path, "AVIARY_ROOT": layout.configRoot.path,
            "TERM": "xterm-256color",
            "LANG": "en_US.UTF-8",
        ]
    }

    /// Remembers a program so the clean-up can stop it. After the session is closed the program
    /// is killed at once and this throws.
    func track(_ program: DrivenProgram) throws {
        let added = state.withLock { s -> Bool in
            if s.closed { return false }
            s.programs.append(program)
            return true
        }
        if !added {
            kill(program.pid, SIGKILL)
            throw ScenarioFailure("The session is closed; no more programs can be started.")
        }
    }

    /// Starts `aviary <arguments>` in the project folder (or `directory`).
    func spawn(_ arguments: [String], mode: DriverMode, directory: URL? = nil) throws
        -> DrivenProgram
    {
        try require(!state.withLock({ $0.closed }), "The session is closed; nothing is started.")
        let program = try DrivenProgram.start(
            host.repo.cli.path, arguments, environment: cliEnvironment(),
            directory: directory ?? layout.projectRoot, mode: mode)
        try track(program)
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

    /// Stops the daemon and removes the root. Safe to call twice and from a signal handler. A
    /// second caller waits until the clean-up in progress has finished.
    func closeNow() {
        cleaned.withLock { done in
            if done { return }
            defer { done = true }
            let (programs, registered) = state.withLock { s -> ([DrivenProgram], Bool) in
                s.closed = true
                return (s.programs, s.registered)
            }
            for program in programs where program.exited == nil {
                kill(program.pid, SIGKILL)
            }
            for closer in closers.withLock({ $0 }) { closer() }
            if registered { RunSweep.stopJob(label: layout.label, uid: userID) }
            // The daemon's log is the only trace of a daemon fault, so it outlives the root.
            let kept = host.roots.results.appendingPathComponent(
                "\(host.info.name)-\(layout.label)-daemon.log")
            try? FileManager.default.removeItem(at: kept)
            try? FileManager.default.copyItem(at: layout.daemonLog, to: kept)
            // The daemon has stopped, so it makes no key after this. The folder is the record of
            // the keys: when one stays, the folder stays too and the next start tries again.
            let left =
                registered
                ? RunSweep.removeKeys(root: layout.configRoot, home: layout.home) : []
            if left.isEmpty {
                try? FileManager.default.removeItem(at: layout.base)
            } else {
                printError("Keychain items of this run are left: \(left)")
            }
            try? FileManager.default.removeItem(at: layout.projectRoot)
            for source in sources.withLock({ $0 }) { source.cancel() }
        }
    }

    func close() async { closeNow() }

    /// Adds work for the clean-up, also when a later step of `open` fails or the runner is
    /// interrupted. The daemon still answers then.
    func beforeClose(_ work: @escaping @Sendable () -> Void) {
        closers.withLock { $0.append(work) }
    }

    /// SIGINT, SIGTERM, SIGHUP and SIGQUIT run the whole clean-up, then end the runner here, so
    /// the main path cannot exit before the clean-up has finished.
    private func watchSignals() {
        let made = [SIGINT, SIGTERM, SIGHUP, SIGQUIT].map { number -> any DispatchSourceSignal in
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
    /// Runs a hosted scenario: no in-process harness, only the integration roots and a result file.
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
            let guardian = BootGuard(
                load: SystemLoad(), disk: SystemDisk(), folder: roots.root, log: log)
            // The same rule as the other scenarios: the load is still read and recorded, but it
            // does not refuse a boot. Free disk is always checked.
            if environment["AVIARY_LOAD_WARN_ONLY"] == "1" { guardian.setLoadCheck(false) }
            let host = HostContext(
                info: info, environment: environment, home: home, roots: roots, repo: repo,
                log: log, guardian: guardian)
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

/// Clean-up of what a dead runner left behind, and the launchd job helpers.
enum RunSweep {
    /// The 8 hex characters at the end of `aviary-m2-<scenario>-<token>`, or nil.
    static func token(ofFolder name: String) -> String? {
        guard name.hasPrefix("aviary-m2-"), let dash = name.lastIndex(of: "-") else { return nil }
        let token = String(name[name.index(after: dash)...])
        let hex = Set("0123456789abcdef")
        guard token.count == 8, token.allSatisfy({ hex.contains($0) }) else { return nil }
        return token
    }

    /// False only when the system says no such process exists.
    static func isAlive(_ pid: pid_t) -> Bool {
        if pid <= 0 { return false }
        if kill(pid, 0) == 0 { return true }
        return errno != ESRCH
    }

    /// Whether a folder may be removed: its runner is dead, or it has no pid file and is older
    /// than one hour. A live runner's folder is never stale.
    static func isStale(pid: pid_t?, age: TimeInterval) -> Bool {
        if let pid { return !isAlive(pid) }
        return age > 3600
    }

    /// The pid in the output of `launchctl print`, from the line `pid = <number>`.
    static func pid(inPrint output: String) -> pid_t? {
        for line in output.split(separator: "\n") {
            let text = line.trimmingCharacters(in: .whitespaces)
            if text.hasPrefix("pid = "), let value = pid_t(text.dropFirst(6)) { return value }
        }
        return nil
    }

    /// Boots the job out and kills its process by pid, only if that pid is still alive after the
    /// boot-out. When no pid can be read nothing is killed.
    static func stopJob(label: String, uid: uid_t) {
        let target = "gui/\(uid)/\(label)"
        var job: pid_t?
        if let printed = try? runCommand("/bin/launchctl", ["print", target]), printed.status == 0 {
            job = pid(inPrint: printed.output)
        }
        // launchd sends SIGTERM and SIGKILL after the plist's ExitTimeOut.
        _ = try? runCommand("/bin/launchctl", ["bootout", target])
        // The pid may belong to another program by now: kill it only if it still is `aviaryd`.
        if let job, isAlive(job), isDaemon(job) { kill(job, SIGKILL) }
    }

    /// Whether the program at a pid is an `aviaryd` binary, by its path.
    static func isDaemon(_ pid: pid_t) -> Bool {
        var buffer = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return false }
        return String(cString: buffer).hasSuffix("/aviaryd")
    }

    /// Removes the Keychain items of the daemon of the scenario root `root`. Returns what failed.
    static func removeKeys(
        root: URL, home: URL, security: TestRootKeys.Security = TestRootKeys.systemSecurity
    ) -> [String] {
        do {
            return try TestRootKeys(root: root, home: home).remove(security: security)
        } catch { return ["\(error)"] }
    }

    /// Removes `~/Library/Caches/aviary-m2-*` folders of dead runners, boots out their jobs and
    /// removes the Keychain items of their daemons. Touches nothing else.
    static func sweep(
        home: URL, uid: uid_t, log: ResultLog,
        security: TestRootKeys.Security = TestRootKeys.systemSecurity
    ) {
        let fm = FileManager.default
        let caches = home.appendingPathComponent("Library/Caches", isDirectory: true)
        for name in (try? fm.contentsOfDirectory(atPath: caches.path)) ?? []
        where name.hasPrefix("aviary-m2-") && token(ofFolder: name) != nil {
            let folder = caches.appendingPathComponent(name, isDirectory: true)
            let attributes = try? fm.attributesOfItem(atPath: folder.path)
            // A link or a plain file is not one of ours.
            guard attributes?[.type] as? FileAttributeType == .typeDirectory else { continue }
            let recorded =
                (try? String(
                    contentsOf: folder.appendingPathComponent("runner.pid"),
                    encoding: .utf8))
                .flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            let modified = (attributes?[.modificationDate] as? Date) ?? Date()
            guard isStale(pid: recorded, age: Date().timeIntervalSince(modified)) else { continue }
            var label: String?
            if let data = try? Data(contentsOf: folder.appendingPathComponent("daemon.plist")),
                let plist = try? PropertyListSerialization.propertyList(from: data, format: nil)
                    as? [String: Any], let found = plist["Label"] as? String
            {
                label = found
            } else if let token = token(ofFolder: name) {
                label = RunLayout.label(token: token)
            }
            if let label, label.hasPrefix(RunLayout.labelPrefix) {
                stopJob(label: label, uid: uid)
            }
            // Only a folder with a plist had a daemon, so only that one has keys. The folder goes
            // last: it is what a later start finds the keys by.
            if fm.fileExists(atPath: folder.appendingPathComponent("daemon.plist").path) {
                let left = removeKeys(
                    root: folder.appendingPathComponent("root", isDirectory: true), home: home,
                    security: security)
                guard left.isEmpty else {
                    printError("Keychain items of a killed run are left: \(left)")
                    continue
                }
            }
            try? fm.removeItem(at: folder)
            log.event("sweep", ["folder": .string(name)])
        }
    }
}
