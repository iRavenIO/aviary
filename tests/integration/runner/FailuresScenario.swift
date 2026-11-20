import AviaryConfig
import AviaryImages
import AviaryKit
import AviaryStorage
import Darwin
import Foundation

/// Plan task 31, `failures`: GI-9. A build whose step exits 1, a build cancelled mid-step, and
/// a build whose daemon is killed mid-build. Each time the previous version stays current, the
/// status is Build failed with the log, and no partial image is listed.
///
/// Spec is silent on what stands in for `aviaryd` here. The runner holds the same VM manager
/// and build driver, so the killed daemon is a child copy of the runner (`__child-build`),
/// killed with SIGKILL while its step runs; the parent then runs the start-up recovery of
/// spec 6.4 as a restarted daemon does.
struct FailuresScenario: Scenario {
    static let slowMarker = "aviary-it: slow step started"
    static let markerLimit: Duration = .seconds(900)

    let info = ScenarioInfo(
        name: "failures", task: 31, boots: true,
        summary: "GI-9: a failing step, a cancel mid-step, a killed daemon mid-build",
        steps: [
            CommonSteps.start,
            "Build simple.yaml as a fresh project: version 1 is current",
            "failing-step.yaml: the build fails at step fails; version 1 stays current; status "
                + "Build failed; the log blob holds the step's output; no build folder is left",
            "slow-step.yaml: cancel the build once its step has started: cancelled, version 1 "
                + "current, no folder",
            "slow-step.yaml again in a child copy of the runner (__child-build); SIGKILL it "
                + "once the step has started; run start-up recovery: the build is failed with "
                + "\"\(BuildDriver.interruptedReason)\", no folder, version 1 current",
            "Every listed version is Ready or superseded and has its folder (no partial image)",
            CommonSteps.guards, CommonSteps.health, CommonSteps.end,
        ],
        downloads: "none", vmBoots: "4 builds")

    func run(_ h: Harness) async throws {
        let id = h.freshProject("failures")
        let v1 = try h.builtImage(
            await h.buildGolden(try h.request(h.load(h.stage("simple", as: id))), label: "v1"),
            "v1")

        // A step that exits 1.
        let failing = try h.load(try h.stage("failing-step", as: id))
        let outcome = try await h.buildGolden(try h.request(failing), label: "failing-step")
        guard case .built(let report) = outcome, report.outcome == .failed else {
            throw ScenarioFailure("The build with a failing step did not fail: \(outcome).")
        }
        try require(report.failedStep == "fails", "failedStep is \(report.failedStep ?? "none").")
        let log = try Self.logText(h, report)
        try require(
            log.contains("this step fails on purpose"),
            "The build log does not hold the failing step's output.")
        let status = try await h.status(id, image: try Self.image(failing))
        try require(
            status.status == .buildFailed, "The status is \(status.status.label), not Build failed."
        )
        try await Self.checkUnchanged(h, id: id, current: v1, build: report.buildId)

        // A cancel mid-step.
        let slow = try h.request(
            try h.load(try h.stage("slow-step", as: id, values: ["VARIANT": "2"])))
        try h.guardian.check(.build, what: "slow-step cancel")
        let golden = h.golden
        let task = Task { try await golden.build(slow) }
        _ = try await Self.waitForMarker(h)
        task.cancel()
        let cancelled = try await task.value
        h.log.event("cancelled", ["outcome": .string(String(describing: cancelled))])
        guard case .built(let cancelReport) = cancelled, cancelReport.outcome == .cancelled else {
            throw ScenarioFailure("The cancelled build ended \(cancelled).")
        }
        try await Self.checkUnchanged(h, id: id, current: v1, build: cancelReport.buildId)

        // A daemon killed mid-build.
        let staged = try h.stage("slow-step", as: id, values: ["VARIANT": "3"])
        try h.guardian.check(.build, what: "slow-step kill")
        let child = try ChildBuild.spawn(h, project: staged)
        let killed: ImageBuild
        do {
            killed = try await Self.waitForRunningBuild(h, id: id)
        } catch {
            kill(child.processIdentifier, SIGKILL)
            child.waitUntilExit()
            throw error
        }
        kill(child.processIdentifier, SIGKILL)
        child.waitUntilExit()
        h.log.event(
            "killed", ["pid": .int(Int64(child.processIdentifier)), "build": .string(killed.id)])
        let recoveredVMs = try await h.manager.recoverAfterRestart()
        let recoveredBuilds = try await h.driver.recoverAfterRestart()
        h.log.event(
            "recovery",
            ["vms": .list(recoveredVMs.map(\.rawValue)), "builds": .list(recoveredBuilds)])
        let row = try await h.read("the killed build") { try $0.imageBuild(id: killed.id) }
        try require(
            row?.state == .failed, "The killed build is \(row?.state.rawValue ?? "missing").")
        try require(
            row?.failedStep == BuildDriver.interruptedReason,
            "The killed build's reason is \(row?.failedStep ?? "none").")
        guard let buildId = BuildID(rawValue: killed.id) else {
            throw ScenarioFailure("\(killed.id) is not a build id.")
        }
        try await Self.checkUnchanged(h, id: id, current: v1, build: buildId)
    }

