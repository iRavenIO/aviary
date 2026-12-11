import AviaryConfig
import AviaryGateway
import AviaryImages
import AviaryKit
import AviaryStorage
import AviaryTelemetry
import AviaryVM
import Darwin
import Foundation
import GRDB
import Synchronization

// What one scenario run works with: the roots of R3, the real VM manager and build driver over
// the integration data folder, the guards, the result file, and the boot helpers.

// MARK: Repository

/// The files of the repository the runner uses. Built by `make build-go` (Go binaries) and
/// kept in the tree (templates, unit, agents, fixtures).
struct RepoPaths: Sendable {
    let root: URL

    var healthGuest: URL { root.appendingPathComponent(".build/go/aviary-guest-health") }
    var imageBuilder: URL { root.appendingPathComponent(".build/go/avx-imagebuilder") }
    var helpers: URL { root.appendingPathComponent(".build/go", isDirectory: true) }
    /// The image builder in its sandbox. The repository root stands in for
    /// `Contents/Resources`: the templates, the guest binary and the unit file all lie in it.
    var imageBuilderTool: HelperImageBuilder {
        HelperImageBuilder(
            executable: imageBuilder,
            sandboxProfile: sandbox.appendingPathComponent(HelperImageBuilder.profileName),
            inputs: root)
    }
    var sandbox: URL { root.appendingPathComponent("sandbox", isDirectory: true) }
    var rules: URL {
        root.appendingPathComponent("apps/Aviary/Resources/rules", isDirectory: true)
    }
    var guestUnit: URL {
        root.appendingPathComponent("guest/linux/packaging/aviary-guest.service")
    }
    var templates: URL { root.appendingPathComponent("imagebuilder/templates", isDirectory: true) }
    var agents: URL {
        root.appendingPathComponent("apps/Aviary/Resources/agents", isDirectory: true)
    }
    var fixtures: URL { root.appendingPathComponent("tests/fixtures/images", isDirectory: true) }
    var guestModule: URL { root.appendingPathComponent("guest/linux", isDirectory: true) }

    /// `aviary`, built beside this runner by `swift build`.
    var cli: URL {
        URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
            .deletingLastPathComponent().appendingPathComponent("aviary")
    }

    /// The Go of the Makefile.
    static func goTool(_ environment: [String: String]) -> String {
        environment["GO"] ?? "/opt/homebrew/bin/go"
    }

    /// The app version of `project.yml`, which the Makefile stamps into the guest.
    var appVersion: String {
        let text =
            (try? String(contentsOf: root.appendingPathComponent("project.yml"), encoding: .utf8))
            ?? ""
        if let match = text.firstMatch(of: #/MARKETING_VERSION: "([^"]+)"/#) {
            return String(match.1)
        }
        return "0.0.0"
    }

    /// The repository: `AVIARY_REPO`, else the first folder up from the working folder or from
    /// this executable that holds `Package.swift` and `tests/integration/runner`.
    static func locate(_ environment: [String: String]) throws -> RepoPaths {
        var starts: [URL] = []
        if let given = environment["AVIARY_REPO"] { starts.append(URL(fileURLWithPath: given)) }
        starts.append(URL(fileURLWithPath: FileManager.default.currentDirectoryPath))
        starts.append(URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath())
        for start in starts {
            var url = start.standardizedFileURL
            while url.path != "/" {
                let marker = url.appendingPathComponent("tests/integration/runner")
                if FileManager.default.fileExists(
                    atPath: url.appendingPathComponent("Package.swift").path),
                    FileManager.default.fileExists(atPath: marker.path)
                {
                    return RepoPaths(root: url)
                }
                url = url.deletingLastPathComponent()
            }
        }
        throw ScenarioFailure(
            "The runner could not find the repository; run it from the repository or set "
                + "AVIARY_REPO.")
    }
}

// MARK: Boot hooks

/// What happens around every boot, for run VMs and build VMs alike: the guard, the console
/// copy and health scan, and the record of the configuration summary (B14).
final class BootHooks: Sendable {
    let guardian: BootGuard
    let log: ResultLog
    let findings: Findings
    let consoleFolder: URL
    private let counter = Mutex(0)
    private let lastBuild = Mutex<ConsoleWatch?>(nil)

