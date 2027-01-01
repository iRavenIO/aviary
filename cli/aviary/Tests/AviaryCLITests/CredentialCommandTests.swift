import AviaryKit
import Darwin
import Foundation
import Synchronization
import Testing

@testable import aviary

extension RunWorld {
    /// Parses `aviary credential <arguments>` and runs it with a fake secret source: `input`
    /// is what the secret reader returns, or its error.
    func credential(
        _ arguments: [String], input: Result<Data, SecretInputError> = .success(Data()),
        reachable: Bool = true
    ) async throws -> Int32 {
        let command = try AviaryCommand.parseAsRoot(["credential"] + arguments)
        let services = CredentialServices(
            launcher: launcher(reachable: reachable),
            readSecret: { _ throws(SecretInputError) in try input.get() })
        switch command {
        case let set as CredentialCommand.Set:
            return await set.perform(in: context, services: services)
        case let list as CredentialCommand.List:
            return await list.perform(in: context, services: services)
        case let remove as CredentialCommand.Remove:
            return await remove.perform(in: context, services: services)
        default:
            Issue.record("not a credential command")
            return -1
        }
    }
}

@Suite struct CredentialCommandTests {
    static let secret = Data("sk-test-0123456789-SECRET".utf8)
    static let setArguments = [
        "set", "anthropic", "--header", "x-api-key", "--host", "api.anthropic.com",
    ]

    private func noSecretShown(_ world: RunWorld, _ secret: Data = secret) {
        let text = Data((world.stdout + world.stderr).utf8)
        #expect(text.range(of: secret) == nil)
    }

    // MARK: set

    @Test func setSendsTheExactBytesAndTheRequestFields() async throws {
        let world = try RunWorld()
        let status = try await world.credential(
            Self.setArguments + ["--label", "Anthropic", "--host", "x.example.com"],
            input: .success(Self.secret))
        #expect(status == 0)
        let sets = world.daemon.credentials.withLock { $0.sets }
        #expect(sets.count == 1)
        #expect(sets[0].secret == Self.secret)
        #expect(sets[0].request.slot == "anthropic")
        #expect(sets[0].request.label == "Anthropic")
        #expect(sets[0].request.kind == .header)
        #expect(sets[0].request.header == "x-api-key")
        #expect(sets[0].request.hosts == ["api.anthropic.com", "x.example.com"])
        #expect(world.stdout.contains("Stored credential anthropic"))
        noSecretShown(world)
    }

    @Test func aKeyOfThePersonHasAVariableAndProjects() async throws {
        let world = try RunWorld()
        let status = try await world.credential(
            [
                "set", "github", "--variable", "GITHUB_TOKEN", "--host",
                "github.com", "--project", "pet-shop-0346a5",
            ], input: .success(Self.secret))
        #expect(status == 0)
        let request = try #require(world.daemon.credentials.withLock { $0.sets.first?.request })
        #expect(request.variable == "GITHUB_TOKEN" && request.projects == ["pet-shop-0346a5"])
        #expect(request.header == "authorization" && request.format == "Bearer {secret}")
        noSecretShown(world)

        let refused = try await world.credential(
            Self.setArguments + ["--project", "pet-shop-0346a5"], input: .success(Self.secret))
        #expect(refused != 0)
        #expect(world.daemon.credentials.withLock { $0.sets.count } == 1)
    }

    @Test func theLabelDefaultsToTheSlot() async throws {
        let world = try RunWorld()
        _ = try await world.credential(Self.setArguments, input: .success(Self.secret))
        #expect(world.daemon.credentials.withLock { $0.sets[0].request.label } == "anthropic")
    }

    @Test func aBasicCredentialTakesNoHeader() async throws {
        let world = try RunWorld()
        let status = try await world.credential(
            ["set", "reg", "--kind", "basic", "--host", "r.example.com"],
            input: .success(Self.secret))
        #expect(status == 0)
        #expect(world.daemon.credentials.withLock { $0.sets[0].request.kind } == .basic)
        let refused = try await world.credential(
            ["set", "reg", "--kind", "basic", "--header", "x", "--host", "r.example.com"],
            input: .success(Self.secret))
        #expect(refused == 64)
    }

    @Test func aHeaderCredentialNeedsAHeaderAndAHost() async throws {
        let world = try RunWorld()
        let noHeader = try await world.credential(
            ["set", "a", "--host", "h.example.com"], input: .success(Self.secret))
        let noHost = try await world.credential(
            ["set", "a", "--header", "x"], input: .success(Self.secret))
        #expect(noHeader == 64)
        #expect(noHost == 64)
        #expect(world.daemon.credentials.withLock { $0.sets.isEmpty })
    }

    @Test func anEmptySecretIsRefusedAndNothingIsSent() async throws {
        let world = try RunWorld()
        let status = try await world.credential(Self.setArguments, input: .success(Data()))
        #expect(status == 64)
        #expect(world.stderr.contains("empty"))
        #expect(world.daemon.credentials.withLock { $0.sets.isEmpty })
        #expect(world.connections.withLock { $0 } == 0)
    }

