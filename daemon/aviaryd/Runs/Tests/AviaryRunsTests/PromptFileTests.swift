import AviaryGateway
import AviaryImages
import AviaryKit
import Foundation
import Testing

@testable import AviaryRuns

/// A prompt over one argument becomes a file.
/// Gateways that hand the run a sign-in file, which the start does not know about.
struct SignInGateways: RunGateways {
    let start: RunSignInStart
    private let base = NoRunGateways()

    func prepare(
        _ plan: RunNetworkPlan, run: RunID, agentCredentials: [RunAgentCredential],
        signIn: String?, handlers: RunGatewayHandlers
    ) async throws(AviaryError) -> [String: String] { [:] }
    func caCertificate(run: RunID) throws(AviaryError) -> String? { nil }
    func signInStart(run: RunID) -> RunSignInStart { start }
    func stoppedMessage(run: RunID) -> String? { nil }
    func push(allowRule: GatewayRule, run: RunID) async throws(AviaryError) {
        try await base.push(allowRule: allowRule, run: run)
    }
    func release(run: RunID) async {}
}

@Suite struct PromptFileTests {
    static let args = ["--", "{prompt}"]

    @Test func aPromptOfExactlyOneArgumentGoesAsItIs() {
        let text = String(repeating: "a", count: 1024)
        let split = PromptSplit.make(text, task: "r1", run: "r1")
        #expect(split.argument == text)
        #expect(split.file == nil)
    }

