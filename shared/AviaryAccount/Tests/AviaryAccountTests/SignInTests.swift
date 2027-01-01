import Foundation
import Testing

@testable import AviaryAccount

extension Account {
    fileprivate func methods() async throws -> [SignInMethod] { try await offer().methods }
}

@Suite struct ServerAndMethodTests {
    @Test func serverAddressAndClient() {
        let https = URL(string: "https://aviary.example")!
        #expect(AccountServer(address: https, clientID: "cli_1")?.readiness == .ready)
        #expect(AccountServer(address: https, clientID: nil)?.readiness == .notReadyForSignIn)
        #expect(AccountServer(address: https, clientID: "")?.readiness == .notReadyForSignIn)
        #expect(AccountServer(address: https, clientID: "a b\n")?.readiness == .notReadyForSignIn)
    }

    @Test(arguments: [
        "http://aviary.example", "http://127.0.0.1:1", "http://localhost",
        "https://u:p@aviary.example",
        "https://aviary.example?x=1", "https://aviary.example#a", "ftp://aviary.example",
        "https:///x",
    ])
    func refusedAddresses(address: String) {
        #expect(AccountServer(address: URL(string: address)!, clientID: "cli_1") == nil)
    }

    @Test func noClientMeansNotReady() async throws {
        let server = AccountServer(address: URL(string: "https://aviary.example")!, clientID: nil)!
        let account = Account(
            server: server, policy: FakeDaemon(), tokenStore: FakeKeychain(),
            signOutNotes: FakeNotes())
        #expect(await problem { try await account.methods() } == .serverNotReady)
    }

    @Test func shownMethodsAreFilteredAndOrdered() {
        let ways = OfferedWays(
            password: true, emailCode: true, passkey: true,
            providers: [
                .init(id: "g", name: "Acme", kind: "oidc"),
                .init(id: "h", name: "GitHub", kind: "github"),
                .init(id: "a", name: "not used", kind: "apple"),
                .init(id: "../x", name: "Bad", kind: "oidc"),
            ])
        #expect(SignInMethod.shown(from: ways) == [.password, .apple(providerID: "a")])
        let none = OfferedWays(
            password: false, emailCode: true, passkey: true,
            providers: [
                .init(id: "h", name: "x", kind: "oidc"),
                .init(id: "../x", name: "x", kind: "apple"),
            ])
        #expect(SignInMethod.shown(from: none).isEmpty)
    }

    @Test func hostileProviderNamesAreSafe() {
        let shown = DisplayName.safe("Ac\u{202E}me\u{0007}\n\u{200B}Login\u{2066}\u{0000}")
        #expect(shown == "Acme Login")
        #expect(DisplayName.safe(String(repeating: "a", count: 100_000))?.count == 40)
        let stacked = DisplayName.safe("a" + String(repeating: "\u{0301}", count: 10_000))!
        #expect(stacked.unicodeScalars.count <= 80)
        #expect(DisplayName.safe("\u{202E}\u{200F} \t") == nil)
    }

    @Test func theServerSwitchesAppleOnAndOff() async throws {
        let rig = try Rig()
        defer { rig.server.stop() }
        #expect(try await rig.account.methods() == [.password])
        rig.server.set { $0.providers = [.init(id: "apple", name: "Apple", kind: "apple")] }
        #expect(try await rig.account.methods() == [.password, .apple(providerID: "apple")])
        rig.server.set { $0.providers = [] }
        #expect(try await rig.account.methods() == [.password])
        rig.server.set { $0.password = false }
        #expect(await problem { try await rig.account.methods() } == .noUsableSignIn)
    }

    /// The library's direct sign-in names the outside providers too. The app still shows only its own
    /// list, and a password sign-in still works with every kind offered.
    @Test func theFilterHoldsWithEveryKindTheServerOffers() async throws {
        let rig = try Rig()
        defer { rig.server.stop() }
        rig.server.set {
            $0.providers = [
                .init(id: "gh", name: "GitHub", kind: "github"),
                .init(id: "go", name: "Google", kind: "google"),
                .init(id: "ms", name: "Microsoft", kind: "microsoft"),
                .init(id: "sm", name: "Other", kind: "saml"),
                .init(id: "ac", name: "Acme", kind: "oidc"),
            ]
        }
        #expect(try await rig.account.methods() == [.password])
        try await rig.signIn()
        #expect(await rig.account.person != nil)
    }
}

