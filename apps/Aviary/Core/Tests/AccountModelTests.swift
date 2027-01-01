import AviaryKit
import Foundation
import Testing
import os

@testable import AviaryAppCore

private let keysAnswer = OSAllocatedUnfairLock<ConfigKeysReply?>(initialState: nil)

extension FakeClient: ConfigKeysClient {
    public func configKeys() async throws -> ConfigKeysReply {
        guard let answer = keysAnswer.withLock({ $0 }) else { throw AccountError("no answer") }
        return answer
    }
}

private final class FakeDaemon: ServerPolicyClient, @unchecked Sendable {
    private let lock = NSLock()
    var reply = ServerPolicyReply()
    var text = ""
    private(set) var saved: [String] = []
    private(set) var forgets = 0

    init(
        address: String? = "https://aviary.example", source: String = "person",
        clientID: String? = "cli_1"
    ) {
        reply.address = address
        reply.addressSource = source
        reply.clientId = clientID
    }
    var readFails = 0
    func serverPolicy() async throws -> ServerPolicyReply {
        if readFails > 0 {
            readFails -= 1
            throw AccountError("The service does not answer yet.")
        }
        return reply
    }
    func takeServerPolicy(_ request: TakeServerPolicyRequest) async throws -> ServerPolicyReply {
        reply
    }
    func reportFetchFailure(_ request: ReportFetchFailureRequest) async throws -> ServerPolicyReply
    { reply }
    func forgetServerPolicy() async throws -> ServerPolicyReply {
        lock.withLock { forgets += 1 }
        return reply
    }
    func readConfig(path: String) async throws -> AccountConfigFile {
        AccountConfigFile(path: path, exists: !text.isEmpty, text: text, hash: "h")
    }
    func saveConfig(path: String, text: String, baseHash: String) async throws {
        lock.withLock { saved.append(text) }
    }
}

private actor FakeSession: AccountSession {
    var name: String?
    var offered: [AccountMethod]
    var next: AccountStep = .signedIn(name: "Pat")
    var policy: AccountPolicyFetch = .handed
    var failure: String?
    private(set) var signOuts = 0

    init(name: String? = nil, offered: [AccountMethod] = [.password]) {
        self.name = name
        self.offered = offered
    }
    func set(next: AccountStep? = nil, policy: AccountPolicyFetch? = nil, failure: String? = nil) {
        if let next { self.next = next }
        if let policy { self.policy = policy }
        self.failure = failure
    }
    private func result() throws -> AccountStep {
        if let failure { throw AccountError(failure) }
        if case .signedIn(let signedIn) = next { name = signedIn }
        return next
    }
    private(set) var changes: [AccountServerInfo] = []
    func change(to server: AccountServerInfo) async {
        changes.append(server)
        signOuts += 1
    }
    var startFails = 0
    func failStarts(_ count: Int) { startFails = count }
    func start() async throws -> String? {
        if startFails > 0 {
            startFails -= 1
            throw AccountError("The Keychain did not answer.", startAgain: true)
        }
        return name
    }
    var registration = AccountRegistration.open
    func takeNewPeople(_ registration: AccountRegistration) { self.registration = registration }
    func offer() async throws -> AccountOffer {
        AccountOffer(methods: offered, registration: registration)
    }
    func person() async -> String? { name }
    func end() { name = nil }
    func signIn(email: String, password: String) async throws -> AccountStep { try result() }
    func secondFactor(_ code: String) async throws -> AccountStep { try result() }
    func signInThroughWeb() async throws -> AccountStep { try result() }
    func register(email: String, password: String) async throws -> AccountStep { try result() }
    func resendProof() async throws {}
    func checkProof() async throws -> AccountStep { try result() }
    func forgotPassword(email: String) async throws {}
    func signOut() async throws { signOuts += 1 }
    func deleteAccount(password: String?) async throws { _ = try result() }
    private(set) var fetches = 0
    private(set) var wakes = 0
    var asked: AccountPolicyAsked?
    func set(asked: AccountPolicyAsked?) { self.asked = asked }
    func fetchPolicy() async -> AccountPolicyFetch {
        fetches += 1
        return policy
    }
    func policyAsked() async -> AccountPolicyAsked? { asked }
    func wake() async { wakes += 1 }
}

