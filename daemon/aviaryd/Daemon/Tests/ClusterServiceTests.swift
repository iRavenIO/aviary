import AviaryChanges
import AviaryConfig
import AviaryKit
import AviaryRemoteTestSupport
import AviaryRuns
import AviaryStorage
import AviaryTelemetry
import AviaryWorkspace
import Foundation
import Synchronization
import Testing

@testable import AviaryRemote
@testable import aviaryd

private struct OneProject: RunProjectResolving {
    let path: String
    func project(forFolder startingFolder: String) async throws(AviaryError) -> ProjectRecord {
        ProjectRecord(id: "proj-abc123", path: path, name: "proj", volumeID: 1, fileID: 1)
    }
}

private struct OneConfig: RunConfigResolving {
    /// False: a policy holds the files at a copy, as for a run on this Mac.
    var direct = true

    func resolve(_ request: StartRunRequest, projectFolder: String) async throws(AviaryError)
        -> FrozenRunConfig
    {
        var config = FrozenRunConfig(configHash: "h")
        config.exclude = ["private.txt"]
        config.filesystemMode = direct ? request.filesystemMode ?? .isolated : .isolated
        config.environment = ["NAME": "value"]
        config.effectiveConfig = .object([
            "run": .object([
                "security": .object(["exclude": .array([.string("private.txt")])]),
                "network": .object([
                    "mode": .string("allowlist"),
                    "allow": .array([
                        .string("example.com"),
                        .object(["host": .string("one.example"), "id": .string("one")]),
                    ]),
                ]),
                "ports": .array([.int(80)]),
            ])
        ])
        return config
    }
}

private struct Allows: DeleteAuthorizationChecking {
    func holdsRight(_ right: String, form: Data) -> Bool { true }
}

private struct OneAgent: RunAgentCatalog {
    func launch(agentId: String) throws(AviaryError) -> RunAgentLaunch {
        RunAgentLaunch(displayName: "Agent", argv: ["agent"])
    }
}

/// The service with a cluster that the test plays. All its files are in a temporary folder.
private final class Bench: Sendable {
    let place = FakePlace()
    let project: URL
    let data: DataFolder
    let service: ClusterService
    let questions: ClusterQuestions
    let fixture: ServeFixture
    let services: ServeServices
    let placeId: String

    static let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().path
    static let helper = repository + "/.build/go/av-diff"
    static var helperBuilt: Bool { FileManager.default.isExecutableFile(atPath: helper) }

    init(policy: PolicyDocument? = nil, direct: Bool = true) async throws {
        fixture = try ServeFixture()
        let root = place.root.resolvingSymlinksInPath()
        project = root.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        for (name, text) in ["a.txt": "one\n", "private.txt": "mine\n"] {
            try Data(text.utf8).write(to: project.appendingPathComponent(name))
        }
        data = try LiveClusters.folder(root.appendingPathComponent("data"), home: root.path)
        let data = data
        let database = try AviaryDatabase(folder: data)
        let forbidden = ForbiddenFolders(
            homeFolder: root.path + "/home", configRoot: root.path + "/config",
            dataFolder: data.root.path, systemFolders: [])
        let helper =
            Self.helperBuilt
            ? try DiffHelper(executable: Self.helper, profile: Self.repository + "/sandbox/diff.sb")
            : nil
        questions = ClusterQuestions(
            clock: SuspendingTelemetryClock(), waker: AppWaker(appContents: nil))
        let keys = MemoryPlaceKeys()
        let place = place
        service = ClusterService(
            parts: .init(
                projects: OneProject(path: project.path), config: OneConfig(direct: direct),
                agents: OneAgent(),
                data: data, database: database, forbidden: forbidden,
                checkpoints: helper.map {
                    FinalCheckpoints(
                        data: data, database: database, helper: $0,
                        pauseVM: { _ async throws(AviaryError) in },
                        stopVM: { _ async throws(AviaryError) in },
                        freeBytes: { () throws(AviaryError) in 1 << 40 })
                },
                changes: ChangeService(
                    data: data, database: database, helper: helper,
                    forbidden: ChangeService.forbiddenIdentities(forbidden),
                    lock: ActionLock(checker: Allows())),
                credentials: nil, sshKey: { nil }, policy: { policy }, log: { _ in }),
            questions: questions
        ) { store, ended in
            ClusterRuns(
                places: ClusterPlaces(folder: data.root, keys: keys), store: store, keys: keys,
                launch: place.launch, parts: NoParts(), resources: "/app",
                pause: .milliseconds(5), ended: ended)
        }
        try await service.resume()
        var services = fixture.services
        services.cluster = service
        self.services = services
        let reply = try await service.places(
            .init(add: .init(path: try writePlaceFile(in: root), name: "The team")))
        placeId = try #require(reply.places.first).id
    }

    var api: DaemonAPI { DaemonAPI(services: services, state: ServeState()) }

