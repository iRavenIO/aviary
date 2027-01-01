import Foundation
import Odin

/// Who is signed in, for display.
public struct SignedInPerson: Sendable, Equatable {
    public let id: String
    public let name: String
}

public enum SignInResult: Sendable, Equatable {
    case signedIn(SignedInPerson)
    /// Ask for the time-based code, then call `secondFactor(_:)`.
    case secondFactorNeeded
    /// The person opens the link in the mail, then the app calls `checkProof()`.
    case addressProofNeeded
}

/// The account of the app at one server. No screens.
///
/// Every error it throws is an `AccountProblem`.
public actor Account {
    /// Where a provider sends the person back. It must be registered with the client.
    public static let redirect = "com.iraven.aviary:/callback"

    private struct Proof {
        let email: String
        let password: Concealed
        /// A transaction of this app's own that waits for the proof. Needed to send the mail again.
        var transaction: String?
        var secret: Concealed?
    }

    private let store: any TokenStore
    private let web: any WebSignIn
    private let notes: any SignOutNotes
    private let receiver: any PolicyReceiver
    private let clock: any Clock<Duration>
    private let now: @Sendable () -> Date
    private let random: @Sendable () -> Double

    public private(set) var server: AccountServer
    private var client: OdinClient?
    private let outbox: PolicyOutbox
    private var sync: PolicySync
    /// The server that was asked for last, and whether a change to it runs.
    private var wanted: AccountServer
    private var changing = false
    /// Counts the sign-ins that were taken.
    private var signIns = 0
    private var direct: DirectSignIn?
    private var proof: Proof?
    /// Counts the changes of the server and the sign-outs.
    private var epoch = 0

    /// - Parameters:
    ///   - tokenStore: `SessionKeychain` in the app.
    ///   - policy: The daemon.
    ///   - signOutNotes: `DefaultsSignOutNotes` in the app.
    public init(
        server: AccountServer, policy: any PolicyReceiver,
        tokenStore: any TokenStore,
        signOutNotes: any SignOutNotes,
        webSignIn: any WebSignIn = SystemWebSignIn(),
        clock: any Clock<Duration> = ContinuousClock(),
        now: @escaping @Sendable () -> Date = { Date() },
        random: @escaping @Sendable () -> Double = { Double.random(in: 0..<1) }
    ) {
        self.server = server
        self.receiver = policy
        self.store = tokenStore
        self.web = webSignIn
        self.clock = clock
        self.now = now
        self.random = random
        self.notes = signOutNotes
        let client = Self.client(server, tokenStore, webSignIn)
        let outbox = PolicyOutbox(clock: clock)
        self.outbox = outbox
        self.wanted = server
        self.client = client
        self.sync = Self.sync(server, client, policy, outbox, clock, now, random)
    }

    private static func client(
        _ server: AccountServer, _ store: any TokenStore, _ web: any WebSignIn
    ) -> OdinClient? {
        guard let id = server.clientID else { return nil }
        return try? OdinClient(
            baseURL: server.address, clientId: id, redirectURL: URL(string: redirect),
            timeout: .seconds(30),
            maxAnswerBytes: OdinPolicySource.mostBytes, capture: .facts, tokenStore: store,
            webSignIn: web)
    }

    private static func sync(
        _ server: AccountServer, _ client: OdinClient?, _ receiver: any PolicyReceiver,
        _ outbox: PolicyOutbox,
        _ clock: any Clock<Duration>, _ now: @escaping @Sendable () -> Date,
        _ random: @escaping @Sendable () -> Double
    ) -> PolicySync {
        let source: any PolicySource = client.map { OdinPolicySource(client: $0) } ?? NoSource()
        return PolicySync(
            server: server.address, source: source, receiver: receiver, outbox: outbox,
            clock: clock, now: now, random: random)
    }

    private struct NoSource: PolicySource {
        func fetch(etag: String?) async -> PolicyAnswer { .notSignedIn }
    }

    private func ready() throws -> OdinClient {
        guard let client else { throw AccountProblem.serverNotReady }
        return client
    }

    private func mapped<T>(_ body: () async throws -> T) async throws -> T {
        do { return try await body() } catch { throw AccountProblem.from(error) }
    }

    /// The name of the sign-out note of the server in force.
    private var noteName: String { "\(server.clientID ?? "")@\(server.address.absoluteString)" }

    // MARK: start and sign-in

    /// Call once at each start of the app. With a kept session it starts the policy fetches;
    /// without one it tells the daemon to forget.
    @discardableResult public func start() async throws -> SignedInPerson? {
        let asked = epoch
        // Signed out before, but the session could not be removed then: it is removed now, and it
        // signs nobody in while that fails.
        if notes.isNoted(noteName), let client {
            let name = noteName
            if (try? await client.auth.signOut()) != nil { notes.note(name, false) }
            await sync.forget()
            return nil
        }
        let user = try await mapped { try await client?.auth.ready() ?? nil }
        guard asked == epoch else { return nil }
        guard let user, client?.auth.user != nil else {
            // Not while a sign-in of this moment has just been taken.
            if client?.auth.user == nil { await sync.forget() }
            return nil
        }
        await sync.start(spread: true)
        return person(user)
    }

    public var person: SignedInPerson? { client?.auth.user.map { person($0) } }

    private func person(_ user: User) -> SignedInPerson {
        SignedInPerson(id: user.id, name: DisplayName.safe(user.name) ?? "")
    }

    /// Asks the server what it offers now, and gives what the app shows.
    public func offer() async throws -> SignInOffer {
        let client = try ready()
        let begun = try await mapped {
            try await HeimdallRaw.startSignIn(
                over: client.http, body: .init(clientId: client.clientId))
        }
        let ways = OfferedWays(
            password: begun.ways.password, emailCode: begun.ways.emailCode,
            passkey: begun.ways.passkey,
            providers: begun.ways.providers.map { .init(id: $0.id, name: $0.name, kind: $0.kind) })
        let shown = SignInMethod.shown(from: ways)
        guard !shown.isEmpty else { throw AccountProblem.noUsableSignIn }
        return SignInOffer(
            methods: shown, registration: Self.registration(begun.registration.rawValue))
    }

    /// A word this app does not know lets nobody register.
    private static func registration(_ word: String) -> Registration {
        Registration(rawValue: word) ?? .closed
    }

    public func signIn(email: String, password: Concealed) async throws -> SignInResult {
        let client = try ready()
        let asked = epoch
        direct = nil
        proof = nil
        return try await mapped {
            let direct = try await client.auth.signInDirectly()
            guard direct.ways.password else { throw AccountProblem.noUsableSignIn }
            let step = try await direct.password(password.revealed, email: email)
            guard asked == epoch else { throw AccountProblem.cancelled }
            if step == .verifyEmail { proof = Proof(email: email, password: password) }
            return try await move(direct, step, client, asked)
        }
    }

    public func secondFactor(_ code: Concealed) async throws -> SignInResult {
        let client = try ready()
        guard let direct else { throw AccountProblem.tookTooLong }
        let asked = epoch
        do {
            let step = try await direct.secondFactor(code.revealed)
            guard asked == epoch else { throw AccountProblem.cancelled }
            return try await move(direct, step, client, asked)
        } catch {
            let problem = AccountProblem.from(error)
            throw problem == .wrongCredentials ? .wrongCode : problem
        }
    }

    private func move(
        _ direct: DirectSignIn, _ step: DirectSignIn.Step, _ client: OdinClient, _ asked: Int
    ) async throws
        -> SignInResult
    {
        switch step {
        case .secondFactor:
            self.direct = direct
            return .secondFactorNeeded
        case .verifyEmail:
            self.direct = direct
            return .addressProofNeeded
        case .ready:
            let user = try await direct.finish()
            self.direct = nil
            proof = nil
            return .signedIn(try await signedIn(user, client, asked))
        case .other("new_password"):
            // The library gives this step no call, so the sign-in page takes the new password.
            throw AccountProblem.ownPasswordNeeded
        case .firstFactor, .other:
            throw AccountProblem.unexpected
        }
    }

    private func signedIn(_ user: User, _ client: OdinClient, _ asked: Int) async throws
        -> SignedInPerson
    {
        // A sign-in that ends while the server is changed belongs to the old one.
        guard asked == epoch, !changing else {
            _ = try? await client.auth.signOut()
            throw AccountProblem.cancelled
        }
        signIns += 1
        notes.note(noteName, false)
        await sync.start()
        return person(user)
    }

    /// Opens the server's sign-in page in the system's web session, with PKCE and state by the library. The
    /// return is taken only for the sign-in that is open.
    ///
    /// The server has no way for a native app to go to one provider at once, so the person picks it there.
    public func signInThroughWeb() async throws -> SignedInPerson {
        let client = try ready()
        let asked = epoch
        return try await mapped {
            let user = try await client.auth.signIn()
            return try await signedIn(user, client, asked)
        }
    }

    // MARK: registration and passwords

    /// Makes an account. The server answers alike for a known and an unknown address, and also when it
    /// takes no registration. So that is asked first, before the address and the password are sent.
    public func register(email: String, password: Concealed, name: String? = nil) async throws
        -> SignInResult
    {
        let client = try ready()
        let asked = epoch
        direct = nil
        proof = nil
        let shownName = name ?? String(email.prefix { $0 != "@" }.prefix(40))
        let answer = try await mapped {
            let begun = try await HeimdallRaw.startSignIn(
                over: client.http, body: .init(clientId: client.clientId))
            guard Self.registration(begun.registration.rawValue) == .open else {
                throw AccountProblem.registrationClosed
            }
            guard let secret = begun.transactionSecret else { throw AccountProblem.unexpected }
            let made = try await HeimdallRaw.register(
                over: client.http,
                body: .init(
                    displayName: shownName, email: email, password: password.revealed,
                    transaction: begun.transaction, transactionSecret: secret))
            return (made.state, begun.transaction, Concealed(secret))
        }
        guard asked == epoch else { throw AccountProblem.cancelled }
        if answer.0.rawValue == "verify_email" {
            proof = Proof(email: email, password: password, transaction: answer.1, secret: answer.2)
            return .addressProofNeeded
        }
        return try await signIn(email: email, password: password)
    }

    /// Mails the link that proves the address once more.
    public func resendProof() async throws {
        let client = try ready()
        guard var waiting = proof else { throw AccountProblem.tookTooLong }
        let asked = epoch
        try await mapped {
            if waiting.transaction == nil {
                // The library keeps the transaction of a sign-in to itself, and only its holder may resend.
                let begun = try await HeimdallRaw.startSignIn(
                    over: client.http, body: .init(clientId: client.clientId))
                guard let secret = begun.transactionSecret else { throw AccountProblem.unexpected }
                _ = try await HeimdallRaw.signInWithPassword(
                    over: client.http,
                    body: .init(
                        email: waiting.email, password: waiting.password.revealed,
                        transaction: begun.transaction, transactionSecret: secret))
                waiting.transaction = begun.transaction
                waiting.secret = Concealed(secret)
                if asked == epoch { proof = waiting }
            }
            try await HeimdallRaw.resendVerification(
                over: client.http,
                body: .init(
                    transaction: waiting.transaction ?? "",
                    transactionSecret: waiting.secret?.revealed))
        }
    }

    /// Asks whether the link was opened, and if so signs in.
    public func checkProof() async throws -> SignInResult {
        let client = try ready()
        guard let waiting = proof else { throw AccountProblem.tookTooLong }
        let asked = epoch
        if let direct {
            return try await mapped {
                let step = try await direct.refresh()
                guard asked == epoch else { throw AccountProblem.cancelled }
                return try await move(direct, step, client, asked)
            }
        }
        if let transaction = waiting.transaction {
            let state = try await mapped {
                try await HeimdallRaw.readSignInTransaction(
                    over: client.http,
                    body: .init(
                        transaction: transaction, transactionSecret: waiting.secret?.revealed)
                ).state.rawValue
            }
            guard asked == epoch else { throw AccountProblem.cancelled }
            if state == "verify_email" { return .addressProofNeeded }
        }
        return try await signIn(email: waiting.email, password: waiting.password)
    }

    /// Asks for a link that sets a new password. The server answers alike for every address.
    public func forgotPassword(email: String) async throws {
        let client = try ready()
        try await mapped {
            try await HeimdallRaw.forgotPassword(
                over: client.http, body: .init(clientId: client.clientId, email: email))
        }
    }

    // MARK: leaving

    /// Signs out. The daemon forgets the server's policy first, then the server is told, so that a
    /// slow or lost network delays neither. Gives true when the server confirmed it.
    @discardableResult public func signOut() async throws -> Bool {
        epoch += 1
        direct = nil
        proof = nil
        let client = client
        let before = signIns
        let name = noteName
        // Noted first, so that an app that is ended in the middle does not sign in again either.
        notes.note(name, true)
        await sync.forget()
        // A sign-in that came in between has replaced the session; the library ends the old one.
        guard before == signIns else { return true }
        let confirmed = try await mapped { try await client?.auth.signOut() ?? true }
        notes.note(name, false)
        return confirmed
    }

    /// Another server. The old session ends and the daemon forgets. A change that is asked for while
    /// one runs is taken by that one: the last server asked for wins.
    public func changeServer(to other: AccountServer) async {
        wanted = other
        guard !changing, other != server else { return }
        changing = true
        _ = try? await signOut()
        changing = false
        server = wanted
        client = Self.client(server, store, web)
        sync = Self.sync(server, client, receiver, outbox, clock, now, random)
        // A sign-in that began while the old session ended belongs to the old server: it is dropped.
        epoch += 1
    }

    /// Deletes the account for good. Without a password the server asks for a sign-in that is not older than
    /// ten minutes, else the problem is `signInAgain`.
    public func deleteAccount(password: Concealed? = nil) async throws {
        let client = try ready()
        guard client.auth.user != nil else { throw AccountProblem.notSignedIn }
        do {
            if let password {
                var request = RawRequest(method: "DELETE", path: "/heimdall/v1/me")
                request.body = try RawBody.json(["password": password.revealed])
                _ = try await client.http.send(request)
            } else {
                _ = try await client.auth.deleteAccount()
            }
        } catch {
            // The library may have found that the session is over.
            if client.auth.user == nil { await sync.forget() }
            throw AccountProblem.from(error)
        }
        // The account is gone: a failure of what follows changes nothing about that.
        _ = try? await signOut()
    }

    // MARK: policy

    /// Fetches the policy now, besides the round.
    @discardableResult public func fetchPolicy() async -> PolicyAnswer {
        await sync.fetch()
    }

    /// Nil when nobody is signed in, or the server was not asked yet.
    public func policyAsked() async -> PolicyAsked? {
        await sync.asked
    }

    /// The Mac woke: the server is asked again soon.
    public func wake() async {
        await sync.wake()
    }
}

extension Account: CustomReflectable, CustomStringConvertible {
    /// A dump shows nothing of what the account holds.
    public nonisolated var customMirror: Mirror { Mirror(self, children: []) }
    public nonisolated var description: String { "Account" }
}
