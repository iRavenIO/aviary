import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

/// Answers the three credential calls from memory. No Keychain, no daemon.
final class FakeCredentialsClient: CredentialsClient, @unchecked Sendable {
    private let lock = NSLock()
    var slots: [CredentialSummary] = []
    var failSet: AviaryError?
    var failList = false
    var failRemove = false
    /// Runs inside `setCredential`, to see the model while the call is open.
    var duringSet: (@Sendable () async -> Void)?
    /// Runs inside `listCredentials`, to see a model while the call is open.
    var duringList: (@Sendable () async -> Void)?
    private(set) var listCalls = 0
    private(set) var sets: [(request: SetCredentialRequest, secret: Data)] = []
    private(set) var removed: [String] = []
    /// What `signInWays` answers; nil makes the call fail.
    var waysReply: SignInWaysReply?
    /// What `signInWays` answers for one agent, before `waysReply`.
    var waysByAgent: [String: SignInWaysReply] = [:]
    /// What `signInWays` answers to a request with `link`; nil answers `waysReply`.
    var linkReply: SignInWaysReply?
    /// The error a request with `link` fails with, when set.
    var failLink: AviaryError?
    /// Runs inside a `signInWays` call with `link`, to see the model while the call is open.
    var duringLink: (@Sendable () async -> Void)?
    private(set) var waysRequests: [SignInWaysRequest] = []

    func listCredentials() async throws -> [CredentialSummary] {
        await duringList?()
        return try lock.withLock {
            listCalls += 1
            if failList { throw AviaryError(.internal, message: "List failed.") }
            return slots
        }
    }

    func setCredential(_ request: SetCredentialRequest, secret: Data) async throws
        -> CredentialSummary
    {
        await duringSet?()
        let failure: AviaryError? = lock.withLock {
            sets.append((request, secret))
            return failSet
        }
        if let failure { throw failure }
        let summary = CredentialSummary(
            slot: request.slot, label: request.label, kind: request.kind,
            header: request.header ?? "authorization", formatPrefix: "",
            hosts: request.hosts, placeholderPrefix: "avx_ph_", hasSecret: true,
            createdAt: EpochMicroseconds(1))
        lock.withLock { slots = [summary] }
        return summary
    }

    func removeCredential(_ slot: String) async throws -> CredentialRemoved {
        try lock.withLock {
            if failRemove { throw AviaryError(.notFound, message: "No such slot.") }
            removed.append(slot)
            slots.removeAll { $0.slot == slot }
            return CredentialRemoved(slot: slot)
        }
    }
}

extension FakeCredentialsClient: SignInWaysClient {
    func signInWays(_ request: SignInWaysRequest) async throws -> SignInWaysReply {
        lock.withLock { waysRequests.append(request) }
        if request.link != nil {
            await duringLink?()
            let (failure, answer) = lock.withLock { (failLink, linkReply ?? waysReply) }
            if let failure { throw failure }
            guard let answer else { throw AviaryError(.internal, message: "No ways.") }
            return answer
        }
        guard let reply = lock.withLock({ waysByAgent[request.agentId] ?? waysReply }) else {
            throw AviaryError(.internal, message: "No ways.")
        }
        return reply
    }
}

@MainActor
@Suite("CredentialsModel")
struct CredentialsModelTests {
    nonisolated private static let token = "sk-ant-oat01-SECRET-VALUE"

    /// The two ways of the Claude Code definition, both under the slot `anthropic` here so the
    /// tests of the model's mechanics keep one slot.
    private static let subscriptionWay = SignInWay(
        credential: "anthropic", id: "subscription", title: "Claude subscription",
        setup: .paste, slot: "anthropic", header: "authorization", format: "Bearer {secret}",
        hosts: ["api.anthropic.com"], state: .empty)
    private static let apiKeyWay = SignInWay(
        credential: "anthropic", id: "api-key", title: "Anthropic API key", setup: .paste,
        slot: "anthropic", header: "x-api-key", format: "{secret}",
        hosts: ["api.anthropic.com"], state: .empty)

