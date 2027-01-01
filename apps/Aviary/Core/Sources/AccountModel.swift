import AviaryKit
import Foundation
import Observation
import os

/// A way of signing in that the server offers and the app shows.
public enum AccountMethod: Equatable, Sendable {
    case password
    case apple

    public var title: String {
        switch self {
        case .password: "Sign in"
        case .apple: "Sign in with Apple"
        }
    }
}

/// Who may make an account at the server.
public enum AccountRegistration: String, Equatable, Sendable {
    case open, invite, closed
}

/// What the server offers to somebody who is signed out.
public struct AccountOffer: Equatable, Sendable {
    public let methods: [AccountMethod]
    public let registration: AccountRegistration

    public init(methods: [AccountMethod], registration: AccountRegistration) {
        self.methods = methods
        self.registration = registration
    }
}

public enum AccountStep: Equatable, Sendable {
    case signedIn(name: String)
    case secondFactor
    case proofNeeded
}

public enum AccountPolicyFetch: Equatable, Sendable {
    case handed
    case failed(ServerFetchFailure)
    case notSignedIn
}

/// When the server was last asked for the policy, and why that failed.
public struct AccountPolicyAsked: Equatable, Sendable {
    public let at: EpochMicroseconds
    public let failure: ServerFetchFailure?

    public init(at: EpochMicroseconds, failure: ServerFetchFailure?) {
        self.at = at
        self.failure = failure
    }
}

/// A problem in words for a person.
public struct AccountError: Error, Equatable, Sendable {
    public let message: String
    /// The Keychain did not answer: the start is tried again.
    public let startAgain: Bool
    public init(_ message: String, startAgain: Bool = false) {
        self.message = message
        self.startAgain = startAgain
    }
}

/// A call to the daemon from the account's receiver: `kept` as the daemon says, false on every error
/// and when no answer comes in time, so that the account makes the call again.
public enum DaemonCall {
    public static let limit = Duration.seconds(15)

    public static func kept(
        within limit: Duration = limit, _ call: @escaping @Sendable () async throws -> Bool
    ) async -> Bool {
        await answer(within: limit, call) ?? false
    }

    /// Nil on every error and when no answer comes in time.
    public static func answer<T: Sendable>(
        within limit: Duration = limit, _ call: @escaping @Sendable () async throws -> T
    ) async -> T? {
        let waiting = OSAllocatedUnfairLock<CheckedContinuation<T?, Never>?>(initialState: nil)
        let finish: @Sendable (T?) -> Void = { answer in
            let next = waiting.withLock { waiting in
                defer { waiting = nil }
                return waiting
            }
            next?.resume(returning: answer)
        }
        return await withCheckedContinuation { continuation in
            waiting.withLock { $0 = continuation }
            let asked = Task { finish(try? await call()) }
            Task {
                try? await Task.sleep(for: limit)
                asked.cancel()
                finish(nil)
            }
        }
    }
}

/// The account at one server. Every error is an `AccountError`.
public protocol AccountSession: Sendable {
    /// The name of whoever is signed in now; nil when nobody is.
    func person() async -> String?
    /// Another server: the old session ends and the daemon forgets.
    func change(to server: AccountServerInfo) async
    /// The name of the person of a kept session, or nil.
    func start() async throws -> String?
    func offer() async throws -> AccountOffer
    func signIn(email: String, password: String) async throws -> AccountStep
    func secondFactor(_ code: String) async throws -> AccountStep
    /// The server's page in the system's web session.
    func signInThroughWeb() async throws -> AccountStep
    func register(email: String, password: String) async throws -> AccountStep
    func resendProof() async throws
    func checkProof() async throws -> AccountStep
    func forgotPassword(email: String) async throws
    /// Also tells the daemon to forget.
    func signOut() async throws
    func deleteAccount(password: String?) async throws
    func fetchPolicy() async -> AccountPolicyFetch
    /// Nil when nobody is signed in, or the server was not asked yet.
    func policyAsked() async -> AccountPolicyAsked?
    /// The Mac woke.
    func wake() async
}

