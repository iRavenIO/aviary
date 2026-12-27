import AviaryKit
import Foundation

/// `status-sequence`: what `aviary image status` says. The statuses Missing,
/// Building, Ready, Building, Build failed, Outdated in turn, with the In use count.
///
/// The last step makes the image Outdated by a change of the configuration, with no build. A new
/// base image does the same, but would need a second base build.
struct StatusSequenceScenario: HostScenario {
    static let expected = ["Missing", "Building", "Ready", "Building", "Build failed", "Outdated"]
    static let buildingLimit: Duration = .seconds(600)

    let info = ScenarioInfo(
        name: "status-sequence", task: 31, boots: true,
        summary: "The statuses of aviary image status, in turn",
        steps: RunKit.steps + [
            "Stage simple.yaml as a fresh project of the daemon's configuration root; "
                + "`aviary image status` in the project folder says Missing",
            "`aviary image build`; status says Building while it runs, then Ready",
            "Stage failing-step.yaml; build: Building, then Build failed",
            "Stage simple.yaml with another variant and build nothing: Outdated",
            "Record each status with its In use count",
            RunKit.end,
        ],
        downloads: "none beyond the images", vmBoots: "2 builds after the setup")

    func runHosted(_ host: HostContext) async throws {
        let session = try await HostSession.open(host: host, agent: .bash, warmUp: ["-c", "true"])
        defer { session.closeNow() }
        // A project id ends in six hexadecimal digits.
        let id = "it-status-" + session.layout.token.prefix(6)
        let folder = host.roots.projects.appendingPathComponent(id, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func stage(_ fixture: String, variant: String) throws -> StagedProject {
            try Fixtures.stage(
                fixture, as: id, values: ["VARIANT": variant],
                configRoot: session.layout.configRoot, projects: host.roots.projects,
                fixtures: host.repo.fixtures)
        }

        var seen: [String] = []
        let staged = try stage("simple", variant: "1")
        seen.append(try await status(host, session, staged))
        try await buildWhileWatching(host, session, staged, exitsZero: true, into: &seen)
        seen.append(try await status(host, session, staged))

        let failing = try stage("failing-step", variant: "1")
        try await buildWhileWatching(host, session, failing, exitsZero: false, into: &seen)
        seen.append(try await status(host, session, failing))

        let changed = try stage("simple", variant: "3")
        seen.append(try await status(host, session, changed))

        host.log.event("sequence", ["seen": .list(seen), "expected": .list(Self.expected)])
        try require(
            seen == Self.expected,
            "aviary image status showed \(seen.joined(separator: ", ")); wanted "
                + Self.expected.joined(separator: ", ") + ".")
    }

    /// Runs `aviary image build` and adds "Building" once the status command shows it.
    private func buildWhileWatching(
        _ host: HostContext, _ session: HostSession, _ staged: StagedProject, exitsZero: Bool,
        into seen: inout [String]
    ) async throws {
        try host.guardian.check(.build, what: "status build")
        let build = try session.spawn(["image", "build"], mode: .pipes, directory: staged.folder)
        let building = try await withLimit(Self.buildingLimit, "The Building status") {
            while true {
                let now = try await status(host, session, staged)
                if now == "Building" { return now }
                guard build.exited == nil else {
                    throw ScenarioFailure(
                        "`aviary image build` ended before the status said Building; the status "
                            + "says \(now). Output: \(build.text.suffix(400)) "
                            + "\(build.errorText.suffix(400))")
                }
                try await Task.sleep(for: .seconds(1))
            }
        }
        seen.append(building)
        let exit = try await build.waitForExit(timeout: .seconds(1800))
        host.log.event(
            "build",
            ["project": .string(staged.id), "exit": .int(Int64(exit.shellStatus))])
        try require(
            (exit.shellStatus == 0) == exitsZero,
            "`aviary image build` ended with \(exit): \(build.errorText.suffix(400))")
    }

    /// The `Status:` line of `aviary image status`, recorded with its In use line.
    private func status(
        _ host: HostContext, _ session: HostSession, _ staged: StagedProject
    ) async throws -> String {
        let program = try session.spawn(
            ["image", "status"], mode: .pipes, directory: staged.folder)
        let exit = try await program.waitForExit(timeout: .seconds(60))
        let lines = program.text.split(separator: "\n").map(String.init)
        let status = lines.first { $0.hasPrefix("Status: ") }.map { String($0.dropFirst(8)) }
        let inUse = lines.first { $0.hasPrefix("In use: ") } ?? "In use: ?"
        host.log.event(
            "cli-status",
            [
                "exit": .int(Int64(exit.shellStatus)), "status": .string(status ?? "none"),
                "inUse": .string(inUse),
            ])
        guard let status else {
            throw ScenarioFailure(
                "aviary image status printed no status (exit \(exit.shellStatus)): "
                    + program.text + program.errorText)
        }
        return status
    }
}