    @Test func subscriptionSendsTheBearerRequest() async throws {
        let client = FakeCredentialsClient()
        let model = CredentialsModel(client: client)
        model.openWay(Self.subscriptionWay)
        model.secret = Self.token
        await model.save()
        let sent = try #require(client.sets.first)
        #expect(sent.request.slot == "anthropic")
        #expect(sent.request.kind == .header)
        #expect(sent.request.header == "authorization")
        #expect(sent.request.format == "Bearer {secret}")
        #expect(sent.request.hosts == ["api.anthropic.com"])
        #expect(String(decoding: sent.secret, as: UTF8.self) == Self.token)
        #expect(model.way == nil)
    }

    @Test func apiKeySendsTheKeyHeaderRequest() async throws {
        let client = FakeCredentialsClient()
        let model = CredentialsModel(client: client)
        model.openWay(Self.apiKeyWay)
        model.secret = Self.token
        await model.save()
        let sent = try #require(client.sets.first)
        #expect(sent.request.slot == "anthropic")
        #expect(sent.request.header == "x-api-key")
        #expect(sent.request.format == "{secret}")
        #expect(sent.request.hosts == ["api.anthropic.com"])
    }

    @Test func pastedWhitespaceIsTrimmed() async throws {
        let client = FakeCredentialsClient()
        let model = CredentialsModel(client: client)
        model.openWay(Self.apiKeyWay)
        model.secret = "  \(Self.token)\n"
        await model.save()
        #expect(
            String(decoding: try #require(client.sets.first).secret, as: UTF8.self) == Self.token)
    }

    @Test func fieldIsEmptyWhileTheCallRuns() async {
        let client = FakeCredentialsClient()
        let model = CredentialsModel(client: client)
        let box = FieldBox()
        client.duringSet = { box.set(await MainActor.run { model.secret }) }
        model.openWay(Self.subscriptionWay)
        model.secret = Self.token
        await model.save()
        #expect(box.value == "")
        #expect(model.secret.isEmpty)
        #expect(model.errorText == nil)
    }

    @Test func openDuringASaveChangesNothingAndLeavesNoSecret() async {
        let client = FakeCredentialsClient()
        let model = CredentialsModel(client: client)
        let seen = FieldBox()
        client.duringSet = {
            await MainActor.run {
                model.openWay(Self.apiKeyWay)
                model.openWay(nil)
                seen.set(model.way?.id ?? "none")
            }
        }
        model.openWay(Self.subscriptionWay)
        model.secret = Self.token
        await model.save()
        #expect(seen.value == "subscription")
        #expect(client.sets.first?.request.header == "authorization")
        #expect(model.way == nil)
        #expect(model.secret.isEmpty)
    }

    @Test func discardFormClearsTheSecretAndClosesTheForm() {
        let model = CredentialsModel(client: FakeCredentialsClient())
        model.openWay(Self.apiKeyWay)
        model.secret = Self.token
        model.discardForm()
        #expect(model.secret.isEmpty)
        #expect(model.way == nil)
        #expect(model.errorText == nil)
    }

    @Test func secretIsClearedAfterFailureAndNotInTheError() async {
        let client = FakeCredentialsClient()
        client.failSet = AviaryError(
            .internal, message: "Could not store \(Self.token) in the Keychain.")
        let model = CredentialsModel(client: client)
        model.openWay(Self.subscriptionWay)
        model.secret = Self.token
        await model.save()
        #expect(model.secret.isEmpty)
        let text = model.errorText ?? ""
        #expect(!text.isEmpty)
        // Bools, so a failure prints no text that could hold the secret.
        let leaked = text.contains(Self.token) || text.contains("SECRET-VALUE")
        #expect(!leaked)
        #expect(model.way?.id == "subscription")
        #expect(!model.isBusy)
    }

    @Test func foreignErrorGetsAFixedSentence() async {
        struct Odd: Error, CustomStringConvertible {
            var description: String { "leaks \(CredentialsModelTests.token)" }
        }
        let text = CredentialsModel.sentence(Odd(), redacting: Self.token)
        #expect(!text.contains(Self.token))
        #expect(text.hasSuffix("."))
    }

    @Test func emptySecretIsRefusedWithoutACall() async {
        let client = FakeCredentialsClient()
        let model = CredentialsModel(client: client)
        model.openWay(Self.subscriptionWay)
        model.secret = "  \n "
        await model.save()
        #expect(client.sets.isEmpty)
        #expect(model.errorText != nil)
        #expect(model.secret.isEmpty)
    }

    @Test func successRefreshesTheList() async {
        let client = FakeCredentialsClient()
        let model = CredentialsModel(client: client)
        model.openWay(Self.subscriptionWay)
        model.secret = Self.token
        await model.save()
        #expect(client.listCalls == 1)
        #expect(model.credentials.map(\.slot) == ["anthropic"])
        #expect(model.credentials.first?.hasSecret == true)
    }

    @Test func removeAsksOnceThenRemoves() async {
        let client = FakeCredentialsClient()
        let model = CredentialsModel(client: client)
        model.openWay(Self.apiKeyWay)
        model.secret = Self.token
        await model.save()
        await model.confirmRemove()
        #expect(client.removed.isEmpty)  // nothing asked yet
        model.askRemove("anthropic")
        #expect(model.pendingRemoval == "anthropic")
        await model.confirmRemove()
        #expect(client.removed == ["anthropic"])
        #expect(model.credentials.isEmpty)
        #expect(model.pendingRemoval == nil)
    }

    @Test func cancelledRemovalCallsNothing() async {
        let client = FakeCredentialsClient()
        let model = CredentialsModel(client: client)
        model.askRemove("anthropic")
        model.cancelRemove()
        await model.confirmRemove()
        #expect(client.removed.isEmpty)
    }

    @Test func listFailureShowsOneSentence() async {
        let client = FakeCredentialsClient()
        client.failList = true
        let model = CredentialsModel(client: client)
        await model.refresh()
        #expect(model.errorText == "List failed.")
    }

    @Test func closingTheFormClearsTheField() {
        let model = CredentialsModel(client: FakeCredentialsClient())
        model.openWay(Self.apiKeyWay)
        model.secret = Self.token
        model.openWay(nil)
        #expect(model.secret.isEmpty)
        #expect(model.way == nil)
    }

    // MARK: The link to this Mac's sign-in (premium plan A4b)

    private static let note = "Open Claude Code on this Mac once, then try again."

    private static func macWay(
        _ state: SignInWayState = .empty, note: String? = nil
    ) -> SignInWay {
        SignInWay(
            credential: "anthropic", id: "claude-code-mac", title: "Claude Code on this Mac",
            setup: .hostKeychain(service: "Claude Code-credentials", tokenPrefix: "sk-ant-oat01-"),
            slot: "anthropic-claude-code-mac", header: "authorization",
            format: "Bearer {secret}", hosts: ["api.anthropic.com"], state: state, note: note)
    }

    @Test func linkSendsTheWayIdAndTakesTheReply() async {
        let client = FakeCredentialsClient()
        client.waysReply = SignInWaysReply(ways: [Self.macWay()])
        client.linkReply = SignInWaysReply(
            ways: [Self.macWay(.stored)], current: "claude-code-mac")
        let model = CredentialsModel(client: client)
        await model.refresh()
        await model.link(Self.macWay())
        #expect(
            client.waysRequests.last
                == SignInWaysRequest(agentId: "claude-code", link: "claude-code-mac"))
        #expect(model.ways.first?.state == .stored)
        #expect(model.currentWayId == "claude-code-mac")
        #expect(model.note(of: "claude-code-mac") == nil)
        #expect(model.errorText == nil)
        #expect(!model.isBusy)
        #expect(model.linkingWayId == nil)
        // No secret is sent for this way.
        #expect(client.sets.isEmpty)
    }

