import AviaryKit
import Foundation
import Testing

@testable import aviary

private let evil = "\u{1B}[31mred\u{1B}]0;pwned\u{07}\nnext\u{202E}txt"

/// The ways a person or a script asks for plain output. Each must give no escape byte at all.
enum PlainWay: String, CaseIterable, Sendable {
    case pipe, plainFlag, noColor, dumb

    var environment: [String: String] {
        switch self {
        case .pipe, .plainFlag: ["TERM": "xterm-256color"]
        case .noColor: ["TERM": "xterm-256color", "NO_COLOR": "1"]
        case .dumb: ["TERM": "dumb"]
        }
    }

    var style: TerminalStyle {
        TerminalStyle.decide(
            environment: environment, isTerminal: self != .pipe, width: 200,
            plainFlag: self == .plainFlag)
    }
}

/// Runs the output paths of the commands and keeps what they wrote, one block per command.
/// Texts from a run hold escape sequences, so the cleaning is exercised too.
struct OutputSample {
    let world: RunWorld
    let context: CLIContext
    var text = ""

    init(environment: [String: String], style: TerminalStyle) throws {
        world = try RunWorld(environment: environment)
        var context = world.context
        context.style = style
        context.interactive = true
        self.context = context
    }

    private mutating func keep(_ name: String, _ status: Int32) {
        let parts = [world.stdout, world.stderr].map {
            $0.replacingOccurrences(of: world.base, with: "<base>")
        }
        world.captured.output.withLock { $0 = "" }
        world.captured.error.withLock { $0 = "" }
        text += "=== \(name): \(status)\n--- out\n\(parts[0])--- err\n\(parts[1])"
    }

    mutating func run(
        _ arguments: [String], reachable: Bool = true, name: String? = nil
    ) async throws {
        let command = try AviaryCommand.parseAsRoot(arguments)
        let launcher = world.launcher(reachable: reachable)
        let services = world.services(launcher)
        let images = ImageServices(launcher: launcher, signals: { FakeSignalSource() })
        let lists = ListServices(
            launcher: launcher, now: { Date(timeIntervalSince1970: 1_780_000_000) },
            timeZone: TimeZone(identifier: "UTC")!)
        let status: Int32
        switch command {
        case let it as PsCommand: status = await it.perform(in: context, services: services)
        case let it as StopCommand: status = await it.perform(in: context, services: services)
        case let it as AttachCommand: status = await it.perform(in: context, services: services)
        case let it as RunCommand: status = await it.perform(in: context, services: services)
        case let it as ActivityCommand: status = await it.perform(in: context, services: lists)
        case let it as NetworkCommand: status = await it.perform(in: context, services: lists)
        case let it as ReviewCommand:
            status = await it.perform(
                in: context, services: ReviewServices(launcher: launcher, open: { _ in true }))
        case let it as AccessCommand.List:
            status = await it.perform(in: context, services: AccessServices(launcher: launcher))
        case let it as AccessCommand.Answer:
            status = await it.perform(in: context, services: AccessServices(launcher: launcher))
        case let it as McpCommand.List:
            status = await it.perform(in: context, services: McpServices(launcher: launcher))
        case let it as CredentialCommand.List:
            status = await it.perform(
                in: context,
                services: CredentialServices(
                    launcher: launcher,
                    readSecret: { _ throws(SecretInputError) in
                        throw SecretInputError(message: "no secret in this test.")
                    }))
        case let it as ImageGoldenCommand.List:
            status = await it.perform(in: context, services: images)
        default:
            Issue.record("the sample has no such command: \(arguments)")
            return
        }
        keep(name ?? arguments.joined(separator: " "), status)
    }

    /// Through the front door, for the parser's own errors and help.
    mutating func whole(_ arguments: [String]) async {
        keep(
            arguments.joined(separator: " "),
            await AviaryCLI.run(arguments: arguments, context: context))
    }

