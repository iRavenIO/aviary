import AviaryKit
import AviaryStorage
import AviaryTestSupport
import Darwin
import Foundation
import Synchronization
import Testing

@testable import AviaryChanges

/// A temporary home with a data folder, a project, one run with its baseline and checkpoint,
/// and the service over them. Removed on deinit. Never the real `~/.aviary` or data folder.
final class ServiceFixture: @unchecked Sendable {
    static let repositoryRoot: String = {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 { url.deleteLastPathComponent() }
        return url.path
    }()
    static let builtHelper = repositoryRoot + "/.build/go/av-diff"
    static let diffProfile = repositoryRoot + "/sandbox/diff.sb"
    static var helperBuilt: Bool { FileManager.default.isExecutableFile(atPath: builtHelper) }

    let root: String
    let project: String
    let data: DataFolder
    let database: AviaryDatabase
    let run: RunID
    let projectId = "p-abc123"
    var service: ChangeService

    init(faults: ApplyFaults = ApplyFaults(), helper: Bool = false) async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(
            "changes-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        root = tmp.resolvingSymlinksInPath().path
        project = root + "/project"
        try FileManager.default.createDirectory(atPath: project, withIntermediateDirectories: true)
        data = try DataFolder.open(home: URL(fileURLWithPath: root + "/home"))
        database = try AviaryDatabase(folder: data)
        run = RunID(generator: ULIDGenerator())
        let identity = ApplyFixture.identity(project)
        let row = Project(
            id: projectId, path: project, name: "p", volumeId: String(identity.device),
            fileId: String(identity.inode), configValid: true, createdAt: 1)
        try await database.write { [run] db in
            try db.insertProject(row)
            try db.insertRun(Self.runRow(run, project: row.path))
        }
        for folder in [data.baseline(run).path, ChangeService.checkpointPath(data, run)] {
            try FileManager.default.createDirectory(
                atPath: folder, withIntermediateDirectories: true)
        }
        let diff =
            helper && Self.helperBuilt
            ? try DiffHelper(executable: Self.builtHelper, profile: Self.diffProfile) : nil
        service = ChangeService(
            data: data, database: database, helper: diff, forbidden: [],
            clock: { Date().epochMicroseconds }, faults: faults,
            lock: ActionLock(checker: FakeDeleteAuthorization()))
    }

    deinit {
        try? FileManager.default.removeItem(atPath: root)
    }

    static func runRow(_ id: RunID, project: String) -> Run {
        Run(
            id: id, projectId: "p-abc123", agentId: "claude-code", state: .completed,
            cwd: project, profile: "default", filesystemMode: .isolated, guestUser: .agent,
            networkMode: .allowlist, changeApply: .manual)
    }

    var baseline: String { data.baseline(run).path }
    var checkpoint: String { ChangeService.checkpointPath(data, run) }

    func put(_ relative: String, _ text: String, in side: String) {
        let full = side + "/" + relative
        try? FileManager.default.createDirectory(
            atPath: (full as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true)
        precondition(FileManager.default.createFile(atPath: full, contents: Data(text.utf8)))
        precondition(chmod(full, 0o644) == 0)
    }

    func read(_ relative: String) -> String? {
        FileManager.default.contents(atPath: project + "/" + relative).map {
            String(decoding: $0, as: UTF8.self)
        }
    }

    /// A `modified` row: B in the baseline and the project, A in the checkpoint.
    func modified(_ path: String, base: String = "base\n", agent: String = "agent\n") -> Change {
        put(path, base, in: baseline)
        put(path, base, in: project)
        put(path, agent, in: checkpoint)
        return Change(
            changesetId: "", path: path, kind: .modified, baseHash: ApplyFixture.hash(base),
            agentHash: ApplyFixture.hash(agent), mode: 0o644)
    }

    /// An `added` row: A in the checkpoint only.
    func added(_ path: String, _ agent: String = "new\n") -> Change {
        put(path, agent, in: checkpoint)
        return Change(
            changesetId: "", path: path, kind: .added, agentHash: ApplyFixture.hash(agent),
            mode: 0o644)
    }

    /// Stores a change set of `run` with `rows` and returns its id.
    @discardableResult
    func changeSet(_ rows: [Change], run: RunID? = nil, incomplete: Bool = false) async throws
        -> String
    {
        let id = UUID().uuidString.lowercased()
        let set = ChangeSet(
            id: id, runId: run ?? self.run, checkpointN: 1, state: .pending,
            incomplete: incomplete, createdAt: 1)
        let stored = rows.map { row -> Change in
            var copy = row
            copy.changesetId = id
            return copy
        }
        try await database.write { try $0.insertChangeSet(set, changes: stored) }
        return id
    }

    /// A second run of the same project, with its own folders.
    func otherRun() async throws -> RunID {
        let other = RunID(generator: ULIDGenerator())
        try await database.write { [project] in
            try $0.insertRun(Self.runRow(other, project: project))
        }
        for folder in [data.baseline(other).path, ChangeService.checkpointPath(data, other)] {
            try FileManager.default.createDirectory(
                atPath: folder, withIntermediateDirectories: true)
        }
        return other
    }

    func decision(_ set: String, _ path: String) async throws -> ChangeDecision? {
        try await database.read { try ChangeService.row($0, changeSet: set, path: path)?.decision }
    }
}

/// Expects `body` to throw an `AviaryError` with `code`.
func expectAviary<T>(
    _ code: AviaryError.Code, sourceLocation: SourceLocation = #_sourceLocation,
    _ body: () async throws -> T
) async {
    do {
        _ = try await body()
        Issue.record("expected \(code), got a result", sourceLocation: sourceLocation)
    } catch let error as AviaryError {
        #expect(error.code == code, "\(error.message)", sourceLocation: sourceLocation)
    } catch {
        Issue.record("expected \(code), got \(error)", sourceLocation: sourceLocation)
    }
}

/// A gate a test opens once: the engine waits at a step until the test lets it go.
final class StepGate: Sendable {
    private let entered = DispatchSemaphore(value: 0)
    private let release = DispatchSemaphore(value: 0)

    /// The engine side: blocks at the first call.
    func hold() {
        entered.signal()
        release.wait()
    }

    func waitEntered() async {
        await Task.detached(executorPreference: OwnThreads.executor) { [self] in blockUntilEntered()
        }
        .value
    }

    private func blockUntilEntered() { entered.wait() }

    func open() { release.signal() }
}