    func request(live: Bool = false) -> StartRunRequest {
        var request = StartRunRequest(
            agentId: "agent", projectRoot: project.path, workingFolder: project.path)
        request.place = StartRunPlace(id: placeId, level: .container, liveFolder: live ? true : nil)
        return request
    }

    func until(_ what: String, _ good: () async throws -> Bool) async throws {
        for _ in 0..<2000 {
            if try await good() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("never: \(what)")
    }

    func close() async {
        await service.close()
        fixture.remove()
    }
}

private struct NoParts: ClusterLineParts {
    func known(host: String, key: Data) async -> String? { nil }
    func ask(run: ClusterRun, _ question: ClusterSignQuestion) async -> AccessAnswer? { nil }
    func agent(_ message: Data, key: Data) async -> Data? { nil }
    func signIn(agent: String, slot: String, choice: String) async -> ClusterSignIn? { nil }
}

private func ask<T: Decodable & Sendable>(
    _ type: T.Type, _ call: (@escaping @Sendable (Data?, Data?) -> Void) -> Void
) async throws -> T {
    let data: (Data?, Data?) = await withCheckedContinuation { continuation in
        call { payload, error in continuation.resume(returning: (payload, error)) }
    }
    return try XPCEnvelope.decodeReply(T.self, payload: data.0, error: data.1)
}

private func encode<T: Encodable>(_ value: T) -> Data { try! XPCEnvelope.encode(value) }

@Suite struct ClusterServiceTests {
    private static let run = RunID(rawValue: FakePlace.run)!

    @Test(.enabled(if: Bench.helperBuilt))
    func aRunIsListedAndItsChangesAreReviewedAsThoseOfALocalRun() async throws {
        let bench = try await Bench()
        let launch = try await bench.service.start(bench.request()) { _ in }
        #expect(launch.runId == Self.run && launch.banner == "Agent on The team")
        #expect(launch.warnings.contains { $0.contains("run.ports") })
        let folder = bench.data.runFolder(Self.run)
        // What is excluded does not leave this Mac, and the review knows of it.
        #expect(!FileManager.default.fileExists(atPath: folder.path + "/workspace/private.txt"))
        #expect(FileManager.default.fileExists(atPath: folder.path + "/baseline/private.txt"))
        let sent = try #require(bench.place.bodies("create").first?["request"] as? [String: Any])
        #expect(!String(describing: sent).contains("run.ports"))
        #expect(bench.place.bodies("input").contains { $0["name"] as? String == "environment" })

        let api = bench.api
        let page = try await ask([RunSummary].self) {
            api.listRuns(filter: encode(RunListRequest()), reply: $0)
        }
        let listed = try #require(page.first { $0.id == Self.run.rawValue })
        #expect(listed.place?.name == "The team" && listed.place?.askedLevel == .container)
        // The store of local runs does not know it.
        #expect(try await bench.services.reader.get(Self.run) == nil)

        bench.place.state.withLock { $0.changed = ["a.txt": "two\n", "new.txt": "new\n"] }
        try await bench.until("the log") { !bench.place.bodies("follow").isEmpty }
        bench.place.ended()
        try await bench.until("the changes") {
            let run = try await ask(RunSummary.self) {
                api.getRun(runId: FakePlace.run, reply: $0)
            }
            return run.state == .completed && run.place?.changesPending == false
        }
        let ended = try await ask(RunSummary.self) { api.getRun(runId: FakePlace.run, reply: $0) }
        #expect(ended.state == .completed && ended.exitCode == 3, "\(ended.notes ?? [])")
        let sets = try await ask([ChangeSetSummary].self) {
            api.changeSets(runId: FakePlace.run, reply: $0)
        }
        let set = try #require(sets.first)
        let detail = try await ask(ChangeSetPage.self) {
            api.changeSet(
                request: encode(
                    ChangeSetRequest(runId: FakePlace.run, changeSetId: set.changeSet.id)),
                reply: $0)
        }
        #expect(Set(detail.rows.map(\.displayPath)) == ["a.txt", "new.txt"])

        _ = try await ask(DeleteRunReply.self) {
            api.deleteRun(
                request: encode(
                    DeleteRunRequest(runId: FakePlace.run, authorization: Data(count: 32))),
                reply: $0)
        }
        #expect(await !bench.service.holds(Self.run))
        await bench.close()
    }