    @Test func aNoteFromTheDaemonIsShown() async {
        let client = FakeCredentialsClient()
        client.linkReply = SignInWaysReply(ways: [Self.macWay(.empty, note: Self.note)])
        let model = CredentialsModel(client: client)
        await model.link(Self.macWay())
        #expect(model.note(of: "claude-code-mac") == Self.note)
        #expect(model.ways.first?.state == .empty)
        #expect(model.errorText == nil)
    }

    @Test func aThrownErrorIsShownAsItsMessage() async {
        let client = FakeCredentialsClient()
        client.waysReply = SignInWaysReply(ways: [Self.macWay()])
        client.failLink = AviaryError(.internal, message: "The link could not be made.")
        let model = CredentialsModel(client: client)
        await model.link(Self.macWay())
        #expect(model.errorText == "The link could not be made.")
        #expect(!model.isBusy)
        #expect(model.linkingWayId == nil)
    }

    @Test func aThrownNoteIsShownOnceInTheRow() async {
        let client = FakeCredentialsClient()
        client.waysReply = SignInWaysReply(ways: [Self.macWay(.empty, note: Self.note)])
        client.failLink = AviaryError(.internal, message: Self.note)
        let model = CredentialsModel(client: client)
        await model.link(Self.macWay())
        #expect(model.note(of: "claude-code-mac") == Self.note)
        #expect(model.errorText == nil)
    }