    init(guardian: BootGuard, log: ResultLog, findings: Findings, consoleFolder: URL) {
        self.guardian = guardian
        self.log = log
        self.findings = findings
        self.consoleFolder = consoleFolder
    }

    /// A new console watch whose copy goes to `consoles/<n>-<label>.log`.
    func watch(_ label: String) -> ConsoleWatch {
        let number = counter.withLock { value -> Int in
            value += 1
            return value
        }
        let safe = label.map { $0.isLetter || $0.isNumber || $0 == "-" ? $0 : "-" }
        let file = consoleFolder.appendingPathComponent(
            String(format: "%03d-", number) + String(safe) + ".log")
        return ConsoleWatch(label: label, copyTo: file, findings: findings, log: log)
    }

    /// The watch of the last build VM started, for the facts its steps printed.
    var lastBuildWatch: ConsoleWatch? { lastBuild.withLock { $0 } }

    func setLastBuild(_ watch: ConsoleWatch) {
        lastBuild.withLock { $0 = watch }
    }

    /// Records a boot and checks the summary the VM manager wrote at the top of its console
    /// log (amendment B14: every integration boot logs the disk modes and the balloon).
    func recordBoot(_ vm: StartedVM, label: String, rosettaShare: Bool) {
        let summary = vm.configurationSummary
        log.event(
            "boot",
            [
                "vm": .string(vm.id.rawValue), "label": .string(label),
                "role": .string(vm.role.rawValue), "summary": .string(summary),
                "machineIdentifier": .string(vm.machineIdentifier.base64EncodedString()),
                "mac": .string(vm.macAddress),
            ])
        let wanted = rosettaShare ? "fileSystemDevices=1" : "fileSystemDevices=0"
        for part in ["caching=cached", "synchronization=fsync", "balloon=1", wanted]
        where !summary.contains(part) {
            findings.add("\(label): the configuration summary lacks \(part): \(summary)")
        }
    }
}

// MARK: Build VMs

/// Starts build VMs through the VM manager with the boot hooks around each (the guard before,
/// the console watch and the B14 record after). The rest is `VMManagerBuildHost`'s behaviour.
struct RunnerBuildHost: BuildVMHost {
    let manager: VMManager
    let hooks: BootHooks

    func startBuildVM(_ request: VMStartRequest, sinks: VMSinks) async throws(AviaryError)
        -> any BuildVMSession
    {
        let label = "\(request.role.rawValue)-\(request.buildId?.rawValue ?? "build")"
        do {
            try hooks.guardian.check(.boot, what: label)
        } catch {
            throw AviaryError(.capacity, message: String(describing: error))
        }
        let watch = hooks.watch(label)
        hooks.setLastBuild(watch)
        let steps = StepLines(watch: watch)
        var wrapped = sinks
        let console = sinks.console
        wrapped.console = { line in
            watch.take(line)
            console(line)
        }
        let output = sinks.guest.stepOutput
        wrapped.guest.stepOutput = { piece in
            steps.take(piece)
            output(piece)
        }
        let vm = try await manager.start(request, sinks: wrapped)
        hooks.recordBoot(vm, label: label, rosettaShare: false)
        return RunnerBuildVM(manager: manager, vm: vm, watch: watch, steps: steps)
    }
}

/// Splits step output into lines and hands each to a console watch as `step <n>: <line>`, so
/// a check step's facts are read like the probe's.
final class StepLines: Sendable {
    private let watch: ConsoleWatch
    private let pending = Mutex<[Int: [UInt8]]>([:])

    init(watch: ConsoleWatch) {
        self.watch = watch
    }

    func take(_ piece: StepOutput) {
        let lines = pending.withLock { buffers -> [String] in
            var bytes = buffers[piece.index] ?? []
            bytes.append(contentsOf: piece.data)
            var out: [String] = []
            while let newline = bytes.firstIndex(of: UInt8(ascii: "\n")) {
                out.append(String(decoding: bytes[..<newline], as: UTF8.self))
                bytes.removeSubrange(...newline)
            }
            buffers[piece.index] = bytes
            return out
        }
        for line in lines { watch.take(text: "step \(piece.index): \(line)") }
    }

