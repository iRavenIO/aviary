import AviaryKit
import Foundation
import Synchronization
import Testing

@testable import aviary

/// A keyboard with scripted keys. It records what was drawn and whether the terminal was put
/// back after every `enter`.
final class ScriptedKeys: KeyTerminal, @unchecked Sendable {
    private let lock = NSLock()
    private var bytes: [UInt8]
    private let throwAtEnd: Bool
    private(set) var entered = 0
    private(set) var restored = 0
    private(set) var drawn = ""
    /// How often the alternate screen was entered and left.
    private(set) var fullScreens = 0
    private(set) var fullScreensLeft = 0
    private var inFullScreen = false

    struct Broken: Error {}

    init(_ bytes: [UInt8], throwAtEnd: Bool = false) {
        self.bytes = bytes
        self.throwAtEnd = throwAtEnd
    }

    static let enter: [UInt8] = [0x0D]
    static let down: [UInt8] = [0x1B, 0x5B, 0x42]
    static let up: [UInt8] = [0x1B, 0x5B, 0x41]
    static let escape: [UInt8] = [0x1B]
    static let controlC: [UInt8] = [0x03]

    func enter(fullScreen: Bool) -> Bool {
        lock.withLock {
            entered += 1
            if fullScreen {
                fullScreens += 1
                inFullScreen = true
                drawn += AlternateScreen.enter
            }
            drawn += "\u{1B}[?25l"
        }
        return true
    }

    func readByte(timeoutTenths: UInt8?) throws -> UInt8? {
        try lock.withLock {
            if bytes.isEmpty {
                if throwAtEnd { throw Broken() }
                return nil
            }
            return bytes.removeFirst()
        }
    }

    func write(_ text: String) { lock.withLock { drawn += text } }

    func restore() {
        lock.withLock {
            restored += 1
            if inFullScreen {
                fullScreensLeft += 1
                inFullScreen = false
                drawn += AlternateScreen.leave
            }
            drawn += "\u{1B}[?25h"
        }
    }

    /// Raw mode is off and the cursor is shown.
    var isRestored: Bool {
        lock.withLock {
            entered == restored && fullScreens == fullScreensLeft && !inFullScreen
                && drawn.hasSuffix("\u{1B}[?25h")
        }
    }
}

/// Counts how often a keyboard was asked for.
final class Asked: Sendable {
    let count = Mutex(0)
}

/// A clock that moves 400 ms each time it is read, so an action that reads it twice has taken
/// longer than 300 ms. No wall clock.
final class SteppingClock: @unchecked Sendable {
    private let lock = NSLock()
    private var now: UInt64 = 0
    var clock: TerminalClock {
        TerminalClock { [self] in
            lock.withLock {
                now += 400_000_000
                return now
            }
        }
    }
}

extension RunWorld {
    /// The context of a person at a styled terminal with `keys`.
    func formContext(_ keys: ScriptedKeys, slow: Bool = false) -> CLIContext {
        var context = self.context
        context.style = TerminalStyle(styled: true, width: 80)
        context.interactive = true
        context.keys = { keys }
        if slow { context.clock = SteppingClock().clock }
        return context
    }

    /// A piped context whose keyboard records that it was asked for.
    func pipedContext(asked: Asked, slow: Bool = false) -> CLIContext {
        var context = self.context
        context.keys = {
            asked.count.withLock { $0 += 1 }
            return ScriptedKeys([])
        }
        if slow { context.clock = SteppingClock().clock }
        return context
    }