    static func image(_ project: LoadedProject) throws -> EffectiveImage {
        guard let image = project.image else {
            throw ScenarioFailure("\(project.staged.id) has no image section.")
        }
        return image
    }

    static func logText(_ h: Harness, _ report: BuildReport) throws -> String {
        guard let hash = report.logBlob else {
            throw ScenarioFailure("The failed build kept no log.")
        }
        do {
            return String(decoding: try BlobStore(folder: h.folder).get(hash: hash), as: UTF8.self)
        } catch {
            throw failure(error, while: "Reading the build log")
        }
    }

    /// The previous version is current, the build left no folder, and no partial image is
    /// listed.
    static func checkUnchanged(_ h: Harness, id: String, current: Image, build: BuildID)
        async throws
    {
        let now = try await h.currentImage(id)
        try require(now?.id == current.id, "\(now?.id ?? "nothing") is current, not \(current.id).")
        try require(
            !FileManager.default.fileExists(atPath: h.folder.buildFolder(build).path),
            "The build folder of \(build.rawValue) is still there.")
        for version in try await h.versions(id) {
            try require(
                version.state == .ready || version.state == .superseded,
                "\(version.id) is listed in state \(version.state.rawValue).")
            try require(h.store.hasDisk(version), "\(version.id) is listed without its disk.")
        }
    }

    /// Waits until the last build VM's slow step printed its marker.
    static func waitForMarker(_ h: Harness) async throws -> String {
        try await withLimit(markerLimit, "The start of the slow step") {
            while true {
                if let watch = h.hooks.lastBuildWatch,
                    let line = watch.allLines.first(where: { $0.contains(slowMarker) })
                {
                    return line
                }
                try await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    /// Waits until the child's build is running and its live log shows the slow step started.
    static func waitForRunningBuild(_ h: Harness, id: String) async throws -> ImageBuild {
        try await withLimit(markerLimit, "The child's slow step") {
            while true {
                let running = try await h.builds(id).filter { $0.state == .running }
                for build in running {
                    guard let buildId = BuildID(rawValue: build.id) else { continue }
                    let log = h.folder.buildFolder(buildId).appendingPathComponent(
                        BuildLog.fileName)
                    if let text = try? String(contentsOf: log, encoding: .utf8),
                        text.contains(slowMarker)
                    {
                        return build
                    }
                }
                try await Task.sleep(for: .seconds(1))
            }
        }
    }
}

/// The child copy of the runner that the failures scenario kills mid-build. It builds the
/// project whose Project file the parent staged, then exits.
enum ChildBuild {
    static let command = "__child-build"

    static let info = ScenarioInfo(
        name: "failures-child", task: 31, boots: true,
        summary: "The build the failures scenario kills (internal)", steps: [], downloads: "none",
        vmBoots: "1 build")

    /// Starts `aviary-integration __child-build <project-id>` with its output in the run
    /// folder.
    static func spawn(_ h: Harness, project: StagedProject) throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
            .resolvingSymlinksInPath()
        process.arguments = [command, project.id]
        process.environment = h.environment
        let output = h.runFolder.appendingPathComponent("child-build.log")
        FileManager.default.createFile(atPath: output.path, contents: nil)
        let handle = try FileHandle(forWritingTo: output)
        process.standardOutput = handle
        process.standardError = handle
        process.standardInput = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            throw ScenarioFailure("The child build could not start: \(error)")
        }
        h.log.event(
            "child", ["pid": .int(Int64(process.processIdentifier)), "log": .string(output.path)])
        return process
    }

    /// The child's main: build the staged project once.
    static func main(_ arguments: [String], environment: [String: String]) async -> Int32 {
        guard arguments.count == 1, ConfigRoot.isFolderName(arguments[0]) else {
            printError("usage: aviary-integration \(command) <project-id>")
            return 64
        }
        if let refusal = VMGate.refusal(for: info, environment: environment) {
            printError(refusal)
            return 64
        }
        let harness: Harness
        do {
            harness = try await Harness.open(
                info: info, environment: environment,
                home: FileManager.default.homeDirectoryForCurrentUser)
        } catch {
            printError(String(describing: error))
            return 1
        }
        var error: (any Error)?
        do {
            let id = arguments[0]
            let staged = StagedProject(
                id: id,
                folder: harness.roots.projects.appendingPathComponent(id, isDirectory: true),
                configFile: harness.roots.root.appendingPathComponent(
                    "\(ConfigRoot.projectsFolderName)/\(id)/\(ConfigRoot.fileName)"))
            _ = try await harness.buildGolden(
                try harness.request(harness.load(staged)), label: "child")
        } catch let caught {
            error = caught
        }
        return await harness.finish(error)
    }
}