    @Test func theRulesChangeInTheRunOnly() async throws {
        let bench = try await Bench()
        bench.place.state.withLock {
            $0.run = #"{"id":"\#(FakePlace.run)","state":"running","level":"container"}"#
        }
        _ = try await bench.service.start(bench.request(live: true)) { _ in }
        let api = bench.api
        let before = try await ask(RunPolicyReply.self) {
            api.runPolicy(request: encode(RunPolicyRequest(runId: FakePlace.run)), reply: $0)
        }
        #expect(
            before.rules.map(\.id) == ["rule-1", "one"] && before.rules.allSatisfy(\.removable))
        _ = try await ask(AllowRuleReply.self) {
            api.allowRule(
                request: encode(
                    AllowRuleRequest(
                        runId: FakePlace.run, rule: ConfigRule(host: "two.example", id: "two"))),
                reply: $0)
        }
        _ = try await ask(RemoveRuleReply.self) {
            api.removeRule(
                request: encode(RemoveRuleRequest(runId: FakePlace.run, ruleId: "one")), reply: $0)
        }
        let after = try await ask(RunPolicyReply.self) {
            api.runPolicy(request: encode(RunPolicyRequest(runId: FakePlace.run)), reply: $0)
        }
        #expect(after.rules.map(\.host) == ["example.com", "two.example"])
        // A call that nobody brought to clusters does not reach such a run.
        await #expect(throws: AviaryError.self) {
            try await ask(Bool.self) { api.pauseRun(runId: FakePlace.run, reply: $0) }
        }
        await bench.close()
    }

    @Test func aQuestionOfTheProgramGoesBackWithTheAnswer() async throws {
        let bench = try await Bench()
        _ = try await bench.service.start(bench.request(live: true)) { _ in }
        let run = try #require(await bench.service.runs.run(FakePlace.run))
        var now = ClusterRuns.Live()
        now.questions = Data(
            """
            {"access_requests":[
            {"id":"q1","kind":"host","target":"a.example\\u001b[2J","raised_at":"2027-01-02T10:00:00Z","answers":["deny","once"]},
            {"id":"q2","kind":"ssh","target":"x","raised_at":"2027-01-02T10:00:00Z","answers":["deny","once"]},
            {"id":"q3","kind":"new","target":"x","raised_at":"2027-01-02T10:00:00Z","answers":["deny"]}
            ]}
            """.utf8)
        let open = bench.questions.open(run, now)
        let one = try #require(open.first)
        #expect(open.count == 1 && one.kind == .host && one.id != "q1")
        #expect(!one.target.contains("\u{1b}") && one.answers == [.deny, .once])
        #expect(bench.questions.open(run, now).first?.id == one.id)
        await bench.close()
    }

    @Test func aSignatureIsAskedHereAndNamesWhatIsNotKnown() async throws {
        let bench = try await Bench()
        _ = try await bench.service.start(bench.request(live: true)) { _ in }
        let run = try #require(await bench.service.runs.run(FakePlace.run))
        let asked = try JSONDecoder().decode(
            ClusterSignQuestion.self,
            from: Data(
                #"{"question":1,"key":"SHA256:k","git":false,"user":"git","host":"git.example","host_checked":false,"host_elsewhere":false,"once_only":true}"#
                    .utf8))
        let facts = RunPolicyFacts(
            mode: .allowlist,
            forbidden: ForbiddenFolders(homeFolder: "/h", configRoot: "/c", dataFolder: "/d"),
            isDenied: { _, _ in false })
        let answer = Task { await bench.questions.ask(run, asked, facts) }
        try await bench.until("the question") { await !bench.service.openRequests().isEmpty }
        let open = try #require(await bench.service.openRequests().first)
        #expect(open.target == "git@git.example" && open.answers == [.deny, .once])
        #expect(open.reason?.contains("does not know this server") == true)
        let api = bench.api
        _ = try await ask(AccessRequest.self) {
            api.answerAccessRequest(
                request: encode(
                    AnswerAccessRequestRequest(runId: FakePlace.run, id: open.id, answer: .once)),
                reply: $0)
        }
        #expect(await answer.value == .once)

        let late = Task { await bench.questions.ask(run, asked, facts) }
        try await bench.until("the second") { await !bench.service.openRequests().isEmpty }
        late.cancel()
        #expect(await late.value == nil)
        #expect(await bench.service.openRequests().isEmpty)
        await bench.close()
    }

    @Test func whatAClusterHasNotIsRefusedAndNotLeftOut() async throws {
        let bench = try await Bench()
        var ports = bench.request()
        ports.ports = ["8080:80"]
        var direct = bench.request()
        direct.filesystemMode = .direct
        for request in [ports, direct] {
            await #expect(throws: AviaryError.self) {
                try await bench.service.start(request) { _ in }
            }
        }
        // A policy that closes the Direct mount closes the live folder too.
        let held = try await Bench(direct: false)
        await #expect(throws: AviaryError.self) {
            try await held.service.start(held.request(live: true)) { _ in }
        }
        #expect(held.place.bodies("create").isEmpty && held.place.bodies("new-line").isEmpty)
        await held.close()
        #expect(bench.place.bodies("create").isEmpty)
        #expect(
            try FileManager.default.contentsOfDirectory(atPath: bench.data.root.path + "/runs")
                .isEmpty)
        await bench.close()
    }
}
