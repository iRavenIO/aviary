import AppKit
import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI
import Testing

private final class StandInDaemon: ServerPolicyClient, @unchecked Sendable {
    var reply = ServerPolicyReply()

    init(source: String, clientID: String?) {
        reply.address = "https://aviary.example.com"
        reply.addressSource = source
        reply.clientId = clientID
    }
    func serverPolicy() async throws -> ServerPolicyReply { reply }
    func takeServerPolicy(_ request: TakeServerPolicyRequest) async throws -> ServerPolicyReply {
        reply
    }
    func reportFetchFailure(_ request: ReportFetchFailureRequest) async throws -> ServerPolicyReply
    { reply }
    func forgetServerPolicy() async throws -> ServerPolicyReply { reply }
    func readConfig(path: String) async throws -> AccountConfigFile {
        AccountConfigFile(path: path, exists: false, text: "", hash: "")
    }
    func saveConfig(path: String, text: String, baseHash: String) async throws {}
}

private struct StandInSession: AccountSession {
    var name: String?
    var offered: [AccountMethod] = [.password, .apple]
    var next = AccountStep.secondFactor
    var hangs = false
    var policy = AccountPolicyFetch.handed

    func change(to server: AccountServerInfo) async {}
    func person() async -> String? { name }
    func start() async throws -> String? { name }
    var registration = AccountRegistration.open
    func offer() async throws -> AccountOffer {
        AccountOffer(methods: offered, registration: registration)
    }
    func signIn(email: String, password: String) async throws -> AccountStep {
        if hangs { try await Task.sleep(for: .seconds(3600)) }
        return next
    }
    func secondFactor(_ code: String) async throws -> AccountStep { next }
    func signInThroughWeb() async throws -> AccountStep { next }
    func register(email: String, password: String) async throws -> AccountStep { .proofNeeded }
    func resendProof() async throws {}
    func checkProof() async throws -> AccountStep { next }
    func forgotPassword(email: String) async throws {}
    func signOut() async throws {}
    func deleteAccount(password: String?) async throws {}
    func fetchPolicy() async -> AccountPolicyFetch { policy }
    func policyAsked() async -> AccountPolicyAsked? {
        var failure: ServerFetchFailure?
        if case .failed(let reason) = policy { failure = reason }
        return AccountPolicyAsked(at: 1_790_000_000_000_000, failure: failure)
    }
    func wake() async {}
}

/// Draws Settings, Account in each state with stand-in values to `.build/shots/account/`, light and
/// dark. A real view in no window, so that fields are drawn. No daemon, network or Keychain.
@MainActor @Suite struct AccountRenderTests {
    private static var directory: URL {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { url.deleteLastPathComponent() }
        return url.appendingPathComponent(".build/shots/account", isDirectory: true)
    }

    enum State: String, CaseIterable {
        case notReady, noSignIn, signedOut, signingIn, secondFactor, proof, signedIn, policyFailed
        case serverChanged, managed, required, ignoredFile, byInvitation, noDocuments
    }

    private func account(_ state: State) async throws -> (AccountModel, UserDefaults) {
        let daemon = StandInDaemon(
            source: state == .managed ? "managed" : "person",
            clientID: state == .notReady ? nil : "cli_standin")
        var session = StandInSession()
        if state == .noSignIn { session.offered = [] }
        if state == .signingIn { session.hangs = true }
        if state == .proof { session.next = .proofNeeded }
        if state == .byInvitation { session.registration = .invite }
        if [.signedIn, .policyFailed, .managed, .ignoredFile, .noDocuments].contains(state) {
            session.name = "Pat Example"
        }
        if state == .noDocuments { session.policy = .failed(.noDocuments) }
        if state == .policyFailed {
            session.policy = .failed(.notReachable)
            daemon.reply.lastFailure = ServerFetchFailureRecord(
                reason: .notReachable, at: 1_790_000_000_000_000)
        }
        if state == .serverChanged { daemon.reply.needsSignOut = true }
        if state == .required { daemon.reply.signInRequired = true }
        if state == .ignoredFile {
            daemon.reply.notices = [
                "/Library/Application Support/Aviary/managed.yaml: this file is ignored: the file is not "
                    + "owned by root, so it is not the administrator's"
            ]
        }
        if state == .signedIn {
            daemon.reply.id = "example-company"
            daemon.reply.version = 4
            daemon.reply.fetchedAt = 1_790_000_000_000_000
        }
        let defaults = MemoryDefaults()
        let made = session
        let model = AccountModel(
            client: daemon, configPath: "/stand-in/config.yaml", defaults: defaults
        ) {
            _ in made
        }
        await model.load()
        if [.signingIn, .secondFactor, .proof].contains(state) {
            let signIn = Task { await model.signIn(email: "pat@example.com", password: "stand-in") }
            if state == .signingIn {
                while model.phase != .signingIn { try await Task.sleep(for: .milliseconds(5)) }
            } else {
                await signIn.value
            }
        }
        return (model, defaults)
    }

    private func draw<V: View>(_ view: V, name: String, scheme: ColorScheme, height: CGFloat) throws
    {
        let file = "account-\(name)"
        let ending = "-\(scheme == .dark ? "dark" : "light").png"
        try RunPicture.write(
            view, name: file, scheme: scheme, size: CGSize(width: 900, height: height))
        let made = ShellRenderTests.renderDirectory.appendingPathComponent(file + ending)
        try FileManager.default.createDirectory(
            at: Self.directory, withIntermediateDirectories: true)
        let kept = Self.directory.appendingPathComponent(name + ending)
        try? FileManager.default.removeItem(at: kept)
        try FileManager.default.moveItem(at: made, to: kept)
    }

    @Test(arguments: State.allCases, [ColorScheme.light, ColorScheme.dark])
    func settings(state: State, scheme: ColorScheme) async throws {
        let (account, defaults) = try await account(state)
        let model = try await PageFixture.emptyModel()
        model.account = account
        let closed = ClosedKeys(
            ConfigKeysReply(rows: [
                ConfigKeyRow(
                    path: "run.network.mode", title: "Network", group: "network", help: "",
                    value: "allowlist", source: .policy, locked: true, policyId: "example-company",
                    policyVersion: 4)
            ]))
        try draw(
            SettingsPage(
                model: model, loginItem: FakeLoginItem(), defaults: defaults, tab: .account
            )
            .environment(\.closedKeys, closed),
            name: state.rawValue, scheme: scheme, height: 900)
    }

    @Test(arguments: [ColorScheme.light, ColorScheme.dark])
    func newRunWithClosedKeysAndARequiredSignIn(scheme: ColorScheme) throws {
        func row(_ path: String, _ value: String) -> ConfigKeyRow {
            ConfigKeyRow(
                path: path, title: path, group: "network", help: "", value: value, source: .policy,
                locked: true, policyId: "example-company", policyVersion: 4)
        }
        let closed = ClosedKeys(
            ConfigKeysReply(rows: [
                row("run.network.mode", "allowlist"), row("run.filesystem.mode", "isolated"),
            ]))
        let sheet = NewRunSheet(
            agents: [], errorText: nil, busy: false, onStart: { _ in }, onCancel: {},
            signInNeeded: true)
        try draw(
            sheet.environment(\.closedKeys, closed), name: "newRun", scheme: scheme, height: 900)
    }
}
