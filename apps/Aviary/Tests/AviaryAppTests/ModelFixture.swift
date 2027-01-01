import AviaryAppCore
import AviaryKit
import Foundation

/// Builds an `AppModel` in a known state for the render tests. Nothing here starts a process,
/// talks to a daemon or touches a real folder: the roots are paths under a made-up home that
/// is never created.
@MainActor enum ModelFixture {
    /// What the model should show.
    enum Service {
        /// The daemon answers.
        case running
        /// The daemon does not answer.
        case unreachable
        /// A base image build started elsewhere (a run, another window) is going; the lines
        /// are its output so far. The app joins it.
        case building([String])
        /// The app started a base image build by itself; the lines are its output so far. The
        /// base in `images` should be missing or out of date.
        case buildingByItself([String])
        /// The daemon refused the base image build with this sentence.
        case refused(String)
    }

    /// A fixed clock: 2 December 2026, 10:00 UTC.
    nonisolated static let now = Date(timeIntervalSince1970: 1_796_205_600)

    /// Microseconds since 1970 for a moment `seconds` before `now`.
    nonisolated static func ago(_ seconds: Double) -> EpochMicroseconds {
        EpochMicroseconds((now.timeIntervalSince1970 - seconds) * 1_000_000)
    }

    /// Makes a model and brings it to the asked state.
    static func model(
        service: Service = .running, runs: [RunSummary] = [], images: [ImageSummary] = [],
        configFileExists: Bool = false, freeDiskBytes: Int64? = 57_000_000_000
    ) async throws -> AppModel {
        let home = URL(fileURLWithPath: "/Users/preview-fixture", isDirectory: true)
        let roots = try PreviewRoots(
            configRoot: home.appendingPathComponent(".aviary-preview", isDirectory: true),
            dataRoot: home.appendingPathComponent(
                "Library/Application Support/Aviary Preview", isDirectory: true),
            home: home)
        let client = FixtureClient(runs: runs, images: images)
        var lines: [String] = []
        switch service {
        case .building(let given):
            lines = given
            client.setBuild(active: true, reply: nil, lines: given)
        case .buildingByItself(let given):
            lines = given
            client.setBuild(active: false, reply: nil, lines: given)
        case .refused(let sentence):
            client.setBuild(active: false, reply: sentence, lines: [])
        case .running, .unreachable:
            break
        }
        let supervisor = FixtureSupervisor()
        let model = AppModel(
            supervisor: supervisor, client: client, roots: roots, home: home, appVersion: "0.1.0",
            diskFree: { freeDiskBytes }, fileExists: { _ in configFileExists },
            sleep: { _ in try? await Task.sleep(nanoseconds: 3_600_000_000_000) },
            now: { now }, deleteAuthorizer: FixtureDeleteAuthorizer())
        await model.refresh()
        switch service {
        case .running:
            break
        case .unreachable:
            client.fail()
            await model.refresh()
        case .building, .buildingByItself:
            for _ in 0..<2000 where !(model.isBuilding && model.buildLog.count == lines.count) {
                try await Task.sleep(nanoseconds: 1_000_000)
            }
        case .refused:
            await model.waitForBaseBuild()
            if model.baseBuildError == nil { await model.buildBase() }
        }
        return model
    }

    /// Three runs of mixed state, newest first.
    static let sampleRuns: [RunSummary] = [
        RunSummary(
            id: "r-7c1e4a90", projectId: "aviary", agentId: "claude-code", state: .running,
            startedAt: ago(754), cwd: "/Users/preview-fixture/Sites/aviary", profile: "standard"),
        RunSummary(
            id: "r-51b0d3f2", projectId: "notes-api", agentId: "claude-code", state: .completed,
            exitCode: 0, startedAt: ago(7200), endedAt: ago(5400),
            cwd: "/Users/preview-fixture/Sites/notes-api", profile: "standard",
            outputFolder:
                "/Users/preview-fixture/Library/Application Support/Aviary Preview/runs/r-51b0d3f2/workspace"
        ),
        RunSummary(
            id: "r-0a9f77c3", projectId: "aviary", agentId: "claude-code", state: .failed,
            exitCode: 2, startedAt: ago(90000), endedAt: ago(89940),
            cwd: "/Users/preview-fixture/Sites/aviary", profile: "standard"),
    ]

    /// A base image that is ready and up to date.
    static let readyBase = ImageSummary(
        kind: .base, agentId: "claude-code", version: 3, status: .ready,
        digest: "sha256:4f2a9c0d17e5b8a36c1d9e7f0a2b4c6d8e0f1a3b5c7d9e1f2a4b6c8d0e2f4a6b",
        sizeBytes: 2_410_000_000, builtAt: ago(86400), baseState: .current)