@MainActor private func model(
    _ daemon: FakeDaemon, _ session: FakeSession, defaults: UserDefaults
) -> AccountModel {
    AccountModel(client: daemon, configPath: "/test/config.yaml", defaults: defaults) { _ in session
    }
}

private func suite() -> UserDefaults {
    let defaults = MemoryDefaults()
    return defaults
}

@MainActor @Suite struct AccountModelTests {
    @Test func noClientIdIsNotReady() async {
        let account = model(FakeDaemon(clientID: nil), FakeSession(), defaults: suite())
        await account.load()
        #expect(account.phase == .serverNotReady)
    }

    @Test func noMethodIsNoUsableSignIn() async {
        let account = model(FakeDaemon(), FakeSession(offered: []), defaults: suite())
        await account.load()
        #expect(account.phase == .noUsableSignIn)
    }

    @Test func signInWithSecondFactor() async {
        let session = FakeSession()
        let account = model(FakeDaemon(), session, defaults: suite())
        await account.load()
        #expect(account.phase == .signedOut)
        await session.set(next: .secondFactor)
        await account.signIn(email: "a@b.example", password: "x")
        #expect(account.phase == .secondFactor)
        await session.set(failure: "The code is wrong.")
        await account.secondFactor("000000")
        #expect(account.phase == .secondFactor)
        #expect(account.errorText == "The code is wrong.")
        await session.set(next: .signedIn(name: "Pat"), policy: .failed(.notReachable))
        await account.secondFactor("123456")
        #expect(account.phase == .signedIn(name: "Pat"))
        #expect(account.policyProblem?.hasSuffix("The server cannot be reached.") == true)
    }

    @Test(arguments: [AccountRegistration.open, .invite, .closed])
    func whoMayRegisterIsWhatTheServerSays(registration: AccountRegistration) async {
        let session = FakeSession()
        await session.takeNewPeople(registration)
        let account = model(FakeDaemon(), session, defaults: suite())
        #expect(account.registration == .closed)
        await account.load()
        #expect(account.registration == registration)
        #expect((AccountText.registration(registration) == nil) == (registration == .open))
    }

    @Test func aServerWithoutDocumentsSaysWhatHelps() async {
        let session = FakeSession()
        await session.set(policy: .failed(.noDocuments))
        let account = model(FakeDaemon(), session, defaults: suite())
        await account.load()
        await account.signIn(email: "a@b.example", password: "x")
        #expect(account.policyProblem?.contains("It needs Odin 0.6.0. Sign out") == true)
    }

    @Test func aKeptSessionLeavesTheFirstQuestionToTheAccount() async {
        let session = FakeSession(name: "Pat")
        let account = model(FakeDaemon(), session, defaults: suite())
        await account.load()
        #expect(account.phase == .signedIn(name: "Pat"))
        #expect(await session.fetches == 0)
        #expect(account.policyAskedAt == nil)
        await session.set(asked: AccountPolicyAsked(at: 7, failure: .serverFault))
        await account.policyChanged()
        #expect(account.policyAskedAt == 7)
        #expect(account.policyProblem?.hasSuffix("The server has a fault.") == true)
        await session.set(asked: AccountPolicyAsked(at: 8, failure: nil))
        await account.policyChanged()
        #expect(account.policyAskedAt == 8)
        #expect(account.policyProblem == nil)
        await account.wake()
        #expect(await session.wakes == 1)
        await account.signOut()
        #expect(account.policyAskedAt == nil)
    }