    func flush() {
        let rest = pending.withLock { buffers -> [(Int, [UInt8])] in
            defer { buffers = [:] }
            return buffers.filter { !$0.value.isEmpty }.sorted { $0.key < $1.key }
        }
        for (index, bytes) in rest {
            watch.take(text: "step \(index): \(String(decoding: bytes, as: UTF8.self))")
        }
    }
}

/// A build VM of the runner, as the build driver talks to it. The same contract as the
/// product's `ManagedBuildVM`: `VMManager.stop` is the one sender of `poweroff`.
final class RunnerBuildVM: BuildVMSession {
    let manager: VMManager
    let vm: StartedVM
    let watch: ConsoleWatch
    let steps: StepLines

    init(manager: VMManager, vm: StartedVM, watch: ConsoleWatch, steps: StepLines) {
        self.manager = manager
        self.vm = vm
        self.watch = watch
        self.steps = steps
    }

    var vmID: VMID { vm.id }
    var disk: URL { vm.disk }
    var inbound: AsyncStream<GuestControlMessage> { vm.channels.inbound }

    func waitForHello() async throws(AviaryError) -> GuestHello {
        try await vm.channels.waitForHello()
    }

    func send(_ message: HostControlMessage) async throws(AviaryError) {
        try await vm.channels.send(message)
    }

    func powerOff() async -> BuildVMStop {
        defer { finish() }
        do {
            return try await manager.stop(vm.id) == .poweredOff ? .clean : .forced
        } catch {
            return .forced
        }
    }

    func stop() async -> String? {
        defer { finish() }
        do {
            try await manager.stop(vm.id)
            return nil
        } catch  where error.code == .notFound {
            return nil
        } catch {
            return error.message
        }
    }

    /// A dead `av-netstack` stops the VM with "network gateway stopped" as its fault (B16).
    func stopFault() async -> String? {
        vm.fault
    }

    private func finish() {
        steps.flush()
        watch.close()
    }
}

// MARK: Harness

/// A run VM the runner booted.
struct RunVM: Sendable {
    let vm: StartedVM
    let console: ConsoleWatch
    let label: String
    let keepVM: Bool
    /// Just before `VMManager.start` was called: the start of "time from start() to hello".
    let requestedAt: ContinuousClock.Instant
}

/// One scenario run.
final class Harness: Sendable {
    let info: ScenarioInfo
    let environment: [String: String]
    let roots: IntegrationRoots
    /// The real folders as they were when the run began (`IntegrationRoots.forbiddenSnapshot`).
    let realFoldersBefore: [String: [String]]
    let repo: RepoPaths
    let stamp: String
    /// `results/<scenario>-<stamp>/`: the result file and the console copies.
    let runFolder: URL
    let log: ResultLog
    let findings: Findings
    let hooks: BootHooks
    let folder: DataFolder
    let database: AviaryDatabase
    let manager: VMManager
    let driver: BuildDriver
    let golden: GoldenImageBuilder
    let guest: GuestBinary
    let resources: BaseImageResources
    let ids = ULIDGenerator()

    var guardian: BootGuard { hooks.guardian }
    var store: ImageStore { ImageStore(folder: folder) }

    /// The agent of the first version (ADR 0006).
    static let agentId = "claude-code"
    /// Spec is silent on the size of a run VM booted by the runner. It uses the Small profile
    /// of builds (B7), so a build and a run fit in memory together.
    static let runProfile = BuildVMProfile.small

    private init(
        info: ScenarioInfo, environment: [String: String], roots: IntegrationRoots,
        repo: RepoPaths, stamp: String, runFolder: URL, log: ResultLog, findings: Findings,
        hooks: BootHooks, folder: DataFolder, database: AviaryDatabase, manager: VMManager,
        driver: BuildDriver, guest: GuestBinary, resources: BaseImageResources
    ) {
        self.info = info
        self.environment = environment
        self.roots = roots
        self.realFoldersBefore = roots.forbiddenSnapshot()
        self.repo = repo
        self.stamp = stamp
        self.runFolder = runFolder
        self.log = log
        self.findings = findings
        self.hooks = hooks
        self.folder = folder
        self.database = database
        self.manager = manager
        self.driver = driver
        self.golden = GoldenImageBuilder(driver: driver, guest: guest)
        self.guest = guest
        self.resources = resources
    }

