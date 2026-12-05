import Foundation
import Testing

@testable import AviaryAppCore

/// A program that gives fixed output in pieces and then ends as told. It never starts a
/// process; it records what it was asked to start.
final class FakeCatalogRunner: ModelCatalogProcessRunner, @unchecked Sendable {
    /// What one place gives: its output pieces and how it ends.
    struct Reply: Sendable {
        let chunks: [Data]
        let end: ModelCatalogRunEnd
        init(lines: [String], end: ModelCatalogRunEnd = .exited(0)) {
            chunks = lines.map { Data(($0 + "\n").utf8) }
            self.end = end
        }
        init(chunks: [Data], end: ModelCatalogRunEnd) {
            self.chunks = chunks
            self.end = end
        }
    }

    private let lock = NSLock()
    private let byPath: [String: Reply]
    private let reply: Reply
    private let versions: [String: String]
    private(set) var launches: [ModelCatalogLaunch] = []
    private(set) var versionLaunches: [ModelCatalogLaunch] = []
    private(set) var inputs: [Data] = []
    private(set) var timeLimits: [Duration] = []
    private(set) var folderExisted: [Bool] = []
    private(set) var piecesTaken = 0

    /// `reply` answers every place not in `byPath`; `versions` is the output of the version
    /// call by place (none: the call fails with no output).
    init(
        _ chunks: [Data], end: ModelCatalogRunEnd = .exited(0), byPath: [String: Reply] = [:],
        versions: [String: String] = [:]
    ) {
        self.reply = Reply(chunks: chunks, end: end)
        self.byPath = byPath
        self.versions = versions
    }

    convenience init(
        lines: [String], end: ModelCatalogRunEnd = .exited(0), byPath: [String: Reply] = [:],
        versions: [String: String] = [:]
    ) {
        self.init(
            lines.map { Data(($0 + "\n").utf8) }, end: end, byPath: byPath, versions: versions)
    }

    /// The `initialize` calls; version calls are counted apart.
    var calls: Int { lock.withLock { launches.count } }
    var versionCalls: Int { lock.withLock { versionLaunches.count } }

    func run(
        _ launch: ModelCatalogLaunch, input: Data, timeLimit: Duration,
        output: @escaping @Sendable (Data) -> Bool
    ) async -> ModelCatalogRunEnd {
        if launch.arguments == AgentModelCatalog.versionArguments {
            lock.withLock { versionLaunches.append(launch) }
            guard let text = versions[launch.executable.path] else { return .exited(1) }
            return output(Data(text.utf8)) ? .stoppedByReader : .exited(0)
        }
        var isFolder: ObjCBool = false
        let exists = FileManager.default.fileExists(
            atPath: launch.workingDirectory.path, isDirectory: &isFolder)
        let empty =
            ((try? FileManager.default.contentsOfDirectory(atPath: launch.workingDirectory.path))
            ?? ["x"]).isEmpty
        lock.withLock {
            launches.append(launch)
            inputs.append(input)
            timeLimits.append(timeLimit)
            folderExisted.append(exists && isFolder.boolValue && empty)
        }
        let reply = byPath[launch.executable.path] ?? self.reply
        for chunk in reply.chunks {
            lock.withLock { piecesTaken += 1 }
            if output(chunk) { return reply.end == .timedOut ? .timedOut : .stoppedByReader }
        }
        return reply.end
    }
}

/// A program that never answers: it waits out the time limit it is given and records it.
final class SlowCatalogRunner: ModelCatalogProcessRunner, @unchecked Sendable {
    private let lock = NSLock()
    private var given: [Duration] = []
    var limits: [Duration] { lock.withLock { given } }

    func run(
        _ launch: ModelCatalogLaunch, input: Data, timeLimit: Duration,
        output: @escaping @Sendable (Data) -> Bool
    ) async -> ModelCatalogRunEnd {
        lock.withLock { given.append(timeLimit) }
        try? await Task.sleep(for: timeLimit)
        return .timedOut
    }
}

@Suite struct AgentModelCatalogTests {
    static let fallback = ["opus", "sonnet"]

    /// A home folder of the test's own; the real one is never looked at.
    static let home = URL(fileURLWithPath: "/nonexistent-aviary-test-home")

    static func answer(_ models: String, id: String = "r1") -> String {
        #"{"type":"control_response","response":{"subtype":"success","request_id":""# + id
            + #"","response":{"models":"# + models
            + #","account":{"email":"person@example.com","subscriptionType":"max"}}}}"#
    }

    static func model(_ value: String, _ label: String = "L", _ text: String = "D") -> String {
        let encoded = try! JSONEncoder().encode([
            "value": value, "displayName": label, "description": text,
        ])
        return String(decoding: encoded, as: UTF8.self)
    }