    /// A base image whose definition, guest binary or agent version changed.
    static var outOfDateBase: ImageSummary {
        var image = readyBase
        image.baseState = .outOfDate
        return image
    }

    /// A base image the daemon lists as not built.
    static let notBuiltBase = ImageSummary(
        kind: .base, agentId: "claude-code", version: 0, status: .missing, baseState: .missing)

    /// Output lines of a base image build.
    static let buildLines = [
        "Downloading the Linux image", "Verifying the checksum", "Installing packages (12 of 40)",
    ]

    /// A project image that is ready.
    static let projectImage = ImageSummary(
        kind: .project, agentId: "claude-code", projectId: "aviary", version: 3, status: .ready,
        digest: "sha256:9b1c3d5e7f90a2b4c6d8e0f1a3b5c7d9e1f2a4b6c8d0e2f4a6b8c0d2e4f6a8b0",
        sizeBytes: 3_050_000_000, builtAt: ago(3600))

    /// A base image that was never built.
    static let missingBase = ImageSummary(
        kind: .base, agentId: "claude-code", version: 0, status: .missing)
}

/// A daemon client that answers from memory.
final class FixtureClient: DaemonClient, @unchecked Sendable {
    private let lock = NSLock()
    private var failing = false
    private var runs: [RunSummary]
    private let images: [ImageSummary]
    private var activeBuild = false
    private var refusal: String?
    private var logLines: [String] = []

    private static let build = BuildSummary(
        id: "build_01HZX3K5M7N9P2Q4R6S8T0V2W4", kind: .base, agentId: "claude-code",
        trigger: .manual, state: .running)

    init(runs: [RunSummary], images: [ImageSummary]) {
        self.runs = runs
        self.images = images
    }

    /// Every later call fails, as when the daemon is gone.
    func fail() { lock.withLock { failing = true } }

    private func check() throws {
        if lock.withLock({ failing }) {
            throw AviaryError(.internal, message: "The background service does not answer.")
        }
    }

    func hello() async throws -> DaemonInfo {
        try check()
        return DaemonInfo(protocolVersion: 1, daemonVersion: "0.1.0")
    }

    func listRuns() async throws -> [RunSummary] {
        try check()
        return lock.withLock { runs }
    }

    func listImages() async throws -> [ImageSummary] {
        try check()
        return images
    }

    /// The fixture answers `images.autoRebuild` true, as the pages had it before.
    func imageList() async throws -> ImageListReply {
        try check()
        return ImageListReply(images: images, autoRebuild: true)
    }

    func stopRun(_ runId: String) async throws -> RunSummary {
        try check()
        guard let run = lock.withLock({ runs.first(where: { $0.id == runId }) }) else {
            throw AviaryError(.notFound, message: "No such run.")
        }
        return run
    }

    func deleteRun(_ runId: String, authorization: Data?) async throws -> DeleteRunReply {
        try check()
        lock.withLock { runs.removeAll { $0.id == runId } }
        return DeleteRunReply(runId: runId)
    }

    /// Sets up the base build: `active` lists a running build, `reply` refuses a request with
    /// this sentence, and the log holds `lines` and then never ends.
    func setBuild(active: Bool, reply: String?, lines: [String]) {
        lock.withLock {
            activeBuild = active
            refusal = reply
            logLines = lines
        }
    }

    func buildBase(agentId: String) async throws -> BuildStartReply {
        try check()
        if let refusal = lock.withLock({ refusal }) {
            throw AviaryError(.capacity, message: refusal)
        }
        return BuildStartReply(build: Self.build, joined: false)
    }

    func readBuildLog(buildId: String, offset: Int) async throws -> BuildLogChunk {
        try check()
        let text = lock.withLock { logLines.map { $0 + "\n" }.joined() }
        let bytes = offset == 0 ? Data(text.utf8) : Data()
        return BuildLogChunk(
            buildId: buildId, bytes: bytes, nextOffset: offset + bytes.count, ended: false)
    }

    func baseBuilds(agentId: String, activeOnly: Bool) async throws -> [BuildSummary] {
        try check()
        return lock.withLock { activeBuild } ? [Self.build] : []
    }
}

/// A supervisor that starts nothing.
actor FixtureSupervisor: DaemonSupervising {
    /// `lines` is not used: the daemon builds the base image.
    init(lines: [String] = []) {}

    func start() async throws {}
    func shutdown() async throws {}
}

/// Grants every delete without a dialog; no test shows the system dialog.
struct FixtureDeleteAuthorizer: DeleteAuthorizing {
    func authorize() async -> DeleteAuthorizationResult {
        .granted(DeleteAuthorizationGrant(form: Data(repeating: 1, count: 32)))
    }
}