    @Test func aSecondTapWhileBusyDoesNothing() async {
        let client = FakeCredentialsClient()
        client.linkReply = SignInWaysReply(ways: [Self.macWay(.stored)])
        let model = CredentialsModel(client: client)
        let seen = FieldBox()
        client.duringLink = {
            await MainActor.run { seen.set(model.linkingWayId ?? "none") }
            await model.link(Self.macWay())
        }
        await model.link(Self.macWay())
        #expect(seen.value == "claude-code-mac")
        #expect(client.waysRequests.filter { $0.link != nil }.count == 1)
    }

    @Test func aWayThatIsNotALinkIsNotSent() async {
        let client = FakeCredentialsClient()
        client.waysReply = SignInWaysReply(ways: [Self.subscriptionWay])
        let model = CredentialsModel(client: client)
        await model.link(Self.subscriptionWay)
        #expect(client.waysRequests.isEmpty)
    }

    // MARK: The result line (premium plan ruling G9)

    /// Whether any text the model shows holds the secret or a part of it. A Bool, so a failed
    /// expectation prints no secret.
    private static func leaks(_ model: CredentialsModel) -> Bool {
        let texts = [model.successText, model.errorText, model.secret].compactMap { $0 }
        return texts.contains { $0.contains(token) || $0.contains("SECRET-VALUE") }
    }

    @Test func aSaveThatWorksSaysSoWithoutTheSecret() async {
        let client = FakeCredentialsClient()
        let model = CredentialsModel(client: client)
        model.openWay(Self.subscriptionWay)
        model.secret = Self.token
        await model.save()
        // Compared as a Bool, so a failure prints no text that could hold the secret.
        let saysStored = model.successText == "Claude subscription is stored."
        #expect(saysStored)
        #expect(model.errorText == nil)
        let leaked = Self.leaks(model)
        #expect(!leaked)
    }

    @Test func aSaveThatFailsShowsAFailureWithoutTheSecret() async {
        let client = FakeCredentialsClient()
        client.failSet = AviaryError(
            .internal, message: "Could not store \(Self.token) in the Keychain.")
        let model = CredentialsModel(client: client)
        model.openWay(Self.subscriptionWay)
        model.secret = "  \(Self.token)\n"
        await model.save()
        #expect(model.successText == nil)
        #expect(model.errorText != nil)
        #expect(model.errorTone == .failure)
        let leaked = Self.leaks(model)
        #expect(!leaked)
    }