@Suite struct SignInFlowTests {
    /// A new store object is a new library session, as after a restart of the app.
    private func nextStart(_ rig: Rig, _ keychain: FakeKeychain) -> Account {
        Account(
            server: AccountServer(loopback: rig.server.address, clientID: StandInServer.clientID)!,
            policy: rig.daemon, tokenStore: keychain, signOutNotes: rig.notes, webSignIn: rig.web,
            clock: rig.clock, random: { 0 })
    }

    @Test func aSignOutWithALockedKeychainLasts() async throws {
        let rig = try Rig()
        defer { rig.server.stop() }
        try await rig.signIn()
        rig.keychain.locked = true
        #expect(await problem { try await rig.account.signOut() } == .keychainUnavailable)
        let later = FakeKeychain()
        rig.keychain.copy(to: later)
        later.locked = true
        let second = nextStart(rig, later)
        #expect(try await second.start() == nil)
        later.locked = false
        #expect(try await second.start() == nil)
        #expect(later.kept.isEmpty)
        #expect(await second.person == nil)
    }

    @Test func passwordSignInKeepsOnlyInTheStoreAndFetchesThePolicy() async throws {
        let rig = try Rig()
        defer { rig.server.stop() }
        rig.server.set { $0.policy = Data("{\"v\":1}".utf8) }
        rig.server.addAccount(rig.email)
        let result = try await rig.account.signIn(email: rig.email, password: rig.password)
        #expect(result == .signedIn(SignedInPerson(id: "usr_1", name: "Pat")))
        #expect(rig.keychain.kept.count == 1)
        try await until { await !rig.daemon.calls.isEmpty }
        #expect(
            await rig.daemon.calls == [
                .take(
                    Data("{\"v\":1}".utf8), rig.server.address,
                    Date(timeIntervalSince1970: 1000))
            ])
    }

    @Test func wrongPasswordRateLimitAndLostConnection() async throws {
        let rig = try Rig()
        defer { rig.server.stop() }
        rig.server.addAccount(rig.email)
        let wrong = await problem {
            try await rig.account.signIn(email: rig.email, password: Concealed("nope-nope-nope"))
        }
        #expect(wrong == .wrongCredentials)
        rig.server.set { $0.failWith = 429 }
        #expect(
            await problem { try await rig.account.methods() }
                == .tooManyTries(retryAfterSeconds: 60))
        rig.server.set { $0.failWith = 500 }
        #expect(await problem { try await rig.account.methods() } == .serverUnavailable)
        rig.server.set {
            $0.failWith = nil
            $0.drop = true
        }
        #expect(await problem { try await rig.account.methods() } == .unreachable)
    }

    @Test func secondFactor() async throws {
        let rig = try Rig()
        defer { rig.server.stop() }
        rig.server.set { $0.secondFactor = true }
        rig.server.addAccount(rig.email)
        #expect(
            try await rig.account.signIn(email: rig.email, password: rig.password)
                == .secondFactorNeeded)
        #expect(rig.keychain.kept.isEmpty)
        #expect(
            await problem { try await rig.account.secondFactor(Concealed("000000")) } == .wrongCode)
        let result = try await rig.account.secondFactor(Concealed(StandInServer.totp))
        #expect(result == .signedIn(SignedInPerson(id: "usr_1", name: "Pat")))
    }

    @Test func aPasswordThatSomebodyElseSetLeadsToTheSignInPage() async throws {
        let rig = try Rig()
        defer { rig.server.stop() }
        rig.server.addAccount(rig.email)
        for (state, expected) in [
            ("new_password", AccountProblem.ownPasswordNeeded), ("a_later_word", .unexpected),
        ] {
            rig.server.set { $0.state = state }
            #expect(
                await problem {
                    try await rig.account.signIn(email: rig.email, password: rig.password)
                } == expected)
            #expect(rig.keychain.kept.isEmpty)
        }
        #expect(
            AccountProblem.ownPasswordNeeded.advice
                == "Choose your own password on the sign-in page first.")
        rig.server.set { $0.state = nil }
        #expect(
            try await rig.account.signIn(email: rig.email, password: rig.password)
                == .signedIn(SignedInPerson(id: "usr_1", name: "Pat")))
    }

    @Test func registrationProofResendAndSignIn() async throws {
        let rig = try Rig()
        defer { rig.server.stop() }
        let short = await problem {
            try await rig.account.register(email: rig.email, password: Concealed("short"))
        }
        #expect(short == .invalidInput(field: "password"))
        #expect(
            try await rig.account.register(email: rig.email, password: rig.password)
                == .addressProofNeeded)
        try await rig.account.resendProof()
        #expect(try await rig.account.checkProof() == .addressProofNeeded)
        rig.server.set { $0.mailDown = true }
        #expect(await problem { try await rig.account.resendProof() } == .mailNotSent)
        #expect(
            await problem { try await rig.account.forgotPassword(email: rig.email) } == .mailNotSent
        )
        rig.server.set { $0.mailDown = false }
        try await rig.account.forgotPassword(email: rig.email)
        rig.server.openProofLink(rig.email)
        guard case .signedIn = try await rig.account.checkProof() else {
            Issue.record("not signed in")
            return
        }
    }

    /// The real server answers a registration that it does not take as if a mail were on its way.
    @Test(arguments: [
        ("invite", Registration.invite), ("closed", .closed), ("a-later-word", .closed),
    ])
    func whereRegistrationIsNotOpenNothingIsSent(word: String, shown: Registration) async throws {
        let rig = try Rig()
        defer { rig.server.stop() }
        #expect(try await rig.account.offer().registration == .open)
        rig.server.set { $0.registration = word }
        #expect(try await rig.account.offer().registration == shown)
        let refused = await problem {
            try await rig.account.register(email: rig.email, password: rig.password)
        }
        #expect(refused == .registrationClosed)
        #expect(!rig.server.requests.contains("POST /heimdall/v1/register"))
        #expect(await problem { try await rig.account.resendProof() } == .tookTooLong)
    }

    @Test func aServerThatDoesNotKnowTheAppSaysSo() async throws {
        let rig = try Rig()
        defer { rig.server.stop() }
        rig.server.addAccount(rig.email)
        let account = Account(
            server: AccountServer(loopback: rig.server.address, clientID: "cli_of_another")!,
            policy: rig.daemon, tokenStore: rig.keychain, signOutNotes: rig.notes, clock: rig.clock)
        #expect(await problem { try await account.offer() } == .appUnknown)
        let signIn = await problem {
            try await account.signIn(email: rig.email, password: rig.password)
        }
        #expect(signIn == .appUnknown)
    }

    @Test func unprovenSignInCanResend() async throws {
        let rig = try Rig()
        defer { rig.server.stop() }
        rig.server.addAccount(rig.email, proven: false)
        #expect(
            try await rig.account.signIn(email: rig.email, password: rig.password)
                == .addressProofNeeded)
        try await rig.account.resendProof()
        #expect(rig.server.requests.contains("POST /heimdall/v1/register/resend"))
    }

    @Test func webSignInUsesPKCEAndTheRedirect() async throws {
        let rig = try Rig()
        defer { rig.server.stop() }
        let person = try await rig.account.signInThroughWeb()
        #expect(person == SignedInPerson(id: "usr_1", name: "Pat"))
        let address = try #require(rig.web.seen.address?.absoluteString)
        #expect(address.contains("code_challenge_method=S256"))
        #expect(address.contains("redirect_uri=com.iraven.aviary%3A%2Fcallback"))
    }

    @Test(arguments: [true, false])
    func foreignCallbackIsRefused(wrongState: Bool) async throws {
        let rig = try Rig { web in
            if wrongState {
                web.state = { _ in "of-another-sign-in" }
            } else {
                web.callback = "com.other.app:/callback"
            }
        }
        defer { rig.server.stop() }
        #expect(await problem { try await rig.account.signInThroughWeb() } != nil)
        #expect(rig.keychain.kept.isEmpty)
        #expect(!rig.server.requests.contains("POST /heimdall/token"))
    }
}

