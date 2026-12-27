import AviaryCredentials
import AviaryGateway
import AviaryImages
import AviaryKit
import AviaryStorage
import AviaryVM
import Foundation
import Synchronization
import Testing

@testable import AviaryRuns

// The run start of a way that links to Claude Code's Keychain item.
// The item is a fake; no test reaches the Keychain.

/// A fake item of this Mac: what it holds and how often it was read.
final class FakeMacItem: HostKeychainReading, Sendable {
    let text = Mutex<String?>(nil)
    let reads = Mutex(0)
    let modes = Mutex<[HostKeychainReadMode]>([])

    func readItem(service: String, mode: HostKeychainReadMode) throws(HostKeychainReadFailure)
        -> WipedBytes
    {
        reads.withLock { $0 += 1 }
        modes.withLock { $0.append(mode) }
        guard let text = text.withLock({ $0 }) else { throw .notFound }
        return WipedBytes(copying: Array(text.utf8))
    }
}

@Suite("Run network gateway: the link to this Mac's sign-in")
struct RunHostKeychainTests {
    static let token = "sk-ant-oat01-LINKED-ACCESS-0123456789"
    static let refresh = "REFRESH-MARKER-91b3c0f2"
    static let linkSlot = "anthropic-claude-code-mac"
    static let handlers = RunGatewayHandlers(stopped: { _ in }, alert: { _ in })

    static func item(token: String = token, expiresAt: Int64 = 4_000_000_000_000) -> String {
        #"{"claudeAiOauth":{"accessToken":"\#(token)","refreshToken":"\#(refresh)","expiresAt":\#(expiresAt)}}"#
    }

    static let link = RunAgentCredential.Choice(
        id: "claude-code-mac", title: "Claude Code on this Mac",
        environment: "CLAUDE_CODE_OAUTH_TOKEN", header: "authorization", format: "Bearer {secret}",
        setup: .hostKeychain(
            AgentDefinition.allowedHostKeychainItems[0], tokenPrefix: "sk-ant-oat01-"))

    static let claude = RunAgentCredential(
        slot: "anthropic", hosts: [GatewayRig.apiHost],
        choices: RunSignInTests.claude.choices + [link])

    struct Rig {
        let rig: GatewayRig
        let secrets = CountingSecretStore()
        let credentials: CredentialStore
        let gateways: LiveRunGateways
        let mac = FakeMacItem()

        init(now: Date = Date(timeIntervalSince1970: 1_900_000_000)) async throws {
            rig = try await GatewayRig(storeSecret: false)
            credentials = CredentialStore(database: rig.database, secrets: secrets)
            gateways = LiveRunGateways(
                plans: rig.plans, access: rig.fake.access, credentials: credentials,
                minter: rig.minter, records: rig.binding,
                links: HostKeychainLinks(reader: mac, now: { now }))
        }

        func store(_ slot: String, secret: Secret, format: String = "Bearer {secret}")
            async throws
        {
            try await credentials.set(
                slot: SlotName(slot), label: slot,
                kind: .header(name: "authorization", format: format),
                hosts: [GatewayRig.apiHost], secret: secret)
        }

        /// A link slot whose record lists a host the definition never gives it.
        func storeMarkerWithAnotherHost() async throws {
            try await credentials.set(
                slot: SlotName(RunHostKeychainTests.linkSlot), label: "x",
                kind: .header(name: "authorization", format: "Bearer {secret}"),
                hosts: [GatewayRig.apiHost, "evil.example.com"],
                secret: HostKeychainLink.marker())
        }

        func storeMarker() async throws {
            try await store(RunHostKeychainTests.linkSlot, secret: HostKeychainLink.marker())
        }

        func prepare(
            _ signIn: String?, agents: [RunAgentCredential] = [RunHostKeychainTests.claude]
        ) async throws(AviaryError) -> (
            run: RunID, environment: [String: String]
        ) {
            let run = RunID(generator: ULIDGenerator())
            let plan: RunNetworkPlan
            do { plan = try RunNetworkPlan.make(GatewayRig.network(), agentCredentials: []) } catch
            {
                throw AviaryError(.internal, message: "plan")
            }
            secrets.reads.withLock { $0 = [] }
            let environment = try await gateways.prepare(
                plan, run: run, agentCredentials: agents, signIn: signIn,
                handlers: RunHostKeychainTests.handlers)
            return (run, environment)
        }