/// The server in force, as the daemon tells it.
public struct AccountServerInfo: Equatable, Sendable {
    public let address: String
    public let clientID: String?
    /// `managed`, `person` or `default`.
    public let source: String

    public init(address: String, clientID: String?, source: String) {
        self.address = address
        self.clientID = clientID
        self.source = source
    }

    public var isManaged: Bool { source == "managed" }
}

/// A configuration file as `readConfigFile` answers.
public struct AccountConfigFile: Codable, Sendable, Equatable {
    public var path: String
    public var exists: Bool
    public var text: String
    public var hash: String

    public init(path: String, exists: Bool, text: String, hash: String) {
        self.path = path
        self.exists = exists
        self.text = text
        self.hash = hash
    }
}

public protocol ServerPolicyClient: Sendable {
    func serverPolicy() async throws -> ServerPolicyReply
    func takeServerPolicy(_ request: TakeServerPolicyRequest) async throws -> ServerPolicyReply
    func reportFetchFailure(_ request: ReportFetchFailureRequest) async throws -> ServerPolicyReply
    func forgetServerPolicy() async throws -> ServerPolicyReply
    func readConfig(path: String) async throws -> AccountConfigFile
    func saveConfig(path: String, text: String, baseHash: String) async throws
}

extension LiveDaemonClient: ServerPolicyClient {
    private struct Saved: Decodable { let hash: String }

    public func serverPolicy() async throws -> ServerPolicyReply {
        try await perform { try await $0.serverPolicy() }
    }
    public func takeServerPolicy(_ request: TakeServerPolicyRequest) async throws
        -> ServerPolicyReply
    {
        try await perform(retry: false) { try await $0.takeServerPolicy(request) }
    }
    public func reportFetchFailure(_ request: ReportFetchFailureRequest) async throws
        -> ServerPolicyReply
    {
        try await perform(retry: false) { try await $0.reportFetchFailure(request) }
    }
    public func forgetServerPolicy() async throws -> ServerPolicyReply {
        try await perform(retry: false) { try await $0.forgetServerPolicy() }
    }
    public func readConfig(path: String) async throws -> AccountConfigFile {
        try await perform { try await $0.readConfigFile(path: path) }
    }
    public func saveConfig(path: String, text: String, baseHash: String) async throws {
        let _: Saved = try await perform(retry: false) {
            try await $0.saveConfigFile(path: path, text: text, baseHash: baseHash)
        }
    }
}

/// Writes the `server` block of the person's `config.yaml`; every other line stays.
public enum ServerConfigEdit {
    /// Nil for an address that is not https or a client id of another form.
    public static func apply(_ text: String, address: String, clientID: String) -> String? {
        guard isAddress(address), clientID.isEmpty || isClientID(clientID) else { return nil }
        var lines = (text.isEmpty ? "schema: 1\nkind: Global\n" : text).components(
            separatedBy: "\n")
        if let start = lines.firstIndex(where: { $0.hasPrefix("server:") }) {
            var end = start + 1
            func indented(_ line: String) -> Bool { line.first == " " || line.first == "\t" }
            func blank(_ line: String) -> Bool { line.allSatisfy(\.isWhitespace) }
            // A blank line belongs to the block when an indented line follows it.
            while end < lines.count,
                indented(lines[end])
                    || blank(lines[end])
                        && lines[end...].first(where: { !blank($0) }).map(indented) == true
            {
                end += 1
            }
            lines.removeSubrange(start..<end)
        }
        while lines.last == "" { lines.removeLast() }
        lines += ["server:", "  address: \"\(address)\""]
        if !clientID.isEmpty { lines.append("  clientId: \"\(clientID)\"") }
        return lines.joined(separator: "\n") + "\n"
    }