@Suite struct BoundaryTests {
    @Test func redirectToAnotherHostIsRefused() async throws {
        let rig = try Rig()
        let other = try StandInServer()
        defer {
            rig.server.stop()
            other.stop()
        }
        try await rig.signIn()
        rig.server.set { $0.redirectTo = other.address.absoluteString }
        #expect(await problem { try await rig.account.methods() } == .unexpected)
        #expect(await rig.account.fetchPolicy() == .failed(.serverFault))
        #expect(other.requests.isEmpty)
    }

    @Test func tooLargeAnswerIsRefused() async throws {
        let rig = try Rig()
        defer { rig.server.stop() }
        rig.server.set { $0.oversize = true }
        #expect(await problem { try await rig.account.methods() } == .unexpected)
    }

    @Test func nothingSecretInDescriptions() async throws {
        let rig = try Rig()
        defer { rig.server.stop() }
        rig.server.addAccount(rig.email)
        var printed: [String] = []
        func look(_ value: Any) {
            var text = "\(value) \(String(reflecting: value)) "
            dump(value, to: &text)
            printed.append(text)
        }
        let wrong = "wrong-password-shown-nowhere"
        do { _ = try await rig.account.signIn(email: rig.email, password: Concealed(wrong)) } catch
        {
            look(error)
            look((error as? AccountProblem)?.advice ?? "")
        }
        look(try await rig.account.signIn(email: rig.email, password: rig.password))
        look(rig.password)
        look(await rig.account.person as Any)
        rig.server.set { $0.failWith = 500 }
        do { try await rig.account.deleteAccount(password: rig.password) } catch { look(error) }
        look(await rig.account.fetchPolicy())
        look(rig.account)
        let secrets = rig.server.tokens + [StandInServer.password, wrong]
        #expect(secrets.count > 3)
        for text in printed {
            for secret in secrets {
                #expect(!text.contains(secret), "\(secret.prefix(12)) in \(text.prefix(300))")
            }
        }
    }
}