    /// Every sample, empty lists first.
    mutating func all() async throws {
        try await run(["ps"], name: "ps, empty")
        try await run(["activity"], name: "activity, empty")
        try await run(["network"], name: "network, empty")
        try await run(["review", "--list"], name: "review, empty")
        try await run(["access", "list"], name: "access, empty")
        try await run(["mcp", "list"], name: "mcp, empty")
        try await run(["credential", "list"], name: "credential, empty")
        try await run(["image", "golden", "list"], name: "golden, empty")
        fill()
        try await run(["ps"])
        try await run(["ps", "--json"])
        try await run(["activity"])
        try await run(["activity", "--json"])
        try await run(["access", "list"])
        try await run(["access", "answer", "a", "maybe"])
        try await run(["access", "answer", "nope", "deny"])
        try await run(["credential", "list"])
        try await run(["stop", "bad id"])
        try await run(["stop", "run_1"])
        try await run(["stop", "run_1"], reachable: false, name: "stop, no daemon")
        try await run(["ps"], reachable: false, name: "ps, no daemon")
        try await run(["attach", "bad id"])
        try await run(["review", "--list", "run_1"])
        try await run(["run", "-i", "--fs", "direct"])
        await whole(["nope"])
        await whole(["ps", "--nope"])
        await whole(["config", "path"])
        await whole(["config", "keys"])
        await whole(["completion", "zsh"])
    }

    private func fill() {
        world.daemon.state.withLock {
            $0.runs = [
                RunSummary(
                    id: "run_1", projectId: "shop", agentId: "claude-code", state: .running,
                    cwd: "/Users/robin/code/shop", profile: "balanced", title: "Release notes"),
                RunSummary(
                    id: "run_2", projectId: evil, agentId: "codex", state: .paused, cwd: evil,
                    profile: "strict", title: evil),
            ]
            $0.warnings = [evil]
            $0.progress = ["Starting the machine", evil]
        }
        world.daemon.allEventsFake.withLock {
            $0.items = [
                AllEventsItem(
                    event: Event(
                        runId: RunID(rawValue: "run_01ARZ3NDEKTSV4RRFFQ69G5FAV")!, id: 1,
                        ts: 1_779_999_000 * 1_000_000, kind: .tool, source: .hostGateway,
                        trust: .host, summary: evil, status: .ok),
                    agentId: "codex", projectId: evil, title: evil)
            ]
            $0.totals = [AgentTotals(agentId: "codex", runs: 1, requests: 2)]
        }
        world.daemon.access.withLock {
            $0.open = [
                AccessRequest(
                    id: "req_1", runId: "run_1", kind: .host, target: "example.com", port: 443,
                    reason: evil, source: .agent, raisedAt: 1)
            ]
        }
        world.daemon.credentials.withLock {
            $0.slots = [
                CredentialSummary(
                    slot: "github", label: evil, kind: .header, header: "authorization",
                    formatPrefix: "Bearer ", hosts: ["api.github.com"],
                    placeholderPrefix: "avx_ph_", hasSecret: false, createdAt: 2_000_000)
            ]
        }
    }
}

/// `--plain`, `NO_COLOR`, `TERM=dumb` and a pipe give no escape byte, whatever the command.
@Suite(.serialized) struct PlainOutputTests {
    @Test(arguments: PlainWay.allCases)
    func noCommandWritesAnEscapeByte(way: PlainWay) async throws {
        var sample = try OutputSample(environment: way.environment, style: way.style)
        try await sample.all()
        #expect(!sample.text.utf8.contains(0x1B))
        #expect(sample.text.contains("running"))
        // `AVIARY_CLI_DUMP` names a folder: the texts are kept there, to compare two builds.
        if let folder = ProcessInfo.processInfo.environment["AVIARY_CLI_DUMP"] {
            try sample.text.write(
                toFile: "\(folder)/plain-\(way.rawValue).txt", atomically: false, encoding: .utf8)
        }
    }

    @Test func theHomeAndTheMenuArePlainWithoutStyle() {
        let data = HomeData(runs: [
            RunSummary(
                id: "r1", projectId: "p", agentId: "codex", state: .running, cwd: evil,
                profile: "balanced", title: evil)
        ])
        let lines =
            HomeView.lines(data, selected: 0, styled: false, width: 40, height: 12)
            + ChoiceMenu.lines(titles: ["One", evil], selected: 1, colour: false)
        #expect(!lines.joined().utf8.contains(0x1B))
    }
}