    static func isAddress(_ address: String) -> Bool {
        guard address.utf8.allSatisfy({ $0 > 0x20 && $0 < 0x7F && $0 != 0x22 && $0 != 0x5C }),
            let parts = URLComponents(string: address), parts.scheme == "https",
            !(parts.host ?? "").isEmpty
        else { return false }
        return parts.user == nil && parts.password == nil && parts.query == nil
            && parts.fragment == nil
    }

    static func isClientID(_ id: String) -> Bool {
        (1...128).contains(id.utf8.count)
            && id.allSatisfy {
                $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-")
            }
    }
}

public enum AccountText {
    /// The most that is shown of one text that came from the server's document.
    public static let mostServerText = 200
    /// The daemon's own texts are only cleaned: a repair command must be shown whole.
    public static let mostOwnText = 1000

    private static let gives =
        "It gives only the settings of the server. Runs, files and keys stay on this Mac."

    public static func about(required: Bool) -> String {
        (required
            ? "Your administrator requires an account on this Mac. " : "An account is optional. ")
            + gives
    }

    /// A notice of the daemon about an administrator's file, in plain words with the path.
    public static func notice(_ notice: String) -> String {
        guard let colon = notice.range(of: ": this "), notice.contains("so it is not the") else {
            return notice
        }
        let path = String(notice[..<colon.lowerBound])
        let why =
            notice.contains("not owned by root")
            ? "its owner is not the administrator (root)"
            : "somebody other than the administrator could change it"
        return "A settings file of an administrator was found and ignored, because \(why).\n\(path)"
    }
    public static let managed = "Set by your administrator"
    public static let changeWarning =
        "Changing the server signs you out and drops the policy of the old server."
    public static let notReady = "This server is not ready for sign-in."
    public static let noUsableSignIn = "This server has no sign-in the app can use."
    public static let changed = "The server changed, so you were signed out."
    public static let signInRequired =
        "Your administrator asks you to sign in before a run can start."
    public static let proof = "Open the link in the mail to prove your address, then continue."
    public static let forgotSent =
        "If the address has an account, a mail with a link is on its way."
    public static let deleteWarning =
        "This deletes your account at the server for good. Runs and files on this Mac stay."
    public static let policyUnreachable = "You are signed in, but the policy cannot be fetched."

    /// Why a fetch failed, in plain words.
    public static func failure(_ reason: ServerFetchFailure) -> String {
        switch reason {
        case .notReachable: "The server cannot be reached."
        case .refusedByServer: "The server does not let your account read the policy."
        case .serverFault: "The server has a fault."
        case .tooLarge: "The policy is larger than 1 MiB, the most Aviary takes."
        case .noDocuments:
            "This server cannot hand out its rules yet. It needs Odin 0.6.0. Sign out to work without "
                + "the account, unless your administrator requires it."
        }
    }

    /// Why nobody can make an account here, or nil where anybody can.
    public static func registration(_ registration: AccountRegistration) -> String? {
        switch registration {
        case .open: nil
        case .invite:
            "This server takes new people by invitation. Open the link of your invitation in a "
                + "browser, then sign in here."
        case .closed: "This server takes no new accounts."
        }
    }
    public static let badAddress =
        "Enter an https address, and a client id of letters, digits, _ and -."

    public static func source(_ source: String) -> String {
        switch source {
        case "managed": managed
        case "person": "Your setting"
        default: "Built into Aviary"
        }
    }