@Suite struct LeavingTests {
    @Test func signOutForgetsAlsoWithoutANetwork() async throws {
        let rig = try Rig()
        defer { rig.server.stop() }
        try await rig.signIn()
        rig.server.set { $0.drop = true }
        #expect(try await rig.account.signOut() == false)
        #expect(rig.keychain.kept.isEmpty)
        #expect(await rig.daemon.forgotten == [rig.server.address])
    }

    @Test func changingTheServerForgetsTheOldOne() async throws {
        let rig = try Rig()
        defer { rig.server.stop() }
        try await rig.signIn()
        let other = AccountServer(
            address: URL(string: "https://other.example")!, clientID: "cli_2")!
        await rig.account.changeServer(to: other)
        #expect(await rig.daemon.forgotten == [rig.server.address])
        #expect(rig.keychain.kept.isEmpty)
        #expect(await rig.account.person == nil)
    }

    @Test func deletionNeedsAFreshSignInOrThePassword() async throws {
        let rig = try Rig()
        defer { rig.server.stop() }
        try await rig.signIn()
        rig.server.set { $0.loginAge = 601 }
        #expect(await problem { try await rig.account.deleteAccount() } == .signInAgain)
        let wrong = await problem {
            try await rig.account.deleteAccount(password: Concealed("not-the-password"))
        }
        #expect(wrong == .wrongCredentials)
        #expect(await rig.account.person != nil)
        #expect(await rig.daemon.forgotten.isEmpty)
        try await rig.account.deleteAccount(password: rig.password)
        #expect(!rig.server.hasAccount(rig.email))
        #expect(rig.keychain.kept.isEmpty)
        #expect(await rig.daemon.forgotten == [rig.server.address])
    }

    @Test func deletionAfterARecentSignIn() async throws {
        let rig = try Rig()
        defer { rig.server.stop() }
        try await rig.signIn()
        try await rig.account.deleteAccount()
        #expect(rig.keychain.kept.isEmpty)
        #expect(await rig.daemon.forgotten == [rig.server.address])
    }
}

@Suite struct AfterReviewTests {
    private var other: AccountServer {
        AccountServer(address: URL(string: "https://other.example")!, clientID: "cli_2")!
    }

    @Test func startWithoutASessionForgets() async throws {
        let rig = try Rig()
        defer { rig.server.stop() }
        _ = try await rig.account.start()
        #expect(await rig.daemon.calls == [.forget(rig.server.address)])
    }

    @Test func aSessionEndedAtTheServerForgets() async throws {
        let rig = try Rig()
        defer { rig.server.stop() }
        try await rig.signIn()
        try await until { await !rig.daemon.calls.isEmpty }
        rig.server.endSessions()
        #expect(await rig.account.fetchPolicy() == .notSignedIn)
        #expect(await rig.daemon.forgotten == [rig.server.address])
        #expect(rig.keychain.kept.isEmpty)
    }

    @Test func aRevokedRefreshTokenAtStartForgets() async throws {
        let rig = try Rig()
        defer { rig.server.stop() }
        try await rig.signIn()
        rig.server.endSessions()
        // A store of its own name for the session, as after a start of the app.
        let keychain = FakeKeychain()
        rig.keychain.copy(to: keychain)
        let next = Account(
            server: AccountServer(loopback: rig.server.address, clientID: StandInServer.clientID)!,
            policy: rig.daemon, tokenStore: keychain, signOutNotes: rig.notes, clock: rig.clock,
            random: { 0 })
        _ = try await next.start()
        #expect(await rig.daemon.forgotten == [rig.server.address])
    }