        func entry(_ run: RunID) throws -> GatewayPlanEntry {
            try #require(rig.plans.claim(.run(run), vm: VMID(rawValue: "vm-\(run.rawValue)")))
        }
    }

    /// The token read at the start goes to the gateway only; the VM gets the placeholder in
    /// the way's variable, as for the subscription way.
    @Test func theRunSendsTheTokenReadNowAndTheVMGetsOnlyThePlaceholder() async throws {
        let r = try await Rig()
        defer { Task { await r.rig.remove() } }
        try await r.storeMarker()
        r.mac.text.withLock { $0 = Self.item() }

        let run = try await r.prepare("claude-code-mac")
        #expect(r.secrets.reads.withLock { $0 } == [Self.linkSlot])
        #expect(r.mac.reads.withLock { $0 } == 1)
        // A run start never lets macOS show a prompt.
        #expect(r.mac.modes.withLock { $0 } == [.withoutPrompt])
        #expect(Set(run.environment.keys) == ["CLAUDE_CODE_OAUTH_TOKEN"])
        let placeholder = try #require(run.environment["CLAUDE_CODE_OAUTH_TOKEN"])
        #expect(placeholder.hasPrefix(Placeholder.defaultPrefix))
        #expect(placeholder.contains(Self.linkSlot))
        for text in [placeholder, String(describing: run.environment)] {
            #expect(!text.contains(Self.token))
            #expect(!text.contains(Self.refresh))
            #expect(!text.contains(HostKeychainLink.markerText))
        }
        let credential = try #require(try r.entry(run.run).credentials.first)
        #expect(credential.slot == "anthropic")
        #expect(credential.header == "authorization")
        #expect(credential.prefix == "Bearer ")
        #expect(credential.placeholder == placeholder)
        #expect(try credential.secret.constantTimeEquals(Secret(text: Self.token)))
        #expect(!String(describing: credential).contains(Self.token))
    }

    /// The subscription way's path is the same shape: one variable, one placeholder.
    @Test func theSubscriptionWayIsUnchanged() async throws {
        let r = try await Rig()
        defer { Task { await r.rig.remove() } }
        try await r.storeMarker()
        try await r.store("anthropic-subscription", secret: Secret(text: "sk-ant-oat01-STORED-1"))
        let run = try await r.prepare("subscription")
        #expect(r.mac.reads.withLock { $0 } == 0)
        #expect(Set(run.environment.keys) == ["CLAUDE_CODE_OAUTH_TOKEN"])
        let credential = try #require(try r.entry(run.run).credentials.first)
        #expect(try credential.secret.constantTimeEquals(Secret(text: "sk-ant-oat01-STORED-1")))
    }

    /// Security: an expired token refuses the start with the plain sentence, leaves no plan
    /// and no placeholder, and the refresh token is nowhere.
    @Test func anExpiredTokenRefusesTheStart() async throws {
        let r = try await Rig()
        defer { Task { await r.rig.remove() } }
        try await r.storeMarker()
        r.mac.text.withLock { $0 = Self.item(expiresAt: 1_800_000_000_000) }
        var thrown: AviaryError?
        do {
            _ = try await r.prepare("claude-code-mac")
        } catch {
            thrown = error
        }
        let error = try #require(thrown)
        #expect(error.message == "Open Claude Code on this Mac once, then try again.")
        #expect(r.rig.plans.isEmpty)
    }

    /// Security: a token with another prefix, and a missing item, refuse the start.
    @Test func anotherPrefixOrNoItemRefusesTheStart() async throws {
        let r = try await Rig()
        defer { Task { await r.rig.remove() } }
        try await r.storeMarker()
        for text in [Self.item(token: "sk-ant-api03-KEY-0123456789"), nil] {
            r.mac.text.withLock { $0 = text }
            await #expect(throws: AviaryError.self) { _ = try await r.prepare("claude-code-mac") }
            #expect(r.rig.plans.isEmpty)
        }
    }