    /// The policy in force, one line for each fact.
    public static func policy(
        _ reply: ServerPolicyReply, closes: Int = 0, asked: EpochMicroseconds? = nil,
        time: (EpochMicroseconds) -> String
    ) -> [String] {
        var lines: [String] = []
        if let id = reply.id, let version = reply.version {
            lines.append("Policy \(id), version \(version)")
            if let server = reply.server {
                lines.append("From \(EventRows.safe(server, limit: mostServerText))")
            }
            if closes > 0 {
                lines.append(closes == 1 ? "It closes 1 setting." : "It closes \(closes) settings.")
            }
        }
        if let fetched = reply.fetchedAt { lines.append("Fetched \(time(fetched))") }
        if reply.offersNone { lines.append("The server holds no policy.") }
        if reply.unreadable { lines.append("The policy cannot be read, so no run starts.") }
        if let refusal = reply.lastRefusal {
            lines.append(
                "The last document was not taken: \(EventRows.safe(refusal, limit: mostServerText))"
            )
        }
        if let failed = reply.lastFailure {
            lines.append("The last fetch failed \(time(failed.at)): \(failure(failed.reason))")
        }
        if let refusal = reply.refusal {
            lines.append(EventRows.safe(refusal, limit: mostOwnText))
        }
        if lines.isEmpty { lines = ["No policy from a server."] }
        if let asked { lines.append("Last asked \(time(asked))") }
        return lines
    }
}

/// The account section and the notices about it.
@MainActor @Observable public final class AccountModel {
    public enum Phase: Equatable, Sendable {
        case loading
        case unavailable(String)
        case serverNotReady
        case noUsableSignIn
        case signedOut
        case signingIn
        case secondFactor
        case proofNeeded
        case signedIn(name: String)
    }

    public private(set) var phase = Phase.loading {
        didSet {
            // A question to delete, and a typed password, never outlive the state they were asked in.
            guard phase != oldValue else { return }
            confirmingDelete = false
            typedPassword = ""
        }
    }
    public var confirmingDelete = false
    public var typedPassword = ""
    public private(set) var methods: [AccountMethod] = []
    /// Closed until the server has said otherwise.
    public private(set) var registration = AccountRegistration.closed
    public private(set) var server: AccountServerInfo?
    public private(set) var reply: ServerPolicyReply?
    /// Signed out because the server changed.
    public private(set) var serverChanged = false
    public private(set) var policyProblem: String?
    /// When the server was last asked for its policy.
    public private(set) var policyAskedAt: EpochMicroseconds?
    public private(set) var errorText: String?
    public private(set) var note: String?
    /// Set by the notice where a run is started: the window shows Settings, Account.
    public var showsAccount = false
    /// Called when the policy of the daemon may have changed.
    @ObservationIgnored public var onPolicyChange: (@MainActor () async -> Void)?

    @ObservationIgnored private let client: any ServerPolicyClient
    @ObservationIgnored private let makeSession: (AccountServerInfo) -> (any AccountSession)?
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let configPath: String
    @ObservationIgnored private var session: (any AccountSession)?
    @ObservationIgnored private let pause: @Sendable (Duration) async throws -> Void
    @ObservationIgnored private var startWaits = Duration.seconds(5)
    @ObservationIgnored private var retry: Task<Void, Never>?
    @ObservationIgnored private var loading = false
    /// What the daemon said when it was last acted on.
    @ObservationIgnored private var seen: (address: String?, clientID: String?, signOut: Bool)?

    private static let addressKey = "account.server.address"
    private static let clientKey = "account.server.clientId"

    public init(
        client: any ServerPolicyClient, configPath: String, defaults: UserDefaults,
        pause: @escaping @Sendable (Duration) async throws -> Void = {
            try await Task.sleep(for: $0)
        },
        makeSession: @escaping (AccountServerInfo) -> (any AccountSession)?
    ) {
        self.pause = pause
        self.client = client
        self.configPath = configPath
        self.defaults = defaults
        self.makeSession = makeSession
    }

    public var needsSignInForRuns: Bool {
        reply?.signInRequired == true && reply?.server == nil && reply?.unreadable != true
    }