    @Test func aFoundTokenThatFailsLeavesNoSecretInAnyText() async {
        let client = FakeCredentialsClient()
        client.failSet = AviaryError(.internal, message: "Bad token \(Self.token).")
        let model = CredentialsModel(client: client)
        var bytes = Data(Self.token.utf8)
        let returned = await model.storeToken(&bytes, for: Self.subscriptionWay) ?? ""
        #expect(bytes.isEmpty)
        #expect(model.errorTone == .failure)
        #expect(model.successText == nil)
        let leaked = Self.leaks(model) || returned.contains(Self.token)
        #expect(!leaked)
    }

    @Test func anEmptyFieldIsANoticeNotAFailure() async {
        let model = CredentialsModel(client: FakeCredentialsClient())
        model.openWay(Self.subscriptionWay)
        model.secret = " "
        await model.save()
        #expect(model.errorText == "Type the secret first. Nothing was stored.")
        #expect(model.errorTone == .notice)
        #expect(model.successText == nil)
    }

    @Test func aNewActionOrFormClearsTheSuccess() async {
        let client = FakeCredentialsClient()
        let model = CredentialsModel(client: client)
        model.openWay(Self.apiKeyWay)
        model.secret = Self.token
        await model.save()
        #expect(model.successText != nil)
        model.openWay(Self.apiKeyWay)
        #expect(model.successText == nil)
        model.secret = Self.token
        await model.save()
        client.failSet = AviaryError(.internal, message: "No room.")
        model.openWay(Self.apiKeyWay)
        model.secret = Self.token
        await model.save()
        #expect(model.successText == nil)
        #expect(model.errorText == "No room.")
    }

    @Test func aRemovalSaysWhatWasRemoved() async {
        let client = FakeCredentialsClient()
        let model = CredentialsModel(client: client)
        var stored = Self.apiKeyWay
        stored.state = .stored
        model.askRemove(way: stored)
        await model.confirmRemove()
        #expect(model.successText == "Anthropic API key is removed.")
        model.askRemove("other")
        await model.confirmRemove()
        #expect(model.successText == "The secret in other is removed.")
        client.failRemove = true
        model.askRemove("anthropic")
        await model.confirmRemove()
        #expect(model.successText == nil)
        #expect(model.errorText == "No such slot.")
        #expect(model.errorTone == .failure)
    }

    @Test func aLinkSaysSoOnlyWhenTheReadWorked() async {
        let client = FakeCredentialsClient()
        client.linkReply = SignInWaysReply(ways: [Self.macWay(.stored)])
        let model = CredentialsModel(client: client)
        await model.link(Self.macWay())
        #expect(model.successText == "Claude Code on this Mac is linked.")

        client.linkReply = SignInWaysReply(ways: [Self.macWay(.empty, note: Self.note)])
        await model.link(Self.macWay())
        #expect(model.successText == nil)
        #expect(model.errorText == nil)

        client.waysReply = SignInWaysReply(ways: [Self.macWay()])
        client.failLink = AviaryError(.internal, message: "The link could not be made.")
        await model.link(Self.macWay())
        #expect(model.successText == nil)
        #expect(model.errorTone == .failure)
    }

    @Test func wipeEmptiesTheBytes() {
        var data = Data(Self.token.utf8)
        CredentialsModel.wipe(&data)
        #expect(data.isEmpty)
    }

    @Test func theDefaultAgentComesFromTheCatalogAndTheChoice() {
        // The test run has no bundled definitions, so the catalog's default agent is listed.
        #expect(CredentialsModel(client: nil).agentId == SetupModel.agentId)
        let name = "aviary.test.credentials.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let agents = [
            SetupAgent(id: "claude-code", title: "Claude Code", slots: ["anthropic"]),
            SetupAgent(id: "codex", title: "Codex", slots: ["openai"]),
        ]
        #expect(SetupModel.defaultAgentId(defaults: defaults, agents: agents) == "claude-code")
        defaults.set("codex", forKey: SetupModel.chosenAgentKey)
        let chosen = SetupModel.defaultAgentId(defaults: defaults, agents: agents)
        #expect(CredentialsModel(client: nil, agentId: chosen).agentId == "codex")
    }
}