    @Test func oneByteMoreMakesTheFileAndAShortArgument() {
        let text = String(repeating: "a", count: 1025)
        let split = PromptSplit.make(text, task: "r1", run: "r1")
        #expect(split.file == Array(text.utf8))
        #expect(split.argument.utf8.count <= 1024)
        #expect(split.argument.hasPrefix(String(repeating: "a", count: 600) + "\n\n["))
        #expect(
            split.argument.hasSuffix(
                "[The full task text is in ~/.aviary/task/r1/prompt.md: 1025 bytes, 1 lines. "
                    + "Read it before you start.]"))
        #expect(split.homeFile?.path == ".aviary/task/r1/prompt.md")
        #expect(split.homeFile?.mode == "0600")
    }

    @Test func theArgumentFitsForAnyPrompt() {
        let samples = [
            String(repeating: "é", count: 40_000), String(repeating: "日", count: 20_000),
            String(repeating: "\n", count: 5000), String(repeating: "x\n", count: 30_000),
            String(repeating: "😀", count: 16_000),
        ]
        for text in samples {
            let split = PromptSplit.make(text, task: "r1", run: "r1")
            #expect(split.argument.utf8.count <= GuestLimits.argumentBytes)
            #expect(GuestLimits.acceptsArgument(split.argument))
            #expect(split.file == Array(text.utf8))
        }
    }

    @Test func aLaterRunOfAConversationKeepsTheFirstPromptFile() {
        let text = String(repeating: "a", count: 2000)
        let later = PromptSplit.make(text, task: "r1", run: "r2")
        #expect(later.homeFile?.path == ".aviary/task/r1/prompt-r2.md")
        #expect(later.argument.contains("~/.aviary/task/r1/prompt-r2.md:"))
    }

    @Test func theHeadIsCutOnACharacterBoundary() {
        let text = String(repeating: "日", count: 400)  // 3 bytes each
        let head = PromptSplit.headText(text, bytes: 600)
        #expect(head == String(repeating: "日", count: 200))
        #expect(PromptSplit.headText("😀😀", bytes: 7) == "😀")
    }

    @Test func linesAreCounted() {
        let text = String(repeating: "line\n", count: 300)
        let argument = PromptSplit.make(text, task: "r1", run: "r1").argument
        #expect(argument.hasSuffix("1500 bytes, 300 lines. Read it before you start.]"))
    }

    @Test func controlCharactersAreRefusedWhateverTheLength() {
        #expect(PromptSplit.acceptsCharacters("a\tb\nc\r"))
        #expect(!PromptSplit.acceptsCharacters("a\u{1B}b"))
        #expect(!PromptSplit.acceptsCharacters("a\u{7F}"))
    }

    private static func file(_ path: String, _ size: Int) -> RunHomeFile {
        RunHomeFile(path: path, mode: "0600", data: [UInt8](repeating: 0, count: size))
    }

    @Test func theFileMustFitBesideTheOtherHomeFilesAndTheGuestsReserve() {
        let free = GuestLimits.homeFilesBytes - McpConfig.guestReserveBytes
        let other = Self.file("a", 1000)
        #expect(PromptSplit.refusal(file: nil, others: [other]) == nil)
        // Exactly fits.
        let exact = Self.file(PromptSplit.path(task: "r1", run: "r1"), free - 1000)
        #expect(PromptSplit.refusal(file: exact, others: [other]) == nil)
        // One byte more.
        let message = PromptSplit.refusal(
            file: Self.file(PromptSplit.path(task: "r1", run: "r1"), free - 999), others: [other])
        #expect(message?.contains("\(free - 999) bytes") == true)
        #expect(message?.contains("\(free - 1000) bytes are left") == true)
    }

    @Test func oneEntryStaysFreeForTheGuest() {
        let file = Self.file(PromptSplit.path(task: "r1", run: "r1"), 10)
        let fits = (0..<(GuestLimits.homeFiles - 2)).map { Self.file("f\($0)", 1) }
        #expect(PromptSplit.refusal(file: file, others: fits) == nil)
        #expect(PromptSplit.refusal(file: file, others: fits + [Self.file("x", 1)]) != nil)
    }

    /// Negative first: without a prompt too, a run that passes the count or the size is
    /// refused, and the text names the files.
    @Test func filesPastTheGuestsLimitsAreRefusedWithTheirNames() {
        let free = GuestLimits.homeFilesBytes - McpConfig.guestReserveBytes
        let message = HomeFileRoom.refusal([Self.file("big", free), Self.file("small", 1)])
        #expect(message?.contains("~/big (\(free) bytes), ~/small (1 bytes)") == true)
        #expect(HomeFileRoom.refusal([Self.file("big", free)]) == nil)
        let many = (0..<GuestLimits.homeFiles).map { Self.file("f\($0)", 1) }
        #expect(HomeFileRoom.refusal(many) != nil)
        #expect(HomeFileRoom.refusal(Array(many.dropLast())) == nil)
    }

    // MARK: Through the coordinator

    private func configure(_ w: World, prompt: String?) async throws -> ConfigureRun {
        var request = w.request(arguments: [])
        if let prompt { request.prompt = try RunPrompt.parse(prompt) }
        _ = try await w.coordinator.start(request) { _ in }
        let channels = try #require(w.vms.firstChannels)
        guard case .configureRun(let run)? = channels.sent.first else {
            Issue.record("expected configureRun")
            throw CancellationError()
        }
        return run
    }

    @Test func aLongPromptReachesTheGuestAsAFileAndAShortArgument() async throws {
        let w = World(promptArgs: Self.args)
        let text = "Task: " + String(repeating: "word ", count: 600)
        let run = try await configure(w, prompt: text)
        let file = try #require(run.homeFiles.first { $0.path.hasSuffix("/prompt.md") })
        #expect(file.path.hasPrefix(".aviary/task/"))
        #expect(file.data == Array(text.utf8))
        #expect(file.mode == "0600")
        #expect(run.argv.suffix(2).first == "--")
        let last = try #require(run.argv.last)
        #expect(last.utf8.count <= 1024)
        #expect(last.contains("~/" + file.path))
        w.agentExits()
    }

    @Test func aShortPromptMakesNoFile() async throws {
        let w = World(promptArgs: Self.args)
        let run = try await configure(w, prompt: "fix the bug")
        #expect(run.argv.suffix(2) == ["--", "fix the bug"])
        #expect(run.homeFiles.isEmpty)
        w.agentExits()
    }

    @Test func noPromptMakesNoFile() async throws {
        let w = World(promptArgs: Self.args)
        let run = try await configure(w, prompt: nil)
        #expect(run.homeFiles.isEmpty)
        w.agentExits()
    }

    /// A sign-in file that the start does not know yet: the launch refuses the prompt.
    @Test func aPromptThatDoesNotFitBesideASignInFileIsRefusedAtLaunch() async throws {
        let room = GuestLimits.homeFilesBytes - McpConfig.guestReserveBytes
        let w = World(
            gateways: SignInGateways(
                start: RunSignInStart(homeFiles: [Self.file(".signin", room - 3000)])),
            promptArgs: Self.args)
        var request = w.request(arguments: [])
        request.prompt = try RunPrompt.parse(String(repeating: "a", count: 5000))
        let launch = try? await w.coordinator.start(request) { _ in }
        #expect(launch == nil)
        #expect(w.vms.firstChannels?.sent.isEmpty ?? true)
    }

    @Test func aMemoryCopyThatGoesAsSystemFilesDoesNotRefuseThePrompt() {
        // The copy is not in `others` when it goes as system files: only home files count.
        let file = Self.file(PromptSplit.path(task: "r1", run: "r1"), 60_000)
        #expect(PromptSplit.refusal(file: file, others: [Self.file("m", 100)]) == nil)
    }

    @Test func anAgentWithoutPromptArgsRefusesALongPrompt() async throws {
        let w = World()
        var request = w.request(arguments: [])
        request.prompt = try RunPrompt.parse(String(repeating: "a", count: 5000))
        await #expect(throws: AviaryError.self) {
            _ = try await w.coordinator.start(request) { _ in }
        }
        #expect(w.vms.firstChannels == nil)
    }
}
