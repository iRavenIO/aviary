import AviaryAppCore
import AviaryKit
import Foundation

/// Models for the page renders of ruling G4: one with nothing in it and one with every number
/// the Dashboard shows. Like `ModelFixture`, nothing here starts a process, talks to a daemon or
/// touches a real folder.
@MainActor enum PageFixture {
    /// The narrowest the page column gets: the smallest window (4.5) less the sidebar and the
    /// right panel at their narrowest (`ShellPanelMetrics.minWidth`).
    static let narrowWidth: CGFloat = 1024 - 220 - 220

    /// Runs in every state the Dashboard counts: running, on standby, starting, and ended runs
    /// with a measured disk use. The completed run has changes waiting.
    static var fullRuns: [RunSummary] {
        var running = ModelFixture.sampleRuns[0]
        running.diskBytes = 1_200_000_000
        var standby = ModelFixture.sampleRuns[0]
        standby.id = "r-3d6a1b08"
        standby.projectId = "notes-api"
        standby.state = .paused
        standby.startedAt = ModelFixture.ago(3000)
        standby.diskBytes = 800_000_000
        var starting = ModelFixture.sampleRuns[0]
        starting.id = "r-2b8d5e61"
        starting.projectId = "site"
        starting.agentId = "codex"
        starting.state = .starting
        starting.startedAt = ModelFixture.ago(20)
        var completed = ModelFixture.sampleRuns[1]
        completed.diskBytes = 640_000_000
        return [running, standby, starting, completed, ModelFixture.sampleRuns[2]]
    }

    /// The id of the run that has changes waiting in `fullModel`.
    static let runWithChanges = ModelFixture.sampleRuns[1].id

    /// A model with runs in every state, ready images, free disk, and the change chips filled as
    /// the Runs page fills them.
    static func fullModel() async throws -> AppModel {
        let model = try makeModel(
            runs: fullRuns, images: [ModelFixture.readyBase, ModelFixture.projectImage],
            changes: PagesChangesClient(withChanges: [runWithChanges]))
        await model.refresh()
        await model.changes.refresh(runs: model.runs)
        return model
    }

    /// A model whose daemon answers with no run and no image, and no free disk known.
    static func emptyModel() async throws -> AppModel {
        let model = try makeModel(runs: [], images: [], changes: nil, freeDisk: nil)
        await model.refresh()
        return model
    }

    private static func makeModel(
        runs: [RunSummary], images: [ImageSummary], changes: (any ChangesClient)?,
        freeDisk: Int64? = 57_000_000_000
    ) throws -> AppModel {
        let home = URL(fileURLWithPath: "/Users/preview-fixture", isDirectory: true)
        let roots = try PreviewRoots(
            configRoot: home.appendingPathComponent(".aviary-preview", isDirectory: true),
            dataRoot: home.appendingPathComponent(
                "Library/Application Support/Aviary Preview", isDirectory: true),
            home: home)
        let now = ModelFixture.now
        return AppModel(
            supervisor: FixtureSupervisor(lines: []),
            client: FixtureClient(runs: runs, images: images), roots: roots, home: home,
            appVersion: "0.1.0", diskFree: { freeDisk }, fileExists: { _ in true },
            sleep: { _ in try? await Task.sleep(nanoseconds: 3_600_000_000_000) },
            now: { now }, changesClient: changes)
    }
}

/// A daemon whose listed runs each hold one change set of three pending files; other runs have
/// none.
struct PagesChangesClient: ChangesClient {
    let withChanges: Set<String>

    private static let runId = RunID(rawValue: "run_01HZX3K5M7N9P2Q4R6S8T0V2W4")!

    private static var summary: ChangeSetSummary {
        ChangeSetSummary(
            changeSet: ChangeSet(
                id: "cs1", runId: runId, checkpointN: 1, state: .pending,
                stats: ChangeSetStats(addedLines: 42, removedLines: 7),
                createdAt: 1_796_205_600_000_000),
            total: 3, warning: nil, interrupted: [], undoableApplyId: nil)
    }

    private static var rows: [ChangeRow] {
        ["src/Parser.swift", "src/Lexer.swift", "Tests/ParserTests.swift"].map {
            ChangeRow(
                change: Change(
                    changesetId: "cs1", path: $0, kind: .modified, flags: [], reason: nil,
                    baseHash: "sha256:aaaaaaaaaaaaaaaa", agentHash: "sha256:bbbbbbbbbbbbbbbb",
                    decision: .pending),
                firstSeen: nil)
        }
    }

    func changeSets(runId: String) async throws -> [ChangeSetSummary] {
        withChanges.contains(runId) ? [Self.summary] : []
    }
    func changeSet(_ request: ChangeSetRequest) async throws -> ChangeSetPage {
        ChangeSetPage(summary: Self.summary, rows: Self.rows, nextAfter: nil)
    }
    func apply(_ request: ApplyChangesRequest) async throws -> ApplyResult {
        throw CancellationError()
    }
    func discard(_ request: ChangeSetRef) async throws -> ChangeSetSummary { Self.summary }
    func undo(_ request: ApplyRef) async throws -> ApplyResult { throw CancellationError() }
    func fileDiff(_ request: FileDiffRequest) async throws -> FileDiffReply {
        FileDiffReply(path: request.path, hunks: [])
    }
    func resumeApply(_ request: ResumeApplyRequest) async throws -> ApplyResult {
        throw CancellationError()
    }
}