    private func catalog(
        _ runner: FakeCatalogRunner, installed: Set<String> = ["/opt/homebrew/bin/claude"],
        environment: [String: String] = ["PATH": "/usr/bin", "HOME": "/x"]
    ) -> AgentModelCatalog {
        AgentModelCatalog(
            fallbackModels: Self.fallback, runner: runner, home: Self.home,
            environment: environment, temporaryRoot: FileManager.default.temporaryDirectory,
            isExecutable: { installed.contains($0.path) })
    }

    // MARK: The call

    @Test func theRequestAndTheLaunchFollowTheRuling() async throws {
        let runner = FakeCatalogRunner(lines: [
            #"{"type":"system","subtype":"hook_started"}"#,
            Self.answer(
                "[" + Self.model("default", "Default") + "," + Self.model("opus", "Opus 5.5") + "]"),
        ])
        let list = await catalog(
            runner,
            environment: [
                "PATH": "/usr/bin", "AVIARY_HOME": "/a", "AVIARYD_SOCKET": "/s",
                "CLAUDE_CODE_OAUTH_TOKEN": "t", "ANTHROPIC_API_KEY": "k", "LANG": "en",
                "ANTHROPIC_AUTH_TOKEN": "a", "ANTHROPIC_BASE_URL": "https://x", "aviary_x": "1",
                "Aviary_Y": "2", "NODE_OPTIONS": "--require=/tmp/x.js", "CLAUDE_CONFIG_DIR": "/c",
            ]
        ).list()
        #expect(list.source == .claudeCode)
        #expect(
            list.entries == [AgentModelEntry(value: "opus", label: "Opus 5.5", description: "D")])
        let launch = try #require(runner.launches.first)
        #expect(launch.executable.path == "/opt/homebrew/bin/claude")
        #expect(
            launch.arguments == [
                "-p", "--input-format", "stream-json", "--output-format", "stream-json",
                "--verbose",
            ])
        #expect(
            String(decoding: runner.inputs[0], as: UTF8.self)
                == #"{"type":"control_request","request_id":"r1","request":{"subtype":"initialize"}}"#
                + "\n")
        #expect(
            launch.environment == ["PATH": "/usr/bin", "LANG": "en", "CLAUDE_CONFIG_DIR": "/c"])
        // One overall limit: the call gets what is left of the 20 seconds.
        #expect(runner.timeLimits.count == 1)
        #expect(runner.timeLimits.allSatisfy { $0 <= .seconds(20) && $0 > .seconds(15) })
        // The working folder was an empty folder of its own and is gone afterwards.
        #expect(runner.folderExisted == [true])
        #expect(launch.workingDirectory.lastPathComponent.hasPrefix("aviary-model-list-"))
        #expect(!FileManager.default.fileExists(atPath: launch.workingDirectory.path))
    }

    @Test func theProgramIsLookedForOnlyInTheFixedPlaces() async {
        #expect(
            AgentModelCatalog.programPlaces(home: Self.home).map(\.path) == [
                "/nonexistent-aviary-test-home/.local/bin/claude", "/opt/homebrew/bin/claude",
                "/usr/local/bin/claude",
            ])
        let runner = FakeCatalogRunner(lines: [Self.answer("[" + Self.model("opus") + "]")])
        _ = await catalog(
            runner,
            installed: ["/nonexistent-aviary-test-home/.local/bin/claude", "/usr/local/bin/claude"]
        ).list()
        // Ruling K1: every trusted place is asked, and only those.
        #expect(
            Set(runner.launches.map(\.executable.path)) == [
                "/nonexistent-aviary-test-home/.local/bin/claude", "/usr/local/bin/claude",
            ])
        #expect(runner.calls == 2)
    }

    // MARK: Ruling K1: every place, the newest version

    static let local = "/nonexistent-aviary-test-home/.local/bin/claude"
    static let brew = "/opt/homebrew/bin/claude"
    static let usr = "/usr/local/bin/claude"

    static func answer(_ values: [String], version: String?) -> String {
        let models = "[" + values.map { model($0, $0.uppercased()) }.joined(separator: ",") + "]"
        let tail =
            version.map { #","claude_code_version":"# + "\"\($0)\"" } ?? ""
        return #"{"type":"control_response","response":{"subtype":"success","request_id":"r1","#
            + #""response":{"models":"# + models + tail + "}}}"
    }

    @Test func theNewestVersionWinsOverALongerList() async {
        let runner = FakeCatalogRunner(
            lines: [],
            byPath: [
                Self.local: .init(lines: [Self.answer(["a", "b", "c"], version: "2.1.81")]),
                Self.brew: .init(lines: [Self.answer(["x"], version: "2.1.326")]),
            ])
        let list = await catalog(runner, installed: [Self.local, Self.brew]).list()
        #expect(list.source == .claudeCode)
        #expect(list.version == "2.1.326")
        #expect(list.entries.map(\.value) == ["x"])
        #expect(runner.versionCalls == 0)
        #expect(
            SessionSettingsText.modelListCaption(list) == "From Claude Code 2.1.326 on this Mac")
    }

    @Test func versionsCompareByNumberNotByText() async {
        let runner = FakeCatalogRunner(
            lines: [],
            byPath: [
                Self.local: .init(lines: [Self.answer(["a"], version: "2.1.9")]),
                Self.brew: .init(lines: [Self.answer(["b", "c"], version: "2.1.10")]),
                Self.usr: .init(lines: [Self.answer(["d", "e", "f"], version: "2.1.10.0")]),
            ])
        let list = await catalog(runner, installed: [Self.local, Self.brew, Self.usr]).list()
        // 2.1.10 and 2.1.10.0 are equal, so the longer list wins.
        #expect(list.entries.map(\.value) == ["d", "e", "f"])
        #expect(list.version == "2.1.10.0")
    }

    @Test func equalOrUnknownVersionsTakeTheLongerListThenTheEarlierPlace() async {
        let equal = FakeCatalogRunner(
            lines: [],
            byPath: [
                Self.local: .init(lines: [Self.answer(["a"], version: "2.0.0")]),
                Self.brew: .init(lines: [Self.answer(["b", "c"], version: "2.0.0")]),
            ])
        #expect(
            await catalog(equal, installed: [Self.local, Self.brew]).list().entries.map(\.value)
                == ["b", "c"])
        let unknown = FakeCatalogRunner(
            lines: [],
            byPath: [
                Self.local: .init(lines: [Self.answer(["a", "b"], version: nil)]),
                Self.brew: .init(lines: [Self.answer(["c"], version: "9.0.0")]),
            ])
        let list = await catalog(unknown, installed: [Self.local, Self.brew]).list()
        #expect(list.entries.map(\.value) == ["a", "b"])
        #expect(list.version == nil)
        #expect(SessionSettingsText.modelListCaption(list) == "From Claude Code on this Mac")
        let tie = FakeCatalogRunner(
            lines: [],
            byPath: [
                Self.local: .init(lines: [Self.answer(["a"], version: "1.0")]),
                Self.brew: .init(lines: [Self.answer(["b"], version: "1.0")]),
            ])
        #expect(
            await catalog(tie, installed: [Self.local, Self.brew]).list().entries.map(\.value)
                == ["a"])
    }

    @Test func anAnswerWithoutAVersionAsksTheVersionOnce() async {
        let runner = FakeCatalogRunner(
            lines: [],
            byPath: [
                Self.local: .init(lines: [Self.answer(["a", "b", "c"], version: nil)]),
                Self.brew: .init(lines: [Self.answer(["x"], version: "2.1.326")]),
            ],
            versions: [Self.local: "2.1.81 (Claude Code)\nmore\n"])
        let list = await catalog(runner, installed: [Self.local, Self.brew]).list()
        #expect(list.version == "2.1.326")
        #expect(list.entries.map(\.value) == ["x"])
        #expect(runner.versionCalls == 1)
        let launch = runner.versionLaunches[0]
        #expect(launch.executable.path == Self.local)
        #expect(launch.arguments == ["--version"])
        #expect(launch.environment == ["PATH": "/usr/bin", "HOME": "/x"])
        #expect(launch.workingDirectory.lastPathComponent.hasPrefix("aviary-model-list-"))
        // The version from the call is used when it is the newest.
        let alone = FakeCatalogRunner(
            lines: [Self.answer(["a"], version: nil)], versions: [Self.brew: "3.0.1 (Claude Code)"])
        #expect(await catalog(alone).list().version == "3.0.1")
    }

    @Test func missingSlowAndFailingPlacesAreSkipped() async {
        let runner = FakeCatalogRunner(
            lines: [],
            byPath: [
                Self.local: .init(lines: [], end: .timedOut),
                Self.brew: .init(lines: ["not json"], end: .exited(1)),
                Self.usr: .init(lines: [Self.answer(["z"], version: "1.2.3")]),
            ])
        let list = await catalog(runner, installed: [Self.local, Self.brew, Self.usr]).list()
        #expect(list.entries.map(\.value) == ["z"])
        #expect(list.version == "1.2.3")
        // When none answers, the reason is the one of the first place asked.
        let none = FakeCatalogRunner(
            lines: [],
            byPath: [
                Self.local: .init(lines: [], end: .timedOut),
                Self.brew: .init(lines: [], end: .couldNotStart),
            ])
        #expect(
            await catalog(none, installed: [Self.local, Self.brew]).list().source
                == .builtIn(.timedOut))
    }

    @Test func theWholeReadKeepsOneTimeLimit() async {
        let runner = SlowCatalogRunner()
        let catalog = AgentModelCatalog(
            fallbackModels: Self.fallback, runner: runner, home: Self.home, environment: [:],
            temporaryRoot: FileManager.default.temporaryDirectory, timeLimit: .milliseconds(600),
            isExecutable: { [Self.local, Self.brew, Self.usr].contains($0.path) })
        let started = ContinuousClock.now
        let list = await catalog.list()
        #expect(ContinuousClock.now - started < .seconds(3))
        #expect(list.source == .builtIn(.timedOut))
        #expect(runner.limits.count == 3)
        #expect(runner.limits.allSatisfy { $0 <= .milliseconds(600) })
    }

    @Test func versionTextIsCheckedStrictly() {
        #expect(AgentModelCatalog.programVersion("2.1.326 (Claude Code)") == "2.1.326")
        #expect(AgentModelCatalog.programVersion("  2.1.81\n") == "2.1.81")
        #expect(AgentModelCatalog.programVersion("1.0.0-beta") == "1.0.0")
        for bad in [
            "", "v2.1", "2..1", ".2", "2.", "1234567.1", "1.2.3.4.5.6.7", "2.1\u{202E}",
            "\u{0662}.1", String(repeating: "1.", count: 20) + "1", "{\"x\":1}",
        ] {
            #expect(AgentModelCatalog.programVersion(bad) == nil, "\(bad)")
        }
        let line = Data(
            Self.answer(["a"], version: "2.1.3\u{202E}<b>").utf8)
        #expect(AgentModelCatalog.version(fromAnswer: line) == nil)
        #expect(AgentModelCatalog.entries(fromAnswer: line)?.map(\.value) == ["a"])
        let numeric = Data(
            Self.answer(["a"], version: nil).replacingOccurrences(
                of: #""models":"#, with: #""claude_code_version":5,"models":"#
            ).utf8)
        #expect(AgentModelCatalog.version(fromAnswer: numeric) == nil)
        #expect(AgentModelCatalog.entries(fromAnswer: numeric)?.map(\.value) == ["a"])
    }

    @Test func theFirstLineReaderIsBounded() {
        let reader = FirstLineReader(maxBytes: 8)
        #expect(!reader.feed(Data("1.2".utf8)))
        #expect(reader.feed(Data(".3 and much more".utf8)))
        #expect(reader.line == "1.2.3 an")
        let lines = FirstLineReader(maxBytes: 256)
        #expect(lines.feed(Data("4.5\nrest".utf8)))
        #expect(lines.line == "4.5")
    }

    @Test func noProgramGivesTheBuiltInListAndStartsNothing() async {
        let runner = FakeCatalogRunner(lines: [])
        let list = await catalog(runner, installed: []).list()
        #expect(list.source == .builtIn(.notInstalled))
        #expect(list.entries.map(\.value) == Self.fallback)
        #expect(list.entries.map(\.label) == ["Opus", "Sonnet"])
        #expect(runner.calls == 0)
    }

    @Test func theListIsAskedOnceUntilRefresh() async {
        let runner = FakeCatalogRunner(lines: [Self.answer("[" + Self.model("opus") + "]")])
        let catalog = catalog(runner)
        _ = await catalog.list()
        _ = await catalog.list()
        #expect(runner.calls == 1)
        _ = await catalog.list(refresh: true)
        #expect(runner.calls == 2)
    }

    @Test func aLongAnswerAfterHookLinesInSmallPiecesIsRead() async {
        let models = (0..<50).map {
            Self.model("model-\($0)", "Model \($0)", String(repeating: "d", count: 900))
        }
        let text =
            (0..<20).map { #"{"type":"system","subtype":"hook_response","n":\#($0)}"# }
            .joined(separator: "\n") + "\n" + Self.answer("[" + models.joined(separator: ",") + "]")
            + "\n"
        #expect(text.utf8.count > 40_000)
        let bytes = Data(text.utf8)
        let pieces = stride(from: 0, to: bytes.count, by: 1000).map {
            bytes.subdata(in: $0..<min($0 + 1000, bytes.count))
        }
        let list = await catalog(FakeCatalogRunner(pieces)).list()
        #expect(list.source == .claudeCode)
        #expect(list.entries.count == 50)
        #expect(list.entries[0].description.count == 80)
    }

    @Test func anAnswerWithNoLineEndIsRead() async {
        let runner = FakeCatalogRunner([Data(Self.answer("[" + Self.model("opus") + "]").utf8)])
        #expect(await catalog(runner).list().source == .claudeCode)
    }

    @Test func anotherRequestsAnswerIsNotTaken() async {
        let runner = FakeCatalogRunner(lines: [
            Self.answer("[" + Self.model("opus") + "]", id: "r2")
        ])
        #expect(await catalog(runner).list().source == .builtIn(.unreadable))
    }

    // MARK: Security negative tests

    @Test func anAnswerThatIsNotJSONGivesTheBuiltInList() async {
        let runner = FakeCatalogRunner(lines: [
            #"{"type":"control_response","response":{"models":["#, "not json at all",
        ])
        let list = await catalog(runner).list()
        #expect(list.source == .builtIn(.unreadable))
        #expect(list.entries.map(\.value) == Self.fallback)
    }

    @Test func noAnswerLineGivesTheBuiltInList() async {
        let runner = FakeCatalogRunner(lines: [#"{"type":"system"}"#, #"{"type":"result"}"#])
        #expect(await catalog(runner).list().source == .builtIn(.unreadable))
    }

    @Test func anAnswerOverTheBoundIsNotRead() async {
        // One hook line of just over 1 MB, then a valid answer: the reader stops at the bound.
        let big = Data(repeating: 0x61, count: AgentModelCatalog.maxOutputBytes)
        let runner = FakeCatalogRunner(
            [big, Data(("\n" + Self.answer("[" + Self.model("opus") + "]") + "\n").utf8)])
        let list = await catalog(runner).list()
        #expect(list.source == .builtIn(.unreadable))
        #expect(runner.piecesTaken == 2)
        // A single answer line over the bound is not read either.
        let pad = String(repeating: "x", count: AgentModelCatalog.maxOutputBytes)
        let long = FakeCatalogRunner(lines: [Self.answer("[" + Self.model("opus", pad) + "]")])
        #expect(await catalog(long).list().source == .builtIn(.unreadable))
    }

    @Test func badValuesAreDropped() async {
        let bad = [
            "opus model", "op/us", "-opus", String(repeating: "a", count: 65), "", "a;b",
            "\u{00E9}t\u{00E9}", "../x", "*other", "\u{212A}", "a\u{212A}b",
        ]
        let models =
            bad.map { Self.model($0) } + [Self.model("sonnet")]
            + [#"{"value":42,"displayName":"N"}"#, #""opus""#, "null"]
        let list = await catalog(
            FakeCatalogRunner(lines: [Self.answer("[" + models.joined(separator: ",") + "]")])
        ).list()
        #expect(list.source == .claudeCode)
        #expect(list.entries.map(\.value) == ["sonnet"])
        // Only bad values: the built-in list.
        let none = await catalog(
            FakeCatalogRunner(lines: [
                Self.answer("[" + bad.map { Self.model($0) }.joined(separator: ",") + "]")
            ])
        ).list()
        #expect(none.source == .builtIn(.unreadable))
    }

    @Test func atMost64EntriesAreKept() async {
        let models = (0..<100).map { Self.model("m\($0)") }
        let list = await catalog(
            FakeCatalogRunner(lines: [Self.answer("[" + models.joined(separator: ",") + "]")])
        ).list()
        #expect(list.entries.count == 64)
        #expect(list.entries.last?.value == "m63")
    }

    @Test func labelsAreCleanedAndCut() async {
        let label = "Op\u{0007}us\u{202E}evil\u{0000}\n" + String(repeating: "x", count: 200)
        let text = "a\u{2066}b\u{200B}c\tq"
        let list = await catalog(
            FakeCatalogRunner(lines: [Self.answer("[" + Self.model("opus", label, text) + "]")])
        ).list()
        let entry = list.entries[0]
        #expect(entry.label.hasPrefix("Opusevil"))
        #expect(entry.label.count == 80)
        #expect(entry.description == "abcq")
        for scalar in (entry.label + entry.description).unicodeScalars {
            #expect(![.control, .format].contains(scalar.properties.generalCategory), "\(scalar)")
        }
        // An empty or all-control label falls back to the name's own label.
        let blank = await catalog(
            FakeCatalogRunner(lines: [
                Self.answer("[" + Self.model("claude-opus-5-5", "\u{202E}") + "]")
            ])
        ).list()
        #expect(blank.entries[0].label == "Opus 5.5")
    }

    @Test func theAccountIsNotKept() async {
        let list = await catalog(
            FakeCatalogRunner(lines: [Self.answer("[" + Self.model("opus") + "]")])
        ).list()
        #expect(!String(describing: list).contains("person@example.com"))
        #expect(!String(describing: list).contains("max"))
    }

    @Test func aProgramThatNeverAnswersReportsTheLimit() async {
        let runner = FakeCatalogRunner(lines: [#"{"type":"system"}"#], end: .timedOut)
        let list = await catalog(runner).list()
        #expect(list.source == .builtIn(.timedOut))
        #expect(list.entries.map(\.value) == Self.fallback)
        #expect(!FileManager.default.fileExists(atPath: runner.launches[0].workingDirectory.path))
    }

    @Test func aProgramThatExitsNonZeroGivesTheBuiltInList() async {
        let list = await catalog(FakeCatalogRunner(lines: ["error"], end: .exited(1))).list()
        #expect(list.source == .builtIn(.failed))
        let notStarted = await catalog(FakeCatalogRunner(lines: [], end: .couldNotStart)).list()
        #expect(notStarted.source == .builtIn(.failed))
    }

    @Test func anErrorAnswerGivesTheBuiltInList() async {
        let line =
            #"{"type":"control_response","response":{"subtype":"error","request_id":"r1","error":"x"}}"#
        #expect(
            await catalog(FakeCatalogRunner(lines: [line])).list().source == .builtIn(.unreadable))
    }

    // MARK: The definition names the reader

    @Test func onlyADefinitionThatNamesTheReaderGivesAFallback() throws {
        let named =
            #"{"launch":{"argv":["c"],"modelList":"claude-code-initialize","models":["opus","bad name"]}}"#
        #expect(AgentModelCatalog.readerFallback(definition: Data(named.utf8)) == ["opus"])
        for other in [
            #"{"launch":{"argv":["c"],"models":["opus"]}}"#,
            #"{"launch":{"argv":["c"],"modelList":"other","models":["opus"]}}"#,
            "not json",
        ] {
            #expect(AgentModelCatalog.readerFallback(definition: Data(other.utf8)) == nil)
        }
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { url.deleteLastPathComponent() }
        url.appendPathComponent("Resources/agents")
        let builtIn = try #require(AgentModelCatalog.readerFallback(definitionsIn: url))
        #expect(builtIn.contains("opus"))
    }

    @Test func theSharedCatalogIsAbsentInTests() {
        #expect(AgentModelCatalog.shared == nil)
    }

    // MARK: The real runner, with a harmless program (never `claude`)

    @Test func theSystemRunnerReapsAProgramThatEnds() async {
        let folder = FileManager.default.temporaryDirectory
        let launch = ModelCatalogLaunch(
            executable: URL(fileURLWithPath: "/bin/echo"), arguments: ["hello"],
            environment: [:], workingDirectory: folder)
        let collected = Collected()
        let end = await SystemModelCatalogRunner().run(
            launch, input: Data(), timeLimit: .seconds(10),
            output: {
                collected.add($0)
                return false
            })
        #expect(end == .exited(0))
        #expect(collected.text == "hello\n")
    }

    @Test func theSystemRunnerEndsAProgramAtTheLimit() async {
        let launch = ModelCatalogLaunch(
            executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["30"],
            environment: [:], workingDirectory: FileManager.default.temporaryDirectory)
        let started = ContinuousClock.now
        let end = await SystemModelCatalogRunner().run(
            launch, input: Data(), timeLimit: .milliseconds(300), output: { _ in false })
        #expect(end == .timedOut)
        #expect(ContinuousClock.now - started < .seconds(10))
    }

    @Test func theSystemRunnerStopsWhenTheReaderHasEnough() async {
        let launch = ModelCatalogLaunch(
            executable: URL(fileURLWithPath: "/bin/cat"), arguments: [],
            environment: [:], workingDirectory: FileManager.default.temporaryDirectory)
        let end = await SystemModelCatalogRunner().run(
            launch, input: Data("line\n".utf8), timeLimit: .seconds(10), output: { _ in true })
        #expect(end == .stoppedByReader)
    }

    @Test func theSystemRunnerReportsAProgramThatCannotStart() async {
        let launch = ModelCatalogLaunch(
            executable: URL(fileURLWithPath: "/nonexistent-aviary-test/claude"), arguments: [],
            environment: [:], workingDirectory: FileManager.default.temporaryDirectory)
        let end = await SystemModelCatalogRunner().run(
            launch, input: Data(), timeLimit: .seconds(5), output: { _ in false })
        #expect(end == .couldNotStart)
    }
}

/// Review 1 of wave 9: the system runner ends the whole process group, never waits on the
/// pipe's end, and the reader's other limits. Every program here is a small shell script in a
/// temporary folder of the test's own; none is `claude` and none uses the network.
///
/// Ruling K1: no fixture may outlive its test. Every loop of a fixture is bounded (a stray one
/// ends by itself within seconds), every script writes its own pid to `leader`, and every test
/// calls `end(_:)` in a `defer`, which kills each recorded process still in the fixture's group,
/// also when the test failed, and removes the folder.
@Suite struct AgentModelCatalogReviewTests {
    private static func script(_ body: String) throws -> (URL, URL) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(
            "aviary-model-list-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let file = folder.appendingPathComponent("program.sh")
        try ("#!/bin/sh\necho $$ > leader\n" + body + "\n").write(
            to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        return (folder, file)
    }

    /// A shell loop that sleeps one second at a time and ends by itself after `seconds`.
    private static func boundedLoop(_ seconds: Int) -> String {
        "i=0; while [ $i -lt \(seconds) ]; do sleep 1; i=$((i+1)); done"
    }

    /// Ends what a fixture left: the leader's group members it recorded and any other living
    /// member of that group, then removes the folder. A pid is only killed while it is still
    /// in the fixture's group, so a reused pid of another process is never touched.
    private static func end(_ folder: URL) {
        func read(_ name: String) -> pid_t? {
            (try? String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8))
                .flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        }
        if let leader = read("leader"), leader > 1 {
            var targets = SystemModelCatalogRunner.livingMembers(of: leader)
            if let child = read("grandchild"), child > 1, child != leader,
                getpgid(child) == leader
            {
                targets.append(child)
            }
            for pid in Set(targets) where getpgid(pid) == leader { kill(pid, SIGKILL) }
        }
        try? FileManager.default.removeItem(at: folder)
    }

    private static func launch(_ file: URL, _ folder: URL) -> ModelCatalogLaunch {
        ModelCatalogLaunch(
            executable: file, arguments: [], environment: ["PATH": "/bin:/usr/bin"],
            workingDirectory: folder)
    }

    /// The pid a script wrote, read after the run.
    private static func pid(in folder: URL) throws -> pid_t {
        let text = try String(
            contentsOf: folder.appendingPathComponent("grandchild"), encoding: .utf8)
        return try #require(pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)))
    }

    /// Whether a process is gone, waiting up to two seconds for launchd to reap an orphan.
    private static func isGone(_ pid: pid_t) async -> Bool {
        for _ in 0..<40 {
            if kill(pid, 0) == -1 && errno == ESRCH { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return false
    }

    /// Security negative test (finding 3): the program ends but leaves a grandchild that holds
    /// the output pipe. The call returns at once and the grandchild is ended.
    @Test func aGrandchildHoldingThePipeIsEndedAndNotWaitedFor() async throws {
        let (folder, file) = try Self.script(
            """
            sh -c 'echo $$ > grandchild; exec sleep 10' &
            sleep 0.3
            echo '{"type":"system"}'
            exit 3
            """)
        defer { Self.end(folder) }
        let started = ContinuousClock.now
        let end = await SystemModelCatalogRunner(killGrace: .milliseconds(300)).run(
            Self.launch(file, folder), input: Data(), timeLimit: .seconds(20),
            output: { _ in false })
        #expect(end == .exited(3))
        #expect(ContinuousClock.now - started < .seconds(5))
        #expect(await Self.isGone(try Self.pid(in: folder)))
    }

    /// Finding 3: the reader has its answer while a grandchild holds the pipe.
    @Test func theGroupIsEndedWhenTheReaderHasEnough() async throws {
        let (folder, file) = try Self.script(
            """
            sh -c 'echo $$ > grandchild; exec sleep 10' &
            sleep 0.3
            echo answer
            sleep 10
            """)
        defer { Self.end(folder) }
        let started = ContinuousClock.now
        let end = await SystemModelCatalogRunner(killGrace: .milliseconds(300)).run(
            Self.launch(file, folder), input: Data(), timeLimit: .seconds(20),
            output: { String(decoding: $0, as: UTF8.self).contains("answer") })
        #expect(end == .stoppedByReader)
        #expect(ContinuousClock.now - started < .seconds(5))
        #expect(await Self.isGone(try Self.pid(in: folder)))
    }

    /// Security negative test: a program and a grandchild that ignore SIGTERM and never answer
    /// are ended with SIGKILL after the grace.
    @Test func aProgramThatIgnoresTermIsKilledAtTheLimit() async throws {
        // The script waits until the grandchild has written its pid, so the limit never
        // comes while the grandchild is still being started.
        let (folder, file) = try Self.script(
            """
            trap '' TERM
            sh -c 'trap "" TERM; echo $$ > grandchild; \(Self.boundedLoop(15))' &
            j=0; while [ ! -s grandchild ] && [ $j -lt 50 ]; do sleep 0.1; j=$((j+1)); done
            \(Self.boundedLoop(15))
            """)
        defer { Self.end(folder) }
        let started = ContinuousClock.now
        let end = await SystemModelCatalogRunner(killGrace: .milliseconds(300)).run(
            Self.launch(file, folder), input: Data(), timeLimit: .milliseconds(1500),
            output: { _ in false })
        #expect(end == .timedOut)
        #expect(ContinuousClock.now - started < .seconds(6))
        #expect(await Self.isGone(try Self.pid(in: folder)))
        #expect(SystemModelCatalogRunner.livingMembers(of: try Self.leader(in: folder)).isEmpty)
    }

    /// Ruling K1, the leak: a member that is in the middle of a fork when SIGKILL comes leaves
    /// a child that never got it. The runner sends SIGKILL again until the group is empty, so
    /// no member of a program that forks all the time outlives the call.
    @Test func aProgramThatForksAllTheTimeLeavesNoMember() async throws {
        let (folder, file) = try Self.script(
            """
            trap '' TERM
            k=0
            while [ $k -lt 400 ]; do
              ( trap '' TERM; \(Self.boundedLoop(10)) ) &
              k=$((k+1))
            done
            wait
            """)
        defer { Self.end(folder) }
        let end = await SystemModelCatalogRunner(killGrace: .milliseconds(50)).run(
            Self.launch(file, folder), input: Data(), timeLimit: .milliseconds(400),
            output: { _ in false })
        #expect(end == .timedOut)
        let leader = try Self.leader(in: folder)
        #expect(SystemModelCatalogRunner.livingMembers(of: leader).isEmpty)
    }

    /// The pid of the fixture's script, which leads its process group.
    private static func leader(in folder: URL) throws -> pid_t {
        let text = try String(contentsOf: folder.appendingPathComponent("leader"), encoding: .utf8)
        return try #require(pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)))
    }

    /// The program runs in the folder it is given, with only the environment it is given.
    @Test func theProgramGetsItsFolderAndEnvironment() async throws {
        let (folder, file) = try Self.script("pwd -P; env | sort")
        defer { Self.end(folder) }
        let collected = Collected()
        let end = await SystemModelCatalogRunner().run(
            Self.launch(file, folder), input: Data(), timeLimit: .seconds(10),
            output: {
                collected.add($0)
                return false
            })
        #expect(end == .exited(0))
        let lines = collected.text.split(separator: "\n").map(String.init)
        #expect(lines.first.map { $0.hasSuffix("/" + folder.lastPathComponent) } == true)
        #expect(!lines.contains { $0.hasPrefix("HOME=") || $0.hasPrefix("AVIARY") })
        #expect(lines.contains("PATH=/bin:/usr/bin"))
    }

    /// Security negative test (finding 8): a place whose program or folder others may change
    /// is skipped.
    @Test func aProgramOthersCanChangeIsNotTrusted() throws {
        let (folder, file) = try Self.script("exit 0")
        defer { Self.end(folder) }
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        #expect(AgentModelCatalog.isTrustedProgram(file))
        let link = folder.appendingPathComponent("claude")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        #expect(AgentModelCatalog.isTrustedProgram(link))
        try FileManager.default.setAttributes([.posixPermissions: 0o775], ofItemAtPath: file.path)
        #expect(!AgentModelCatalog.isTrustedProgram(file))
        #expect(!AgentModelCatalog.isTrustedProgram(link))
        try FileManager.default.setAttributes([.posixPermissions: 0o757], ofItemAtPath: file.path)
        #expect(!AgentModelCatalog.isTrustedProgram(file))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o777], ofItemAtPath: folder.path)
        #expect(!AgentModelCatalog.isTrustedProgram(file))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        #expect(!AgentModelCatalog.isTrustedProgram(file))
        #expect(!AgentModelCatalog.isTrustedProgram(folder))
        #expect(!AgentModelCatalog.isTrustedProgram(folder.appendingPathComponent("none")))
    }

    /// Security negative test (finding 6): a sign that compares equal to a letter is refused.
    @Test func theNameCheckWorksOnBytes() {
        #expect(!SessionSettingsText.isModelName("\u{212A}"))
        #expect(!SessionSettingsText.isModelName("opus\u{0301}"))
        #expect(SessionSettingsText.isModelName("K"))
    }

    /// Security negative test (finding 7): combining marks do not make a label long.
    @Test func combiningMarksAreCutToo() {
        let label = String(
            repeating: "a" + String(repeating: "\u{0301}", count: 1000), count: 80)
        let clean = AgentModelCatalog.plainText(label)
        #expect(clean.unicodeScalars.count <= AgentModelCatalog.maxTextScalars)
        #expect(clean.count <= AgentModelCatalog.maxTextLength)
    }

    /// Security negative test (finding 10): a flood of empty lines under the bound is not
    /// decoded line by line. The count of decoded lines shows it; there is no limit by the
    /// clock, which a loaded machine would fail.
    @Test func emptyLinesAreNotDecoded() {
        let scanner = ControlResponseScanner(maxBytes: AgentModelCatalog.maxOutputBytes)
        let flood = Data(repeating: 0x0A, count: 900_000)
        for start in stride(from: 0, to: flood.count, by: 4096) {
            #expect(!scanner.feed(flood.subdata(in: start..<min(start + 4096, flood.count))))
        }
        #expect(scanner.feed(Data(("not json\n" + #"{"type":"system"}"# + "\n").utf8)) == false)
        let answer = AgentModelCatalogTests.answer("[" + AgentModelCatalogTests.model("opus") + "]")
        #expect(scanner.feed(Data((answer + "\n").utf8)))
        #expect(scanner.decoded == 2)
        #expect(scanner.finish() != nil)
    }
}

final class Collected: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    func add(_ chunk: Data) { lock.withLock { data.append(chunk) } }
    var text: String { lock.withLock { String(decoding: data, as: UTF8.self) } }
}