    func remove(_ arguments: [String], context: CLIContext) async throws -> Int32 {
        let command = try #require(
            try AviaryCommand.parseAsRoot(["credential", "remove"] + arguments)
                as? CredentialCommand.Remove)
        let services = CredentialServices(
            launcher: launcher(), readSecret: { _ throws(SecretInputError) in Data() })
        return await command.perform(in: context, services: services)
    }

    func seedSlot() {
        daemon.credentials.withLock {
            $0.slots = [
                CredentialSummary(
                    slot: "github", label: "GitHub", kind: .header, header: "authorization",
                    formatPrefix: "Bearer ", hosts: ["github.com"], placeholderPrefix: "avx_ph_",
                    hasSecret: true, createdAt: 1)
            ]
        }
    }

    func signInWithForm(
        _ arguments: [String], context: CLIContext, secret: Data
    ) async throws -> Int32 {
        let command = try #require(
            try AviaryCommand.parseAsRoot(["sign-in"] + arguments) as? SignInCommand)
        let services = SignInServices(
            credential: CredentialServices(
                launcher: launcher(), readSecret: { _ throws(SecretInputError) in secret }),
            atTerminal: { context.interactive },
            capture: { _, _ in .exited(0) },
            choose: { Forms.choose(SignInCommand.wayQuestion, titles: $0, context: context) })
        return await command.perform(in: context, services: services)
    }

    func settingsSet(_ arguments: [String], context: CLIContext) async throws -> Int32 {
        let command = try #require(
            try AviaryCommand.parseAsRoot(["settings", "set"] + arguments)
                as? SettingsCommand.Set)
        return await command.perform(in: context, services: services())
    }
}

private let esc = "\u{1B}"

@Suite(.serialized) struct FormsTests {
    static let secret = Data("sk-ant-FORM-SECRET-42".utf8)
    static let paste = SignInWay(
        credential: "anthropic", id: "api-key", title: "API key", setup: .paste,
        slot: "anthropic-api-key", header: "x-api-key", format: "{secret}",
        hosts: ["api.anthropic.com"], state: .empty)
    static let hostile = SignInWay(
        credential: "anthropic", id: "third",
        title: "Evil\u{1B}]52;c;AAAA\u{07}\nAviary \u{25B8} ok",
        setup: .paste, slot: "anthropic-third", header: "x-api-key", format: "{secret}",
        hosts: ["h.example"], state: .empty)

    // MARK: the menu itself

    @Test func aReadErrorLeavesAndRestoresTheTerminal() {
        let keys = ScriptedKeys(ScriptedKeys.down, throwAtEnd: true)
        let result = ChoiceMenu.run(titles: ["a", "b"], style: .plain, terminal: keys)
        #expect(result == .left)
        #expect(keys.isRestored && keys.entered == 1)
    }

    @Test func colourFollowsTheTerminalStyleRule() {
        #expect(!ChoiceMenu.colourAllowed(["TERM": "xterm", "AVIARY_PLAIN": "1"]))
        #expect(ChoiceMenu.colourAllowed(["TERM": "xterm", "AVIARY_PLAIN": "0"]))
    }

    // MARK: sign-in

    @Test func theWayIsChosenByArrowKeysAndTheSecretIsNeverShown() async throws {
        // One agent in the folder, so no agent question comes before the ways.
        let root = try AgentFormTests().folder(["claude-code"])
        defer { try? FileManager.default.removeItem(atPath: root) }
        let world = try RunWorld()
        world.agentsFolder = root
        world.setWays([Self.paste, Self.hostile])
        let keys = ScriptedKeys(ScriptedKeys.down + ScriptedKeys.enter)
        let context = world.formContext(keys, slow: true)
        #expect(try await world.signInWithForm([], context: context, secret: Self.secret) == 0)
        let sets = world.daemon.credentials.withLock { $0.sets }
        #expect(sets.map(\.request.slot) == ["anthropic-third"])
        #expect(keys.isRestored)
        // The hostile title is drawn harmless: no OSC, no line break of its own.
        #expect(!keys.drawn.contains("\u{1B}]52"))
        #expect(!keys.drawn.contains("\nAviary"))
        #expect(!keys.drawn.contains("\u{07}"))
        for text in [keys.drawn, world.stdout, world.stderr] {
            #expect(Data(text.utf8).range(of: Self.secret) == nil)
        }
        // Loading line after 300 ms, then one result line.
        #expect(world.stderr.contains("Storing the secret in the Keychain"))
        #expect(world.stdout.components(separatedBy: "Stored credential").count == 2)
        #expect(world.stdout.contains("✓"))
    }

