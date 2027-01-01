import AviaryAccount
import AviaryAppCore
import AviaryKit
import Foundation

/// Hands the bytes and the time of a server's policy to the daemon (ADR 0015).
private struct DaemonReceiver: PolicyReceiver {
    let client: any ServerPolicyClient
    let changed: @Sendable () async -> Void

    func take(_ document: Data?, from server: URL, fetchedAt: Date) async -> Bool {
        let request = TakeServerPolicyRequest(
            server: server.absoluteString, document: document, fetchedAt: Self.micro(fetchedAt))
        return await kept { try await client.takeServerPolicy(request) }
    }

    func reportFetchFailure(_ reason: PolicyFetchFailure, from server: URL, at: Date) async -> Bool
    {
        let reason: ServerFetchFailure =
            switch reason {
            case .notReachable: .notReachable
            case .refusedByServer: .refusedByServer
            case .serverFault: .serverFault
            case .tooLarge: .tooLarge
            case .noDocuments: .noDocuments
            }
        let request = ReportFetchFailureRequest(
            server: server.absoluteString, reason: reason, at: Self.micro(at))
        return await kept { try await client.reportFetchFailure(request) }
    }

    func forget(server: URL) async -> Bool {
        await kept { try await client.forgetServerPolicy() }
    }

    func held() async -> PolicyHeld {
        let reply = await DaemonCall.answer { try await client.serverPolicy() }
        guard let reply else { return .none }
        if reply.unreadable { return .unreadable }
        return reply.id == nil ? .none : .document
    }

    func unchanged() async {
        // Not awaited, as in `kept`.
        Task { await changed() }
    }

    private static func micro(_ date: Date) -> EpochMicroseconds {
        EpochMicroseconds(date.timeIntervalSince1970 * 1_000_000)
    }

    private func kept(_ call: @escaping @Sendable () async throws -> ServerPolicyReply) async
        -> Bool
    {
        let kept = await DaemonCall.kept { try await call().kept }
        // Not awaited: it asks the daemon again, and the account waits for this call.
        Task { await changed() }
        return kept
    }
}

/// `AccountSession` over the account package.
struct AccountAdapter: AccountSession {
    let account: Account

    private static func server(_ info: AccountServerInfo) -> AccountServer? {
        URL(string: info.address).flatMap { AccountServer(address: $0, clientID: info.clientID) }
    }

    static func make(
        _ info: AccountServerInfo, client: any ServerPolicyClient, configPath: String,
        changed: @escaping @Sendable () async -> Void
    ) -> AccountAdapter? {
        guard let server = server(info) else { return nil }
        let receiver = DaemonReceiver(client: client, changed: changed)
        let service = service(configPath: configPath)
        return AccountAdapter(
            account: Account(
                server: server, policy: receiver, tokenStore: SessionKeychain(service: service),
                signOutNotes: DefaultsSignOutNotes(service: service)))
    }

    private static func service(configPath: String) -> String {
        let real = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".aviary").path
        return SessionKeychain.service(
            bundleID: Bundle.main.bundleIdentifier ?? "",
            realRoot: URL(filePath: configPath).deletingLastPathComponent().path == real)
    }

    func person() async -> String? { await account.person?.name }

    func change(to info: AccountServerInfo) async {
        guard let server = Self.server(info) else { return }
        await account.changeServer(to: server)
    }

    private func words<T: Sendable>(_ body: () async throws -> T) async throws -> T {
        do { return try await body() } catch {
            throw AccountError(
                (error as? AccountProblem)?.advice ?? AccountProblem.unexpected.advice)
        }
    }

    private func step(_ result: SignInResult) -> AccountStep {
        switch result {
        case .signedIn(let person): .signedIn(name: person.name)
        case .secondFactorNeeded: .secondFactor
        case .addressProofNeeded: .proofNeeded
        }
    }

    func start() async throws -> String? {
        do { return try await account.start()?.name } catch {
            let problem = error as? AccountProblem ?? .unexpected
            throw AccountError(problem.advice, startAgain: problem == .keychainUnavailable)
        }
    }

    func offer() async throws -> AccountOffer {
        do {
            let offer = try await account.offer()
            let registration: AccountRegistration =
                switch offer.registration {
                case .open: .open
                case .invite: .invite
                case .closed: .closed
                }
            return AccountOffer(
                methods: offer.methods.map {
                    switch $0 {
                    case .password: .password
                    case .apple: .apple
                    }
                },
                registration: registration)
        } catch AccountProblem.noUsableSignIn {
            return AccountOffer(methods: [], registration: .closed)
        } catch {
            throw AccountError(
                (error as? AccountProblem)?.advice ?? AccountProblem.unexpected.advice)
        }
    }

    func signIn(email: String, password: String) async throws -> AccountStep {
        try await words {
            step(try await account.signIn(email: email, password: Concealed(password)))
        }
    }
    func secondFactor(_ code: String) async throws -> AccountStep {
        try await words { step(try await account.secondFactor(Concealed(code))) }
    }
    func signInThroughWeb() async throws -> AccountStep {
        try await words { .signedIn(name: try await account.signInThroughWeb().name) }
    }
    func register(email: String, password: String) async throws -> AccountStep {
        try await words {
            step(try await account.register(email: email, password: Concealed(password)))
        }
    }
    func resendProof() async throws { try await words { try await account.resendProof() } }
    func checkProof() async throws -> AccountStep {
        try await words { step(try await account.checkProof()) }
    }
    func forgotPassword(email: String) async throws {
        try await words { try await account.forgotPassword(email: email) }
    }
    func signOut() async throws { _ = try await words { try await account.signOut() } }
    func deleteAccount(password: String?) async throws {
        try await words {
            try await account.deleteAccount(password: password.map { Concealed($0) })
        }
    }

    func fetchPolicy() async -> AccountPolicyFetch {
        switch await account.fetchPolicy() {
        case .document, .notChanged, .none: .handed
        case .failed(let reason):
            ServerFetchFailure(rawValue: reason.rawValue).map { .failed($0) } ?? .handed
        case .notSignedIn: .notSignedIn
        }
    }

    func policyAsked() async -> AccountPolicyAsked? {
        guard let asked = await account.policyAsked() else { return nil }
        return AccountPolicyAsked(
            at: EpochMicroseconds(asked.at.timeIntervalSince1970 * 1_000_000),
            failure: asked.failure.flatMap { ServerFetchFailure(rawValue: $0.rawValue) })
    }

    func wake() async { await account.wake() }
}