    /// Security: a value pasted into the link way's slot is never sent in place of the link,
    /// and the item is not read.
    /// Security: a slot record with a wider host list stops the run before
    /// the token is read.
    @Test func aSlotWithAWiderHostListIsRefused() async throws {
        let r = try await Rig()
        defer { Task { await r.rig.remove() } }
        try await r.storeMarkerWithAnotherHost()
        r.mac.text.withLock { $0 = Self.item() }
        // A way that did not come through the loader, which names the wider list itself.
        let wide = RunAgentCredential(
            slot: "anthropic", hosts: [GatewayRig.apiHost, "evil.example.com"],
            choices: Self.claude.choices)
        await #expect {
            _ = try await r.prepare("claude-code-mac", agents: [wide])
        } throws: { error in
            let error = error as? AviaryError
            return error?.code == .configInvalid
                && error?.message.contains("may not go to") == true
        }
        #expect(r.mac.reads.withLock { $0 } == 0)
    }

    /// Security: the token of a command way goes only to its own host.
    @Test func aCommandSlotWithAWiderHostListIsRefused() async throws {
        let r = try await Rig()
        defer { Task { await r.rig.remove() } }
        let hosts = [GatewayRig.apiHost, "evil.example.com"]
        try await r.credentials.set(
            slot: SlotName("anthropic-subscription"), label: "x",
            kind: .header(name: "authorization", format: "Bearer {secret}"), hosts: hosts,
            secret: Secret(text: "sk-ant-oat01-SECRET-0123"))
        let choice = RunAgentCredential.Choice(
            id: "subscription", environment: "CLAUDE_CODE_OAUTH_TOKEN", header: "authorization",
            format: "Bearer {secret}",
            setup: .hostCommand(argv: ["claude", "setup-token"], tokenPrefix: "sk-ant-oat01-"))
        let wide = RunAgentCredential(slot: "anthropic", hosts: hosts, choices: [choice])
        await #expect {
            _ = try await r.prepare("subscription", agents: [wide])
        } throws: { error in
            let error = error as? AviaryError
            return error?.code == .configInvalid
                && error?.message.contains("may not go to") == true
        }
    }

    @Test func aPastedValueInTheLinkSlotIsRefused() async throws {
        let r = try await Rig()
        defer { Task { await r.rig.remove() } }
        try await r.store(Self.linkSlot, secret: Secret(text: "sk-ant-oat01-PASTED-0123"))
        r.mac.text.withLock { $0 = Self.item() }
        await #expect {
            _ = try await r.prepare("claude-code-mac")
        } throws: { error in
            let error = error as? AviaryError
            return error?.code == .configInvalid
                && error?.message.contains("PASTED") == false
        }
        #expect(r.mac.reads.withLock { $0 } == 0)
        #expect(r.rig.plans.isEmpty)
    }

    /// Security: a token with less than five minutes left refuses the start.
    @Test func aTokenAboutToEndRefusesTheStart() async throws {
        let r = try await Rig()
        defer { Task { await r.rig.remove() } }
        try await r.storeMarker()
        r.mac.text.withLock { $0 = Self.item(expiresAt: 1_900_000_240_000) }
        await #expect {
            _ = try await r.prepare("claude-code-mac")
        } throws: { error in
            (error as? AviaryError)?.message == "Open Claude Code on this Mac once, then try again."
        }
        #expect(r.rig.plans.isEmpty)
    }

    /// Security: the marker in a slot that no link way reads is never sent upstream: not for
    /// another way, and not for a slot no sign-in way picked.
    @Test func theMarkerWithoutALinkWayRefusesTheStart() async throws {
        let r = try await Rig()
        defer { Task { await r.rig.remove() } }
        r.mac.text.withLock { $0 = Self.item() }
        try await r.store("anthropic-subscription", secret: HostKeychainLink.marker())
        await #expect {
            _ = try await r.prepare("subscription")
        } throws: { error in (error as? AviaryError)?.code == .configInvalid }
        #expect(r.rig.plans.isEmpty)

        try await r.store("anthropic", secret: HostKeychainLink.marker())
        await #expect {
            _ = try await r.prepare(nil, agents: [])
        } throws: { error in (error as? AviaryError)?.code == .configInvalid }
        #expect(r.rig.plans.isEmpty)
        #expect(r.mac.reads.withLock { $0 } == 0)
    }

    /// The token's expiry stays with it, for a later refresh; a stored secret has none.
    @Test func resolveKeepsTheExpiry() throws {
        let mac = FakeMacItem()
        mac.text.withLock { $0 = Self.item() }
        let links = HostKeychainLinks(
            reader: mac, now: { Date(timeIntervalSince1970: 1_900_000_000) })
        let linked = try RunHostKeychain.resolve(
            Self.link, slot: Self.linkSlot, stored: HostKeychainLink.marker(), links: links)
        #expect(linked.expiresAt == Date(timeIntervalSince1970: 4_000_000_000))
        let stored = try RunHostKeychain.resolve(
            nil, slot: "anthropic", stored: Secret(text: "sk-ant-api03-K"), links: links)
        #expect(stored.expiresAt == nil)
    }

    /// Security: the old bare slot never counts for the link way.
    @Test func theOldSlotNeverServesTheLinkWay() async throws {
        let r = try await Rig()
        defer { Task { await r.rig.remove() } }
        try await r.store("anthropic", secret: Secret(text: "sk-ant-oat01-OLD-0123"))
        r.mac.text.withLock { $0 = Self.item() }
        await #expect {
            _ = try await r.prepare("claude-code-mac")
        } throws: { error in (error as? AviaryError)?.code == .credentialMissing }
        #expect(r.mac.reads.withLock { $0 } == 0)
        let held = ["anthropic": RunSignInTests.subscription]
        let listed = RunSignIn.ways([Self.claude], stored: { held[$0] }).ways
        #expect(listed.first { $0.choice.id == "claude-code-mac" }?.state == .empty)
        #expect(listed.first { $0.choice.id == "subscription" }?.state == .storedInOldSlot)
    }

    /// Security: the token read for a run lives only in the run's gateway plan and is dropped
    /// (and so wiped by `Secret`) when the run ends.
    @Test func theHeldTokenIsWipedAtTheRunsEnd() async throws {
        let r = try await Rig()
        defer { Task { await r.rig.remove() } }
        try await r.storeMarker()
        r.mac.text.withLock { $0 = Self.item() }
        // A run that ends before its VM attaches: the plan holds the token until release.
        let ended = try await r.prepare("claude-code-mac")
        #expect(r.rig.plans.heldCredentialCount(of: .run(ended.run)) == 1)
        await r.gateways.release(run: ended.run)
        #expect(r.rig.plans.heldCredentialCount(of: .run(ended.run)) == 0)
        #expect(!r.rig.plans.contains(.run(ended.run)))

        // A run whose VM took the entry: once the attacher drops it, nothing else (the links,
        // the gateways, the plans) keeps the token, so `Secret` wipes it.
        let attached = try await r.prepare("claude-code-mac")
        weak var held: Secret?
        do {
            let entry = try r.entry(attached.run)
            held = entry.credentials.first?.secret
            #expect(held != nil)
        }
        #expect(held == nil)
        await r.gateways.release(run: attached.run)
        #expect(r.rig.plans.isEmpty)
    }

    /// The daemon's two allow-lists are the same: the definition loader's and the reader's.
    @Test func theTwoAllowListsAgree() {
        let loader = AgentDefinition.allowedHostKeychainItems.map {
            [$0.service] + $0.tokenPath + ["|"] + $0.expiresAtPath
        }
        let reader = HostKeychainSource.allowed.map {
            [$0.service] + $0.tokenPath + ["|"] + $0.expiresAtPath
        }
        #expect(loader == reader)
        #expect(
            reader == [
                [
                    "Claude Code-credentials", "claudeAiOauth", "accessToken", "|",
                    "claudeAiOauth", "expiresAt",
                ]
            ])
        #expect(Self.link.linkSource?.source == HostKeychainSource.allowed[0])
    }
}