    /// Opens the roots of R3 and the real VM manager and build driver over them, then runs the
    /// start-up recovery of both (spec 6.4).
    static func open(
        info: ScenarioInfo, environment: [String: String], home: URL
    ) async throws -> Harness {
        let roots = IntegrationRoots(home: home)
        if let refusal = roots.refusal() { throw ScenarioFailure(refusal) }
        let repo = try RepoPaths.locate(environment)
        let folder: DataFolder
        do {
            folder = try DataFolder.open(home: home, storageRoot: roots.root.path)
            for url in [roots.results, roots.work, roots.projects] {
                try FileManager.default.createDirectory(
                    at: url, withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700])
            }
        } catch {
            throw failure(error, while: "Opening the integration root \(roots.root.path)")
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        let stamp = formatter.string(from: Date())
        let runFolder = roots.results.appendingPathComponent(
            "\(info.name)-\(stamp)", isDirectory: true)
        let consoles = runFolder.appendingPathComponent("consoles", isDirectory: true)
        do {
            try FileManager.default.createDirectory(
                at: consoles, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
        } catch {
            throw failure(error, while: "Creating \(runFolder.path)")
        }
        let log = try ResultLog(
            scenario: info.name, file: runFolder.appendingPathComponent("results.jsonl"))
        log.event(
            "start",
            [
                "task": .int(Int64(info.task)), "root": .string(roots.root.path),
                "repo": .string(repo.root.path),
            ])

        let findings = Findings()
        let guardian = BootGuard(
            load: SystemLoad(), disk: SystemDisk(), folder: roots.root, log: log)
        // A Mac that never gets quiet would block every boot. With this variable the load is
        // still read and recorded with each guard reading, but it no longer refuses a boot;
        // timings of such a run are measured under load. Free disk is always checked.
        if ProcessInfo.processInfo.environment["AVIARY_LOAD_WARN_ONLY"] == "1" {
            guardian.setLoadCheck(false)
        }
        let hooks = BootHooks(
            guardian: guardian, log: log, findings: findings, consoleFolder: consoles)
        let database: AviaryDatabase
        do {
            database = try AviaryDatabase(folder: folder)
        } catch {
            throw failure(error, while: "Opening the integration database")
        }
        // As in aviaryd: the records of every gateway go to the database, and a VM's plan is
        // found through the run or build its row names.
        let sink = RecordSink(
            database: database, log: { log.event("gateway-records", ["text": .string($0)]) })
        let network = BuildNetwork(
            helpersFolder: repo.helpers, sandboxFolder: repo.sandbox, rulesFolder: repo.rules,
            owner: GatewayPlans.owner(in: database),
            records: { sink.receive(vm: $0, record: $1) },
            log: { log.event("netstack", ["text": .string($0)]) },
            report: { log.event("gateway-stopped", ["text": .string($0)]) })
        let manager = VMManager(
            folder: folder, records: DatabaseVMRecords(database: database),
            network: network.attacher,
            events: { event in log.event("vm-event", ["event": .string(String(describing: event))])
            })
        network.stopsVMs(of: manager)
        let driver = BuildDriver(
            folder: folder, database: database,
            host: RunnerBuildHost(manager: manager, hooks: hooks),
            notes: { log.event("driver-note", ["text": .string($0)]) },
            gateways: LiveBuildGateways(network: network))
        do {
            let vms = try await manager.recoverAfterRestart()
            let builds = try await driver.recoverAfterRestart()
            log.event(
                "recovery",
                ["vms": .list(vms.map(\.rawValue)), "builds": .list(builds)])
        } catch {
            throw failure(error, while: "Start-up recovery")
        }

        guard FileManager.default.fileExists(atPath: repo.healthGuest.path) else {
            throw ScenarioFailure(
                "The health guest \(repo.healthGuest.path) is missing; run make build-go first "
                    + "(ruling R10: integration images use aviary-guest-health).")
        }
        let guest: GuestBinary
        do {
            guest = try GuestBinary.read(at: repo.healthGuest, appVersion: repo.appVersion)
        } catch {
            throw failure(error, while: "Reading the health guest")
        }
        log.event(
            "guest", ["path": .string(repo.healthGuest.path), "version": .string(guest.version)])
        let resources = BaseImageResources(
            imageBuilder: repo.imageBuilder, guestBinary: repo.healthGuest,
            guestUnit: repo.guestUnit, cloudInitTemplates: repo.templates, agents: repo.agents)
        return Harness(
            info: info, environment: environment, roots: roots, repo: repo, stamp: stamp,
            runFolder: runFolder, log: log, findings: findings, hooks: hooks, folder: folder,
            database: database, manager: manager, driver: driver, guest: guest,
            resources: resources)
    }

    // MARK: Records

    func read<T: Sendable>(
        _ action: String, _ body: @escaping @Sendable (GRDBDatabase) throws -> T
    ) async throws -> T {
        do {
            return try await database.read(body)
        } catch {
            throw failure(error, while: "Reading \(action)")
        }
    }

    func agent() throws -> AgentDefinition {
        do {
            return try resources.agentDefinition(Self.agentId)
        } catch {
            throw failure(error, while: "Reading the agent definition")
        }
    }

    /// The current Ready base image of the agent, built by `build-base`.
    func currentBase() async throws -> Image {
        let line = ImageLine.base(
            baseDefinition: EffectiveImage.linuxBase, agentId: Self.agentId, guest: .linux)
        let base = try await read("the base image") { try $0.currentImage(in: line) }
        guard let base, base.state == .ready else {
            throw ScenarioFailure(
                "There is no Ready base image in \(roots.root.path); run the build-base "
                    + "scenario first.")
        }
        return base
    }

    static func line(_ projectId: String) -> ImageLine {
        .project(projectId: projectId, agentId: agentId, guest: .linux)
    }

    func currentImage(_ projectId: String) async throws -> Image? {
        let line = Self.line(projectId)
        return try await read("the current image") { try $0.currentImage(in: line) }
    }

    func versions(_ projectId: String) async throws -> [Image] {
        let line = Self.line(projectId)
        return try await read("the image versions") { try $0.images(in: line) }
    }

    func builds(_ projectId: String) async throws -> [ImageBuild] {
        let line = Self.line(projectId)
        return try await read("the image builds") { try $0.imageBuilds(in: line) }
    }

    // MARK: Builds

    /// A Golden Image build with the build guard first. Logs the outcome and its time.
    func buildGolden(_ request: GoldenBuildRequest, label: String) async throws
        -> GoldenBuildOutcome
    {
        try guardian.check(.build, what: label)
        let started = ContinuousClock.now
        let outcome: GoldenBuildOutcome
        do {
            outcome = try await golden.build(request)
        } catch {
            throw failure(error, while: "The build \(label)")
        }
        let elapsed = ContinuousClock.now - started
        var fields: [String: ResultField] = [
            "label": .string(label), "project": .string(request.projectId),
            "seconds": .seconds(elapsed),
        ]
        switch outcome {
        case .usesBase(let base):
            fields["outcome"] = "usesBase"
            fields["image"] = .string(base.id)
        case .reused(let image):
            fields["outcome"] = "reused"
            fields["image"] = .string(image.id)
        case .built(let report):
            fields["outcome"] = .string(report.outcome.rawValue)
            fields["build"] = .string(report.buildId.rawValue)
            if let image = report.image { fields["image"] = .string(image.id) }
            if let step = report.failedStep { fields["failedStep"] = .string(step) }
            if let message = report.message { fields["message"] = .string(message) }
        }
        log.event("build", fields)
        return outcome
    }

    /// The image a build made or reused; fails for any other outcome.
    func builtImage(_ outcome: GoldenBuildOutcome, _ label: String) throws -> Image {
        switch outcome {
        case .reused(let image):
            return image
        case .built(let report):
            guard report.outcome == .built || report.outcome == .reused, let image = report.image
            else {
                throw ScenarioFailure(
                    "The build \(label) ended \(report.outcome.rawValue)"
                        + (report.failedStep.map { " at step \($0)" } ?? "")
                        + (report.message.map { ": \($0)" } ?? "") + ".")
            }
            return image
        case .usesBase:
            throw ScenarioFailure("The build \(label) used the base image instead of building.")
        }
    }

    // MARK: Run VMs

    /// Boots a run VM from `image` after the boot guard.
    func bootRun(_ image: Image, rosetta: Bool, label: String, keepVM: Bool = false)
        async throws -> RunVM
    {
        try guardian.check(.boot, what: label)
        guard let id = AnyImageID(rawValue: image.id) else {
            throw ScenarioFailure("\(image.id) is not an image id.")
        }
        let disk: URL
        do {
            disk = try store.disk(of: image)
        } catch {
            throw failure(error, while: "Finding the disk of \(image.id)")
        }
        let watch = hooks.watch(label)
        let log = self.log
        let request = VMStartRequest(
            role: .run, imageId: id, sourceDisk: disk, rosetta: rosetta,
            cpuCount: Self.runProfile.cpus, memorySize: Self.runProfile.memoryBytes,
            keepVM: keepVM)
        let sinks = VMSinks(
            console: { watch.take($0) },
            guest: GuestChannelHandlers(record: { record in
                log.event(
                    "guest-record",
                    ["vm": .string(label), "record": .string(String(describing: record))])
            }))
        let requestedAt = ContinuousClock.now
        let vm: StartedVM
        do {
            vm = try await manager.start(request, sinks: sinks)
        } catch {
            watch.close()
            throw failure(error, while: "Starting \(label)")
        }
        hooks.recordBoot(vm, label: label, rosettaShare: rosetta)
        return RunVM(vm: vm, console: watch, label: label, keepVM: keepVM, requestedAt: requestedAt)
    }

    /// Waits for the guest's `hello` and returns it with the time since `start()` was called.
    func waitForHello(_ run: RunVM, limit: Duration = .seconds(600)) async throws
        -> (GuestHello, Duration)
    {
        let channels = run.vm.channels
        let hello: GuestHello
        do {
            hello = try await withLimit(limit, "The hello of \(run.label)") {
                try await channels.waitForHello()
            }
        } catch {
            throw failure(error, while: "Waiting for the hello of \(run.label)")
        }
        let elapsed = ContinuousClock.now - run.requestedAt
        log.event(
            "hello",
            [
                "vm": .string(run.vm.id.rawValue), "label": .string(run.label),
                "seconds": .seconds(elapsed), "guestVersion": .string(hello.guestVersion),
                "imageId": .string(hello.imageId), "os": .string(hello.os),
            ])
        return (hello, elapsed)
    }

    /// Stops a run VM, then checks spec 16.2 "stopping deletes the clone": the folder is gone
    /// (or kept with `keepVM`), the row says stopped, and the console showed no health report.
    @discardableResult
    func stopRun(_ run: RunVM) async throws -> VMStopReason {
        let reason: VMStopReason
        do {
            reason = try await manager.stop(run.vm.id)
        } catch {
            run.console.close()
            throw failure(error, while: "Stopping \(run.label)")
        }
        run.console.close()
        let id = run.vm.id
        let row = try await read("the VM row") { try $0.vm(id: id) }
        let folderExists = FileManager.default.fileExists(atPath: run.vm.folder.path)
        log.event(
            "stop",
            [
                "vm": .string(id.rawValue), "label": .string(run.label),
                "reason": .string(String(describing: reason)),
                "state": .string(row?.state.rawValue ?? "none"),
                "folderExists": .bool(folderExists), "consoleLines": .int(Int64(run.console.count)),
            ])
        try require(row?.state == .stopped, "\(id.rawValue) is not recorded as stopped.")
        if !run.keepVM {
            try require(!folderExists, "Stopping \(id.rawValue) left \(run.vm.folder.path).")
        }
        return reason
    }

    /// Stops every VM the manager still runs, after a failure.
    func stopEverything() async {
        for id in await manager.runningVMs {
            _ = try? await manager.stop(id)
            log.event("cleanup-stop", ["vm": .string(id.rawValue)])
        }
    }

    // MARK: End

    /// Ends the run: stops what still runs, checks that no clone is left, prints what is left
    /// on disk with sizes, and returns the exit code.
    func finish(_ error: (any Error)?) async -> Int32 {
        await stopEverything()
        var problems = findings.all
        if let error { problems.insert(String(describing: error), at: 0) }
        for (name, url) in [("vms", folder.vms), ("images/.building", folder.buildingImages)] {
            let left = (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []
            if !left.isEmpty {
                problems.append("\(name) still holds \(left.sorted().joined(separator: ", ")).")
            }
        }
        let report = DiskReport.measure(root: roots.root, projects: roots.projects)
        log.event("left-on-disk", ["items": .list(report.lines)])
        print("What the run left on disk (allocated sizes; clones share blocks with their source):")
        for line in report.lines { print("  " + line) }
        print("Result file: \(log.file?.path ?? "none")")
        let after = roots.forbiddenSnapshot()
        let changed = roots.forbidden.map(\.path).filter { after[$0] != realFoldersBefore[$0] }
        if !changed.isEmpty {
            problems.append(
                "A real folder changed during the run: \(changed.joined(separator: ", ")). "
                    + "The runner never writes there; check what did.")
        }
        log.event(
            "end", ["passed": .bool(problems.isEmpty), "problems": .list(problems)])
        log.close()
        if problems.isEmpty {
            print("\(info.name): passed")
            return 0
        }
        printError("\(info.name): FAILED")
        for problem in problems { printError("  - \(problem)") }
        return 1
    }
}

/// `GRDB.Database`, named here so scenario code needs no import of GRDB.
typealias GRDBDatabase = GRDB.Database

// MARK: Disk report

/// What a run left on disk, with sizes (plan task 20).
struct DiskReport {
    var lines: [String]

    static func measure(root: URL, projects: URL) -> DiskReport {
        var lines: [String] = []
        let manager = FileManager.default
        let groups = [
            "downloads", "images/base", "images/project", "images/.building", "images/.staging",
            "vms", "work", "results", "blobs",
        ]
        for group in groups {
            let url = root.appendingPathComponent(group, isDirectory: true)
            guard let names = try? manager.contentsOfDirectory(atPath: url.path) else { continue }
            if names.isEmpty {
                lines.append("\(group)/: empty")
                continue
            }
            if group == "results" || group == "blobs" {
                lines.append("\(group)/: \(names.count) items, \(size(allocatedBytes(url)))")
                continue
            }
            for name in names.sorted() {
                let item = url.appendingPathComponent(name)
                lines.append("\(group)/\(name): \(size(allocatedBytes(item)))")
            }
        }
        let database = root.appendingPathComponent(AviaryDatabase.fileName)
        lines.append("\(AviaryDatabase.fileName): \(size(allocatedBytes(database)))")
        lines.append("total \(root.path): \(size(allocatedBytes(root)))")
        lines.append("total \(projects.path): \(size(allocatedBytes(projects)))")
        return DiskReport(lines: lines)
    }

    /// The bytes allocated to `url` and everything under it.
    static func allocatedBytes(_ url: URL) -> UInt64 {
        var total: UInt64 = 0
        func add(_ item: URL) {
            if let values = try? item.resourceValues(forKeys: [.totalFileAllocatedSizeKey]),
                let bytes = values.totalFileAllocatedSize
            {
                total += UInt64(bytes)
            }
        }
        add(url)
        let keys: [URLResourceKey] = [.totalFileAllocatedSizeKey]
        if let walker = FileManager.default.enumerator(at: url, includingPropertiesForKeys: keys) {
            for case let item as URL in walker { add(item) }
        }
        return total
    }

    static func size(_ bytes: UInt64) -> String {
        if bytes >= 1 << 30 { return gibibytes(bytes) }
        return String(format: "%.1f MiB", Double(bytes) / Double(1 << 20))
    }
}