    @Test func aReaderErrorIsShownAndNothingIsSent() async throws {
        let world = try RunWorld()
        let status = try await world.credential(
            Self.setArguments,
            input: .failure(SecretInputError(message: "the secret could not be read.")))
        #expect(status == 64)
        #expect(world.stderr.contains("could not be read"))
        #expect(world.daemon.credentials.withLock { $0.sets.isEmpty })
    }

    @Test(arguments: ["--secret", "--value", "--token", "--file"])
    func aSecretOptionIsRefusedWithItsReason(option: String) async throws {
        for form in [[option, "sk-leaked-VALUE"], ["\(option)=sk-leaked-VALUE"]] {
            let world = try RunWorld()
            let status = try await world.credential(
                ["set", "anthropic", "--header", "x", "--host", "h.example.com"] + form,
                input: .success(Self.secret))
            #expect(status == 64)
            #expect(world.stderr.contains("\(option) is not accepted"))
            #expect(world.stderr.contains("standard input"))
            #expect(!world.stderr.contains("sk-leaked-VALUE"))
            #expect(world.daemon.credentials.withLock { $0.sets.isEmpty })
            #expect(world.connections.withLock { $0 } == 0)
        }
    }

    @Test func aForbiddenOptionBeforeTheSlotIsRefusedToo() async throws {
        let world = try RunWorld()
        let status = await AviaryCLI.run(
            arguments: ["credential", "set", "--secret", "sk-leaked-VALUE", "anthropic"],
            context: world.context)
        #expect(status == 64)
        #expect(world.stderr.contains("--secret is not accepted"))
        #expect(!world.stderr.contains("sk-leaked-VALUE"))
    }

    @Test func aStrayWordIsRefusedWithoutBeingShown() async throws {
        let world = try RunWorld()
        let status = try await world.credential(
            Self.setArguments + ["sk-leaked-VALUE"], input: .success(Self.secret))
        #expect(status == 64)
        #expect(!world.stderr.contains("sk-leaked-VALUE"))
        #expect(world.daemon.credentials.withLock { $0.sets.isEmpty })
    }

    @Test func aDaemonErrorPassesThroughWithoutTheSecret() async throws {
        let world = try RunWorld()
        world.daemon.credentials.withLock {
            $0.error = AviaryError(.invalidState, message: "The host is not valid.")
        }
        let status = try await world.credential(Self.setArguments, input: .success(Self.secret))
        #expect(status == 70)
        #expect(world.stderr.contains("The host is not valid."))
        noSecretShown(world)
    }

    @Test func noDaemonIsExit75WithoutTheSecret() async throws {
        let world = try RunWorld()
        let status = try await world.credential(
            Self.setArguments, input: .success(Self.secret), reachable: false)
        #expect(status == 75)
        noSecretShown(world)
    }

    // MARK: Reading the secret

    private func line(_ text: String) -> Data? {
        let pair = Pair.pipePair()
        defer { close(pair.a) }
        _ = Data(text.utf8).withUnsafeBytes { write(pair.b, $0.baseAddress, $0.count) }
        close(pair.b)
        return try? SecretInput.readLine(from: pair.a)
    }

    @Test func theTrailingNewlineIsRemovedAndNothingElse() {
        #expect(line("abc\n") == Data("abc".utf8))
        #expect(line("abc") == Data("abc".utf8))
        #expect(line("abc\r\n") == Data("abc".utf8))
        #expect(line("abc\n\n") == Data("abc".utf8))
        #expect(line("abc\nsecond line\n") == Data("abc".utf8))
        #expect(line(" a b \n") == Data(" a b ".utf8))
        #expect(line("\n") == Data())
        #expect(line("") == Data())
    }

    @Test func aTooLongLineIsRefusedWithoutItsText() {
        let pair = Pair.pipePair()
        let long = [UInt8](repeating: 0x41, count: SecretInput.maximumBytes + 1)
        DispatchQueue.global().async {
            _ = long.withUnsafeBytes { write(pair.b, $0.baseAddress, $0.count) }
            close(pair.b)
        }
        defer { close(pair.a) }
        #expect(throws: SecretInputError.self) { try SecretInput.readLine(from: pair.a) }
    }