    /// At launch and after a change of the server.
    public func load() async {
        retry?.cancel()
        retry = nil
        loading = true
        defer { loading = false }
        errorText = nil
        note = nil
        policyProblem = nil
        policyAskedAt = nil
        do {
            let answer = try await client.serverPolicy()
            reply = answer
            seen = (answer.address, answer.clientId, answer.needsSignOut)
            guard let address = answer.address, let source = answer.addressSource else {
                server = nil
                session = nil
                phase = .unavailable(
                    answer.refusal.map { EventRows.safe($0, limit: AccountText.mostOwnText) }
                        ?? "The server in force cannot be told.")
                return
            }
            let info = AccountServerInfo(
                address: address, clientID: answer.clientId, source: source)
            // One account for the app, so that one order holds for every call to the daemon.
            if session == nil {
                server = answer.needsSignOut ? kept() ?? info : info
                session = server.flatMap(makeSession)
            }
            if info != server { await session?.change(to: info) }
            server = info
            if answer.needsSignOut { await signOutForTheDaemon() }
            await resume()
        } catch {
            phase = .unavailable(Self.words(error))
            startLater()
        }
    }

    /// The server of the last sign-in of this app.
    private func kept() -> AccountServerInfo? {
        defaults.string(forKey: Self.addressKey).map {
            AccountServerInfo(
                address: $0, clientID: defaults.string(forKey: Self.clientKey), source: "person")
        }
    }

    /// The daemon forgot the sign-in: the app ends its own.
    private func signOutForTheDaemon() async {
        serverChanged = true
        try? await session?.signOut()
        forgetKept()
    }

    private func forgetKept() {
        defaults.removeObject(forKey: Self.addressKey)
        defaults.removeObject(forKey: Self.clientKey)
    }

    private func resume() async {
        guard let session else {
            phase = .serverNotReady
            return
        }
        do {
            // Also without a client id: the start without a session tells the daemon to forget.
            let name = try await session.start()
            if server?.clientID == nil {
                phase = .serverNotReady
            } else if let name {
                // The account asks by itself, a moment later.
                await signedIn(name, fetch: false)
            } else {
                await showSignedOut()
            }
            startWaits = .seconds(5)
        } catch {
            phase = .unavailable(Self.words(error))
            if (error as? AccountError)?.startAgain == true { startLater() }
        }
    }

    /// Until a start succeeds there is no fetch of the policy at all.
    private func startLater() {
        let wait = startWaits
        startWaits = min(wait * 2, .seconds(3600))
        let pause = pause
        retry?.cancel()
        retry = Task { [weak self] in
            guard (try? await pause(wait)) != nil, !Task.isCancelled else { return }
            // The load cancels a planned try, which must not be itself.
            self?.retry = nil
            await self?.load()
        }
    }

    private func showSignedOut() async {
        guard let session else { return }
        policyProblem = nil
        policyAskedAt = nil
        do {
            let offer = try await session.offer()
            methods = offer.methods
            registration = offer.registration
            phase = methods.isEmpty ? .noUsableSignIn : .signedOut
        } catch {
            phase = .unavailable(Self.words(error))
        }
    }

    private func signedIn(_ name: String, fetch: Bool = true) async {
        phase = .signedIn(name: name)
        serverChanged = false
        if let server {
            defaults.set(server.address, forKey: Self.addressKey)
            defaults.set(server.clientID, forKey: Self.clientKey)
        }
        if fetch { await refreshPolicy() } else { await policyChanged() }
    }

    /// Fetches the policy and reads what the daemon made of it.
    public func refreshPolicy() async {
        guard let session else { return }
        switch await session.fetchPolicy() {
        case .handed: policyProblem = nil
        case .failed(let reason):
            policyProblem = Self.problem(reason)
        case .notSignedIn:
            // The session ended at the server: the package has told the daemon.
            forgetKept()
            await showSignedOut()
        }
        await policyChanged()
    }

    /// Reads the daemon's answer again; the app's receiver calls it after it handed a document.
    public func policyChanged() async {
        if case .signedIn = phase, let asked = await session?.policyAsked() {
            policyAskedAt = asked.at
            policyProblem = asked.failure.map(Self.problem)
        }
        if let answer = try? await client.serverPolicy() {
            reply = answer
            if let seen, !loading {
                let moved = answer.address != seen.address || answer.clientId != seen.clientID
                let asked = answer.needsSignOut && !seen.signOut
                // Only a change is acted on: a sign-out the daemon keeps asking for does not repeat.
                self.seen?.signOut = answer.needsSignOut
                if moved || asked {
                    await load()
                } else {
                    await checkSession()
                }
            }
        }
        await onPolicyChange?()
    }