    @Test func theRulesSayWhoseTheyAreAndWhenTheyWereAskedFor() {
        let reply = ServerPolicyReply(server: "https://aviary.example", id: "acme", version: 3)
        #expect(
            AccountText.policy(reply, asked: 2) { "\($0)" } == [
                "Policy acme, version 3", "From https://aviary.example", "Last asked 2",
            ])
        #expect(
            AccountText.policy(ServerPolicyReply(), asked: 2) { "\($0)" } == [
                "No policy from a server.", "Last asked 2",
            ])
    }

    @Test func theDaemonAsksForASignOut() async {
        let daemon = FakeDaemon()
        daemon.reply.needsSignOut = true
        let session = FakeSession()
        let account = model(daemon, session, defaults: suite())
        await account.load()
        #expect(await session.signOuts == 1)
        #expect(daemon.forgets == 0)  // only the account tells the daemon
        #expect(account.serverChanged)
        #expect(account.phase == .signedOut)
    }

    @Test func aRequiredSignInHoldsUntilTheDaemonHasTheServer() async {
        let daemon = FakeDaemon()
        daemon.reply.signInRequired = true
        let account = model(daemon, FakeSession(), defaults: suite())
        await account.load()
        #expect(account.needsSignInForRuns)
        daemon.reply.server = "https://aviary.example"
        await account.policyChanged()
        #expect(!account.needsSignInForRuns)
    }

    @Test func aManagedServerCannotBeChanged() async {
        let daemon = FakeDaemon(source: "managed")
        let account = model(daemon, FakeSession(), defaults: suite())
        await account.load()
        #expect(await account.changeServer(address: "https://evil.example", clientID: "x") == false)
        #expect(daemon.saved.isEmpty)
    }

    @Test func aChangeOfTheServerSavesAndSignsOut() async {
        let daemon = FakeDaemon()
        daemon.text =
            "schema: 1\nkind: Global\nrun:\n  vm:\n    cpus: 4\nserver:\n  address: https://old.example\n"
        let session = FakeSession(name: "Pat")
        let account = model(daemon, session, defaults: suite())
        await account.load()
        #expect(await account.changeServer(address: "https://new.example", clientID: "cli_2"))
        #expect(daemon.saved.count == 1)
        daemon.reply.address = "https://new.example"
        await account.load()
        #expect(await session.changes.map(\.address) == ["https://new.example"])
        #expect(
            daemon.saved == [
                "schema: 1\nkind: Global\nrun:\n  vm:\n    cpus: 4\nserver:\n  address: \"https://new.example\"\n  clientId: \"cli_2\"\n"
            ])
    }

    @Test(arguments: [
        ("http://a.example", "x"), ("https://a.example\"\nrun: {}", "x"),
        ("https://u@a.example", "x"),
        ("https://a.example", "x\"\n  y: 1"), ("", "x"),
    ])
    func hostileServerInputIsNotWritten(address: String, clientID: String) {
        #expect(ServerConfigEdit.apply("", address: address, clientID: clientID) == nil)
    }

    @Test func aKeychainThatDoesNotAnswerIsAskedAgain() async throws {
        let session = FakeSession(name: "Pat")
        await session.failStarts(1)
        let account = AccountModel(
            client: FakeDaemon(), configPath: "/test/config.yaml", defaults: suite(),
            pause: { _ in }, makeSession: { _ in session })
        await account.load()
        let end = ContinuousClock.now + .seconds(30)
        while account.phase != .signedIn(name: "Pat") {
            try #require(ContinuousClock.now < end)
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test func aCallToTheDaemonIsKeptOnlyWhenTheDaemonSaysSo() async {
        #expect(await DaemonCall.kept { true })
        #expect(await DaemonCall.kept { false } == false)
        #expect(await DaemonCall.kept { throw AccountError("no daemon") } == false)
        #expect(
            await DaemonCall.kept(within: .milliseconds(20)) {
                try await Task.sleep(for: .seconds(3600))
                return true
            } == false)
    }

    private func until(_ done: () -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(10)
        while !done() {
            try #require(ContinuousClock.now < end)
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test func aReadOfTheServerThatFailsOnceIsTriedAgain() async throws {
        let daemon = FakeDaemon()
        daemon.readFails = 1
        let account = AccountModel(
            client: daemon, configPath: "/test/config.yaml", defaults: suite(), pause: { _ in },
            makeSession: { _ in FakeSession() })
        await account.load()
        try await until { account.phase == .signedOut }
    }

    @Test func theAccountIsReadWhenTheServiceComesUpLater() async throws {
        let supervisor = FakeSupervisor()
        await supervisor.setStartError(AccountError("did not answer"))
        let app = makeModel(supervisor)
        let account = model(FakeDaemon(), FakeSession(), defaults: suite())
        app.account = account
        await app.start()
        await supervisor.setStartError(nil)
        await app.retryService()
        try await until { account.phase == .signedOut }
    }

    @Test func aFailedReadOfTheKeysKeepsWhatIsClosed() async {
        let app = makeModel()
        keysAnswer.withLock { $0 = ConfigKeysReply(rows: []) }
        await app.refreshAgentLists()
        #expect(app.agentLists != nil)
        keysAnswer.withLock { $0 = nil }
        await app.refreshAgentLists()
        #expect(app.agentLists != nil)
    }

    @Test func aServerChangedByTheAdministratorIsActedOnAtOnce() async {
        let daemon = FakeDaemon()
        let session = FakeSession(name: "Pat")
        let account = model(daemon, session, defaults: suite())
        await account.load()
        daemon.reply.address = "https://company.example"
        await account.policyChanged()
        #expect(await session.changes.map(\.address) == ["https://company.example"])
        daemon.reply.needsSignOut = true
        await account.policyChanged()
        await account.policyChanged()
        #expect(await session.signOuts == 2)  // one for the change, one for the daemon's wish, once
    }

    @Test func aSessionThatEndedByItselfShowsAsSignedOut() async {
        let session = FakeSession(name: "Pat")
        let account = model(FakeDaemon(), session, defaults: suite())
        await account.load()
        account.confirmingDelete = true
        account.typedPassword = "made-up"
        await session.end()
        await account.policyChanged()
        #expect(account.phase == .signedOut)
        #expect(!account.confirmingDelete)
        #expect(account.typedPassword.isEmpty)
    }

    @Test func anUnreadableMarkDoesNotAskForASignIn() async {
        let daemon = FakeDaemon()
        daemon.reply.signInRequired = true
        daemon.reply.unreadable = true
        let account = model(daemon, FakeSession(), defaults: suite())
        await account.load()
        #expect(!account.needsSignInForRuns)
    }

    @Test func textOfTheDocumentIsCutAndCleaned() {
        var reply = ServerPolicyReply()
        reply.lastRefusal = "unknown key \u{202E}" + String(repeating: "k", count: 10_000)
        for line in AccountText.policy(reply, time: { _ in "" }) {
            #expect(line.count < 260)
            #expect(!line.contains("\u{202E}"))
        }
    }

    @Test func theDaemonsRepairCommandIsShownWhole() {
        var reply = ServerPolicyReply()
        reply.refusal =
            String(repeating: "The mark cannot be read. ", count: 10)
            + "security delete-generic-password -s com.iraven.aviary.server-policy -a mark"
        #expect(AccountText.policy(reply, time: { _ in "" }) == [reply.refusal!])
    }

    @Test func aPlannedTryDoesNotComeAfterALaterSuccess() async throws {
        let session = FakeSession(name: "Pat")
        await session.failStarts(1)
        let (gate, open) = AsyncStream<Void>.makeStream()
        let account = AccountModel(
            client: FakeDaemon(), configPath: "/test/config.yaml", defaults: suite(),
            pause: { _ in
                for await _ in gate { return }
                throw CancellationError()
            }, makeSession: { _ in session })
        await account.load()
        await account.load()  // "Try again"
        await session.set(next: .secondFactor)
        await account.signIn(email: "a@b.example", password: "x")
        open.yield()
        try await Task.sleep(for: .milliseconds(50))
        #expect(account.phase == .secondFactor)
    }

    @Test func aChangeThatChangesNothingSignsNobodyOut() async {
        let daemon = FakeDaemon()
        let account = model(daemon, FakeSession(name: "Pat"), defaults: suite())
        await account.load()
        #expect(await account.changeServer(address: "https://aviary.example", clientID: "cli_1"))
        #expect(!account.serverChanged)
        #expect(daemon.saved.isEmpty)
    }

    @Test func aBlankLineInTheServerBlockGoesWithIt() {
        let text =
            "server:\n  address: \"https://old.example\"\n\n  clientId: \"a\"\n\nrun:\n  x: 1\n"
        #expect(
            ServerConfigEdit.apply(text, address: "https://n.example", clientID: "")
                == "\nrun:\n  x: 1\nserver:\n  address: \"https://n.example\"\n")
    }

    @Test func textsOfTheSection() {
        #expect(AccountText.about(required: false).hasPrefix("An account is optional."))
        #expect(
            AccountText.about(required: true).hasPrefix("Your administrator requires an account"))
        #expect(
            AccountText.notice(
                "/Library/x/managed.yaml: this file is ignored: the file is not owned by root, so it is not the administrator's"
            )
                == "A settings file of an administrator was found and ignored, because its owner is not the administrator (root).\n/Library/x/managed.yaml"
        )
        let reply = ServerPolicyReply(id: "acme", version: 3)
        #expect(AccountText.policy(reply, closes: 2) { _ in "" }[1] == "It closes 2 settings.")
    }

    @Test func policyLines() {
        var reply = ServerPolicyReply(id: "acme", version: 3, fetchedAt: 1, offersNone: true)
        reply.lastRefusal = "version 2 is lower"
        #expect(
            AccountText.policy(reply) { _ in "today" } == [
                "Policy acme, version 3", "Fetched today", "The server holds no policy.",
                "The last document was not taken: version 2 is lower",
            ])
        #expect(AccountText.policy(ServerPolicyReply()) { _ in "" } == ["No policy from a server."])
        var failed = ServerPolicyReply()
        failed.lastFailure = ServerFetchFailureRecord(reason: .tooLarge, at: 1)
        #expect(
            AccountText.policy(failed) { _ in "today" } == [
                "The last fetch failed today: " + AccountText.failure(.tooLarge)
            ])
    }
}