    @Test func thePromptTurnsEchoOffAndRestoresIt() async throws {
        let terminal = Pair.pty()
        defer {
            close(terminal.a)
            close(terminal.b)
        }
        var before = termios()
        tcgetattr(terminal.b, &before)
        #expect(before.c_lflag & tcflag_t(ECHO) != 0)
        let slave = terminal.b
        let master = terminal.a
        let expire: @Sendable () -> Void = { hangUp(master) }
        try await withLimit(expire) {
            // The prompt blocks in `read`: on a thread of its own, not on one of the pool.
            async let typed = onOwnThread {
                Result { try SecretInput.prompt(slot: "demo", from: slave) }
            }
            // Wait until the prompt has turned echo off, then type the line.
            var sawEchoOff = false
            for _ in 0..<500 {
                var now = termios()
                tcgetattr(slave, &now)
                if now.c_lflag & tcflag_t(ECHO) == 0 {
                    sawEchoOff = true
                    break
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(sawEchoOff)
            _ = "typed-secret\n".withCString { write(master, $0, strlen($0)) }
            let got = try await typed.get()
            #expect(got == Data("typed-secret".utf8))
        }
        var after = termios()
        tcgetattr(slave, &after)
        #expect(after.c_lflag & tcflag_t(ECHO) != 0)
    }

    @Test func thePromptRestoresEchoWhenTheReadFails() async throws {
        let terminal = Pair.pty()
        defer {
            close(terminal.a)
            close(terminal.b)
        }
        let slave = terminal.b
        let master = terminal.a
        let expire: @Sendable () -> Void = { hangUp(master) }
        try await withLimit(expire) {
            async let done: Void = onOwnThread {
                _ = try? SecretInput.prompt(slot: "demo", from: slave)
            }
            for _ in 0..<500 {
                var now = termios()
                tcgetattr(slave, &now)
                if now.c_lflag & tcflag_t(ECHO) == 0 { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            hangUp(master)  // the other end goes away: end of input
            await done
        }
        var after = termios()
        tcgetattr(slave, &after)
        #expect(after.c_lflag & tcflag_t(ECHO) != 0)
    }

    // MARK: list

    private func seed(_ world: RunWorld) {
        world.daemon.credentials.withLock {
            $0.slots = [
                CredentialSummary(
                    slot: "anthropic", label: "Anthropic key", kind: .header, header: "x-api-key",
                    formatPrefix: "", hosts: ["api.anthropic.com"], placeholderPrefix: "avx_ph_",
                    hasSecret: true, createdAt: 1_000_000),
                CredentialSummary(
                    slot: "github", label: "GitHub", kind: .header, header: "authorization",
                    formatPrefix: "Bearer ", hosts: ["api.github.com", "github.com"],
                    placeholderPrefix: "avx_ph_", hasSecret: false, createdAt: 2_000_000),
            ]
        }
    }

    @Test func listShowsSlotsInText() async throws {
        let world = try RunWorld()
        seed(world)
        let status = try await world.credential(["list"])
        #expect(status == 0)
        let out = world.stdout
        #expect(out.contains("Slot"))
        #expect(out.contains("anthropic"))
        #expect(out.contains("api.github.com,github.com"))
        #expect(out.contains("\"Bearer \""))
        #expect(out.contains("stored"))
        #expect(out.contains("missing"))
    }

    @Test func listShowsSlotsAsJSON() async throws {
        let world = try RunWorld()
        seed(world)
        let status = try await world.credential(["list", "--json"])
        #expect(status == 0)
        let slots = try JSONDecoder().decode(
            [CredentialSummary].self, from: Data(world.stdout.utf8))
        #expect(slots.map(\.slot) == ["anthropic", "github"])
        #expect(slots[1].hasSecret == false)
    }

    @Test func listOfNothingSaysSo() async throws {
        let world = try RunWorld()
        #expect(try await world.credential(["list"]) == 0)
        #expect(world.stdout.contains("No credentials"))
    }

    @Test func listNeverHoldsASecretAfterASet() async throws {
        let world = try RunWorld()
        _ = try await world.credential(Self.setArguments, input: .success(Self.secret))
        _ = try await world.credential(["list"])
        _ = try await world.credential(["list", "--json"])
        noSecretShown(world)
    }

    // MARK: remove

    @Test func removeSaysWhatWasRemoved() async throws {
        let world = try RunWorld()
        seed(world)
        let status = try await world.credential(["remove", "github", "--yes"])
        #expect(status == 0)
        #expect(world.stdout.contains("Removed credential github"))
        #expect(world.daemon.credentials.withLock { $0.slots.map(\.slot) } == ["anthropic"])
    }

    @Test func removeOfAMissingSlotIsTheNotFoundStatus() async throws {
        let world = try RunWorld()
        let status = try await world.credential(["remove", "nope", "--yes"])
        #expect(status == 64)
        #expect(world.stderr.contains("no credential slot"))
        #expect(world.stdout.isEmpty)
    }

    @Test func aDaemonErrorOnListPassesThrough() async throws {
        let world = try RunWorld()
        world.daemon.credentials.withLock {
            $0.error = AviaryError(.internal, message: "The Keychain is locked.")
        }
        #expect(try await world.credential(["list"]) == 70)
        #expect(world.stderr.contains("The Keychain is locked."))
    }

    @Test func helpNamesTheThreeCommandsWithoutADash() throws {
        let help = AviaryCommand.helpMessage(for: CredentialCommand.self)
        for word in ["set", "list", "remove"] { #expect(help.contains(word)) }
        #expect(!help.contains("\u{2014}"))
        #expect(AviaryCommand.helpMessage().contains("credential"))
    }
}