    /// The Mac woke: the account asks the server again soon.
    public func wake() async {
        await session?.wake()
    }

    private static func problem(_ reason: ServerFetchFailure) -> String {
        "\(AccountText.policyUnreachable) \(AccountText.failure(reason))"
    }

    /// A session that ended by itself shows as signed out.
    private func checkSession() async {
        guard case .signedIn = phase, let session, await session.person() == nil else { return }
        forgetKept()
        policyProblem = nil
        await showSignedOut()
    }

    private func perform(
        _ body: (any AccountSession) async throws -> AccountStep
    ) async {
        guard let session, phase != .signingIn else { return }
        let before = phase
        errorText = nil
        note = nil
        phase = .signingIn
        do {
            switch try await body(session) {
            case .signedIn(let name): await signedIn(name)
            case .secondFactor: phase = .secondFactor
            case .proofNeeded: phase = .proofNeeded
            }
        } catch {
            phase = before
            errorText = Self.words(error)
        }
    }

    public func signIn(email: String, password: String) async {
        await perform { try await $0.signIn(email: email, password: password) }
    }
    public func signInThroughWeb() async { await perform { try await $0.signInThroughWeb() } }
    public func secondFactor(_ code: String) async {
        await perform { try await $0.secondFactor(code) }
    }
    public func register(email: String, password: String) async {
        await perform { try await $0.register(email: email, password: password) }
    }
    public func checkProof() async { await perform { try await $0.checkProof() } }

    public func resendProof() async {
        await act(note: "The mail was sent again.") { try await $0.resendProof() }
    }
    public func forgotPassword(email: String) async {
        await act(note: AccountText.forgotSent) { try await $0.forgotPassword(email: email) }
    }

    private func act(note done: String, _ body: (any AccountSession) async throws -> Void) async {
        guard let session else { return }
        errorText = nil
        note = nil
        do {
            try await body(session)
            note = done
        } catch {
            errorText = Self.words(error)
        }
    }

    public func cancelSignIn() async {
        errorText = nil
        note = nil
        await showSignedOut()
    }

    public func signOut() async {
        errorText = nil
        do { try await session?.signOut() } catch { errorText = Self.words(error) }
        forgetKept()
        policyProblem = nil
        await showSignedOut()
        await policyChanged()
    }

    public func deleteAccount(password: String) async {
        guard let session else { return }
        errorText = nil
        do {
            try await session.deleteAccount(password: password.isEmpty ? nil : password)
        } catch {
            errorText = Self.words(error)
            return
        }
        forgetKept()
        await showSignedOut()
        await policyChanged()
        note = "Your account was deleted."
    }

    /// Writes the person's server, then signs out of the old one. False when nothing changed.
    @discardableResult public func changeServer(address: String, clientID: String) async -> Bool {
        guard server?.isManaged != true else { return false }
        errorText = nil
        let id = clientID.isEmpty ? nil : clientID
        if address == server?.address, id == server?.clientID { return true }
        var wasSignedIn = false
        if case .signedIn = phase { wasSignedIn = true }
        do {
            let file = try await client.readConfig(path: configPath)
            guard let text = ServerConfigEdit.apply(file.text, address: address, clientID: clientID)
            else {
                errorText = AccountText.badAddress
                return false
            }
            try await client.saveConfig(path: configPath, text: text, baseHash: file.hash)
        } catch {
            errorText = Self.words(error)
            return false
        }
        // The load sees the other server and has the account change to it.
        forgetKept()
        await load()
        serverChanged = wasSignedIn
        await onPolicyChange?()
        return true
    }

    static func words(_ error: any Error) -> String {
        (error as? AccountError)?.message ?? error.localizedDescription
    }
}