    @Test(arguments: [ScriptedKeys.escape, ScriptedKeys.controlC])
    func escOrControlCInTheWayFormStoresNothing(key: [UInt8]) async throws {
        let world = try RunWorld()
        world.setWays([Self.paste, Self.hostile])
        let keys = ScriptedKeys(ScriptedKeys.down + key)
        let status = try await world.signInWithForm(
            [], context: world.formContext(keys), secret: Self.secret)
        #expect(status == 64)
        #expect(world.daemon.credentials.withLock { $0.sets }.isEmpty)
        #expect(keys.isRestored)
    }

    @Test func theAgentIsChosenByArrowKeysWhenThereAreSeveral() async throws {
        let root = try AgentFormTests().folder(["claude-code", "second-agent"])
        defer { try? FileManager.default.removeItem(atPath: root) }
        let world = try RunWorld()
        world.agentsFolder = root
        world.setWays([Self.paste])
        // Agent form: down to second-agent, Enter; way form: Enter.
        let keys = ScriptedKeys(ScriptedKeys.down + ScriptedKeys.enter + ScriptedKeys.enter)
        #expect(
            try await world.signInWithForm(
                [], context: world.formContext(keys), secret: Self.secret) == 0)
        let asked = world.daemon.eventsFake.withLock { $0.signInWaysAsked }
        #expect(asked.first?.agentId == "second-agent")
        #expect(keys.entered == 2 && keys.isRestored)
    }

    @Test func escInTheAgentFormLeavesWithNoCallToTheDaemon() async throws {
        let root = try AgentFormTests().folder(["claude-code", "second-agent"])
        defer { try? FileManager.default.removeItem(atPath: root) }
        let world = try RunWorld()
        world.agentsFolder = root
        let keys = ScriptedKeys(ScriptedKeys.escape)
        let status = try await world.signInWithForm(
            [], context: world.formContext(keys), secret: Self.secret)
        #expect(status == 64)
        #expect(world.connections.withLock { $0 } == 0)
        #expect(keys.isRestored)
    }

    // MARK: confirm of a delete

    @Test func enterAloneOnTheConfirmDeletesNothing() async throws {
        let world = try RunWorld()
        world.seedSlot()
        let keys = ScriptedKeys(ScriptedKeys.enter)
        #expect(try await world.remove(["github"], context: world.formContext(keys)) == 64)
        #expect(world.daemon.credentials.withLock { $0.removed }.isEmpty)
        #expect(world.connections.withLock { $0 } == 0)
        #expect(keys.isRestored)
        #expect(keys.drawn.contains("> Keep the credential"))
    }

    @Test(arguments: [ScriptedKeys.escape, ScriptedKeys.controlC])
    func escOrControlCOnTheConfirmDeletesNothing(key: [UInt8]) async throws {
        let world = try RunWorld()
        world.seedSlot()
        let keys = ScriptedKeys(ScriptedKeys.down + key)
        #expect(try await world.remove(["github"], context: world.formContext(keys)) == 64)
        #expect(world.connections.withLock { $0 } == 0)
        #expect(keys.isRestored)
    }

    @Test func yesByArrowKeysDeletes() async throws {
        let world = try RunWorld()
        world.seedSlot()
        let keys = ScriptedKeys(ScriptedKeys.down + ScriptedKeys.enter)
        #expect(try await world.remove(["github"], context: world.formContext(keys)) == 0)
        #expect(world.daemon.credentials.withLock { $0.removed } == ["github"])
        #expect(keys.isRestored)
    }

    @Test func pipedRemoveNeverOpensAFormAndRefusesWithoutYes() async throws {
        let world = try RunWorld()
        world.seedSlot()
        let asked = Asked()
        #expect(try await world.remove(["github"], context: world.pipedContext(asked: asked)) == 64)
        #expect(asked.count.withLock { $0 } == 0)
        #expect(world.stderr.contains("--yes"))
        #expect(world.connections.withLock { $0 } == 0)
        #expect(world.daemon.credentials.withLock { $0.removed }.isEmpty)
    }

    @Test func plainFlagAtATerminalOpensNoFormAndWritesNoEscape() async throws {
        let world = try RunWorld()
        let asked = Asked()
        var context = world.formContext(ScriptedKeys([]))
        context.keys = {
            asked.count.withLock { $0 += 1 }
            return ScriptedKeys(ScriptedKeys.enter)
        }
        // Refused before any connection, so the live services never reach a daemon.
        let status = await AviaryCLI.run(
            arguments: ["credential", "remove", "github", "--plain"], context: context)
        #expect(status == 64)
        #expect(asked.count.withLock { $0 } == 0)
        #expect(!(world.stdout + world.stderr).contains(esc))
    }

    // MARK: settings value

    private func seedEffort(_ world: RunWorld, choices: [String]) {
        world.daemon.settings.withLock {
            $0.rows["r1"] = [
                RunSettingRow(
                    key: "run.agent.effort", value: "low", level: .default, savable: true,
                    limits: RunSettingLimits(choices: choices))
            ]
        }
    }

    @Test func aSettingWithAFixedListIsChosenByArrowKeys() async throws {
        let world = try RunWorld()
        let hostile = "x\u{1B}[31m\nAviary \u{25B8} evil"
        seedEffort(world, choices: ["low", "medium", hostile])
        let keys = ScriptedKeys(ScriptedKeys.down + ScriptedKeys.enter)
        let status = try await world.settingsSet(
            ["r1", "agent.effort"], context: world.formContext(keys))
        #expect(status == 0)
        #expect(world.daemon.settings.withLock { $0.saved }.map(\.value) == ["medium"])
        #expect(!keys.drawn.contains("\u{1B}[31m"))
        #expect(!keys.drawn.contains("\nAviary"))
        #expect(keys.isRestored)
    }

    @Test func escOnASettingSavesNothing() async throws {
        let world = try RunWorld()
        seedEffort(world, choices: ["low", "medium"])
        let keys = ScriptedKeys(ScriptedKeys.escape)
        let status = try await world.settingsSet(
            ["r1", "agent.effort"], context: world.formContext(keys))
        #expect(status == 64)
        #expect(world.daemon.settings.withLock { $0.saved }.isEmpty)
        #expect(keys.isRestored)
    }

    @Test func aPipedSettingWithoutAValueIsRefusedAndNeverWaits() async throws {
        let world = try RunWorld()
        seedEffort(world, choices: ["low", "medium"])
        let asked = Asked()
        let status = try await world.settingsSet(
            ["r1", "agent.effort"], context: world.pipedContext(asked: asked))
        #expect(status == 64)
        #expect(asked.count.withLock { $0 } == 0)
        #expect(world.stderr.contains("needs a value"))
        #expect(world.connections.withLock { $0 } == 0)
    }
}