    @Test func theDaemonForgetsBeforeTheRevocationAndANewSignInStays() async throws {
        let rig = try Rig()
        defer { rig.server.stop() }
        try await rig.signIn()
        try await until { await !rig.daemon.calls.isEmpty }
        rig.server.set { $0.holdRevocation = true }
        let leaving = Task { try await rig.account.signOut() }
        try await until { rig.server.requests.contains("held revocation") }
        #expect(await rig.daemon.forgotten == [rig.server.address])
        _ = try await rig.account.signIn(email: rig.email, password: rig.password)
        try await until { await rig.daemon.calls.count == 3 }
        rig.server.set { $0.holdRevocation = false }
        _ = try await leaving.value
        #expect(
            await rig.daemon.calls.last
                == .take(nil, rig.server.address, Date(timeIntervalSince1970: 1000)))
        #expect(await rig.account.person != nil)
    }

    @Test func changingBackWhileTheFirstChangeRunsIsNotDropped() async throws {
        let rig = try Rig()
        defer { rig.server.stop() }
        try await rig.signIn()
        let first = await rig.account.server
        rig.server.set { $0.holdRevocation = true }
        let leaving = Task { await rig.account.changeServer(to: other) }
        try await until { rig.server.requests.contains("held revocation") }
        await rig.account.changeServer(to: first)
        rig.server.set { $0.holdRevocation = false }
        await leaving.value
        #expect(await rig.account.server == first)
    }

    @Test func aSignInThatEndsDuringAChangeLeavesNoSession() async throws {
        let rig = try Rig()
        defer { rig.server.stop() }
        try await rig.signIn()
        rig.server.set { $0.holdRevocation = true }
        let leaving = Task { await rig.account.changeServer(to: other) }
        try await until { rig.server.requests.contains("held revocation") }
        let signIn = Task {
            await problem { try await rig.account.signIn(email: rig.email, password: rig.password) }
        }
        // The dropped sign-in revokes its token too, which is held as well.
        try await until { rig.server.requests.filter { $0 == "held revocation" }.count == 2 }
        rig.server.set { $0.holdRevocation = false }
        #expect(await signIn.value == .cancelled)
        await leaving.value
        #expect(rig.keychain.kept.isEmpty)
    }

    @Test(arguments: [(403, PolicyFetchFailure.refusedByServer), (500, .serverFault)])
    func aFailedFetchStillTellsOfTheSignIn(status: Int, reason: PolicyFetchFailure) async throws {
        let rig = try Rig()
        defer { rig.server.stop() }
        try await rig.signIn()
        try await until { await !rig.daemon.calls.isEmpty }
        rig.server.set { $0.failWith = status }
        #expect(await rig.account.fetchPolicy() == .failed(reason))
        #expect(
            await rig.daemon.calls.last
                == .failure(reason, rig.server.address, Date(timeIntervalSince1970: 1000)))
    }

    @Test func aServerThatNamesNoPolicyHasNone() async throws {
        let rig = try Rig()
        defer { rig.server.stop() }
        rig.server.set { $0.documents = .unnamed }
        try await rig.signIn()
        try await until { await !rig.daemon.calls.isEmpty }
        #expect(await rig.daemon.documents == [Data?.none])
    }

    /// It cannot say that it has no rules, so the daemon must not hear "none".
    @Test func aServerWithoutDocumentsIsAFailure() async throws {
        let rig = try Rig()
        defer { rig.server.stop() }
        rig.server.set { $0.documents = .absent }
        try await rig.signIn()
        try await until { await !rig.daemon.calls.isEmpty }
        #expect(
            await rig.daemon.calls == [
                .failure(.noDocuments, rig.server.address, Date(timeIntervalSince1970: 1000))
            ])
    }

    @Test func aLargeDocumentArrivesAndOneOverTheLimitIsSaidToBeTooLarge() async throws {
        let rig = try Rig()
        defer { rig.server.stop() }
        try await rig.signIn()
        let large = Data(repeating: 0x61, count: 300 * 1024)
        rig.server.set { $0.policy = large }
        #expect(await rig.account.fetchPolicy() == .document(large, etag: "\"0\""))
        rig.server.set { $0.policy = Data(repeating: 0x61, count: 1 << 20) }
        #expect(
            await rig.account.fetchPolicy()
                == .document(Data(repeating: 0x61, count: 1 << 20), etag: "\"0\""))
        rig.server.set { $0.policy = Data(repeating: 0x61, count: (1 << 20) + 1) }
        #expect(await rig.account.fetchPolicy() == .failed(.tooLarge))
    }
}