private final class FieldBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: String?
    var value: String? { lock.withLock { stored } }
    func set(_ new: String) { lock.withLock { stored = new } }
}

@MainActor
@Suite("CredentialsGroups")
struct CredentialsGroupsTests {
    private let claude = SetupAgent(id: "claude-code", title: "Claude Code", slots: ["anthropic"])
    private let codex = SetupAgent(id: "codex", title: "Codex", slots: ["openai"])

    private func reply(stored: Bool) -> SignInWaysReply {
        SignInWaysReply(
            ways: [
                SignInWay(
                    credential: "x", id: "api-key", title: "API key", setup: .paste, slot: "x",
                    header: "x-api-key", format: "{secret}", hosts: ["api.example.com"],
                    state: stored ? .stored : .empty)
            ], current: stored ? "api-key" : nil)
    }

    @Test func oneModelPerAgentInCatalogOrder() {
        let groups = CredentialsGroups(client: FakeCredentialsClient(), agents: [codex, claude])
        #expect(groups.groups.map(\.id) == ["codex", "claude-code"])
        #expect(groups.groups.map(\.model.agentId) == ["codex", "claude-code"])
        #expect(groups.groups.map(\.agent.title) == ["Codex", "Claude Code"])
    }

    @Test func aCatalogReadFailureGivesTheDefaultAgent() {
        let empty = CredentialsGroups(client: nil, agents: [])
        #expect(empty.groups.map(\.id) == [SetupModel.agentId])
        let unread = CredentialsGroups(
            client: nil, agents: SetupModel.builtInAgents(folder: nil))
        #expect(unread.groups.map(\.id) == [SetupModel.agentId])
    }

    @Test func groupsWithoutAStoredWayStartOpenOnceAfterTheFirstRead() async {
        let client = FakeCredentialsClient()
        client.waysByAgent = ["claude-code": reply(stored: true), "codex": reply(stored: false)]
        let groups = CredentialsGroups(client: client, agents: [claude, codex])
        #expect(!groups.settled)
        #expect(!groups.isOpen("codex"))
        await groups.refresh()
        #expect(groups.settled)
        #expect(groups.isOpen("codex"))
        #expect(!groups.isOpen("claude-code"))
        #expect(groups.group("claude-code")?.model.isConnected == true)
        // The person's open state is kept on a later read.
        groups.setOpen("codex", false)
        groups.setOpen("claude-code", true)
        groups.setOpen("gone", true)
        client.waysByAgent["claude-code"] = reply(stored: false)
        await groups.refresh()
        #expect(!groups.isOpen("codex"))
        #expect(groups.isOpen("claude-code"))
        #expect(!groups.isOpen("gone"))
    }

    @Test func withoutADaemonEveryGroupStartsOpen() async {
        let groups = CredentialsGroups(client: nil, agents: [claude, codex])
        await groups.refresh()
        #expect(groups.openIds == ["claude-code", "codex"])
    }

    @Test func disconnectAsksFirstThenRemovesTheCurrentWay() async {
        let client = FakeCredentialsClient()
        client.waysReply = reply(stored: true)
        let model = CredentialsModel(client: client, agentId: "codex")
        #expect(!model.askDisconnect())
        await model.refresh()
        #expect(model.isConnected)
        #expect(model.askDisconnect())
        #expect(model.pendingRemoval == "x")
        #expect(client.removed.isEmpty)
        model.cancelRemove()
        #expect(client.removed.isEmpty)
        #expect(model.askDisconnect())
        client.waysReply = reply(stored: false)
        await model.confirmRemove()
        #expect(client.removed == ["x"])
        #expect(!model.isConnected)
        #expect(!model.askDisconnect())
    }
}