@Suite(.serialized) struct LoadingTests {
    @Test func aSlowRemoveShowsTheLoadingLineAndOneResultLinePlain() async throws {
        let world = try RunWorld()
        world.seedSlot()
        let context = world.pipedContext(asked: Asked(), slow: true)
        #expect(try await world.remove(["github", "--yes"], context: context) == 0)
        #expect(world.stderr == "Removing the credential...\n")
        #expect(world.stdout == "ok: Removed credential github and its secret.\n")
        #expect(!(world.stdout + world.stderr).contains(esc))
        #expect(!(world.stdout + world.stderr).contains("\r"))
    }

    @Test func aQuickRemoveShowsOnlyTheResult() async throws {
        let world = try RunWorld()
        world.seedSlot()
        #expect(try await world.remove(["github", "--yes"], context: world.context) == 0)
        #expect(world.stderr.isEmpty)
        #expect(world.stdout == "ok: Removed credential github and its secret.\n")
    }

    @Test func aSlowStyledRemoveDrawsASpinnerAndClearsIt() async throws {
        let world = try RunWorld()
        world.seedSlot()
        var context = world.formContext(ScriptedKeys([]), slow: true)
        context.interactive = false
        #expect(try await world.remove(["github", "--yes"], context: context) == 0)
        #expect(world.stderr.contains("Removing the credential"))
        #expect(world.stderr.hasSuffix("\r\u{1B}[2K"))
        #expect(world.stdout.hasPrefix("\u{1B}[32m✓"))
        #expect(world.stdout.split(separator: "\n").count == 1)
    }