@Suite struct ClosedKeyTests {
    private func row(_ path: String, locked: Bool = false, choices: [String]? = nil) -> ConfigKeyRow
    {
        ConfigKeyRow(
            path: path, title: path, group: "network", help: "", value: "allowlist", locked: locked,
            policyId: "acme", policyVersion: 3,
            limits: choices.map { RunSettingLimits(choices: $0) })
    }

    @Test func closedByForceOrOneChoiceOnly() {
        let closed = ClosedKeys(
            ConfigKeysReply(rows: [
                row("run.network.mode", locked: true), row("run.profile", choices: ["strict"]),
                row("run.filesystem.mode", choices: ["a", "b"]),
            ]))
        #expect(
            closed["run.network.mode"]?.value
                == SessionSettingsText.networkModeOption(.allowlist, agent: nil))
        #expect(closed.count(policy: "acme") == 2)
        #expect(closed["run.network.mode"]?.by.contains("acme") == true)
        #expect(closed["run.profile"] != nil)
        #expect(closed["run.filesystem.mode"] == nil)
    }

    @Test func aKeptChoiceForAClosedKeyIsNotSent() {
        var choice = NewRunChoice()
        choice.networkMode = .allowlist
        choice.allowText = "evil.example"
        choice.cpus = 8
        let closed = ClosedKeys(
            ConfigKeysReply(rows: [
                row("run.network.mode", locked: true), row("run.network.allow", locked: true),
            ]))
        let out = choice.without(closed)
        #expect(out.networkMode == nil)
        #expect(out.allowText == "")
        #expect(out.cpus == 8)
    }
}