    @Test func noColourGivesNoEscapeByte() async throws {
        let world = try RunWorld()
        world.seedSlot()
        var context = world.context
        context.style = TerminalStyle.decide(
            environment: ["TERM": "xterm", "NO_COLOR": "1"], isTerminal: true, width: 80)
        context.clock = SteppingClock().clock
        #expect(try await world.remove(["github", "--yes"], context: context) == 0)
        #expect(!(world.stdout + world.stderr).contains(esc))
        #expect(world.stdout.hasPrefix("ok: "))
    }

    @Test func aSlowImageBuildShowsTheLoadingLineAndOneResultLine() async throws {
        let world = try RunWorld()
        let id = ImageFixtures.buildId
        world.daemon.state.withLock {
            $0.buildStart = BuildStartReply(
                build: ImageFixtures.build(id, state: .running), joined: false)
            $0.builds = [ImageFixtures.build(id, state: .succeeded)]
            $0.buildLogs[id] = Data("step 1\n".utf8)
            $0.endedBuilds = [id]
        }
        var context = world.context
        context.clock = SteppingClock().clock
        let command = try #require(
            try AviaryCommand.parseAsRoot(["image", "build"]) as? ImageBuildCommand)
        let status = await command.perform(
            in: context, services: world.imageServices(pollInterval: 0.01))
        #expect(status == 0)
        #expect(world.stdout == "step 1\n")
        let lines = world.stderr.split(separator: "\n")
        #expect(lines.first == "Building the image \(id)...")
        #expect(lines.filter { $0.hasPrefix("ok: ") || $0.hasPrefix("failed: ") }.count == 1)
        #expect(world.stderr.hasSuffix("ok: The build \(id) succeeded.\n"))
    }

    @Test func aFailedImageBuildEndsWithOneFailureLineAndKeeps69() async throws {
        let world = try RunWorld()
        let id = ImageFixtures.buildId
        world.daemon.state.withLock {
            $0.buildStart = BuildStartReply(
                build: ImageFixtures.build(id, state: .running), joined: false)
            $0.builds = [ImageFixtures.build(id, state: .failed, failedStep: "npm\u{1B}[2J")]
            $0.buildLogs[id] = Data()
            $0.endedBuilds = [id]
        }
        let command = try #require(
            try AviaryCommand.parseAsRoot(["image", "build"]) as? ImageBuildCommand)
        let status = await command.perform(
            in: world.context, services: world.imageServices(pollInterval: 0.01))
        #expect(status == 69)
        #expect(world.stderr.hasPrefix("failed: the build \(id) failed at step"))
        #expect(!world.stderr.contains(esc))
    }

    @Test func aDetachedRunStartEndsWithOneResultLine() async throws {
        let world = try RunWorld()
        var context = world.context
        context.clock = SteppingClock().clock
        let command = try #require(
            try AviaryCommand.parseAsRoot(["run", "--prompt", "hello"]) as? RunCommand)
        let status = await command.perform(in: context, services: world.services())
        #expect(status == 0)
        #expect(world.stdout.split(separator: "\n").count == 3)
        let results = world.stderr.split(separator: "\n").filter { $0.hasPrefix("ok: ") }
        #expect(results.count == 1)
        #expect(results.first?.hasSuffix(" started.") == true)
    }

    @Test func aStyledRunStartFollowsTheStepsOnOneLine() async throws {
        let world = try RunWorld()
        world.daemon.state.withLock { $0.progress = ["Booting\u{1B}[2J", "Ready"] }
        var context = world.formContext(ScriptedKeys([]), slow: true)
        context.interactive = false
        let command = try #require(
            try AviaryCommand.parseAsRoot(["run", "--prompt", "hello"]) as? RunCommand)
        #expect(await command.perform(in: context, services: world.services()) == 0)
        // Whether a step shows depends on when it arrives against the end of the start, so no
        // step text is expected here: only that nothing raw is drawn and one result line ends it.
        #expect(!world.stderr.contains("\u{1B}[2J"))
        #expect(world.stderr.components(separatedBy: "✓").count == 2)
    }
}
