import AviaryKit
import Foundation
import Synchronization
import Testing

@testable import AviaryRuns

// Wave 14, rulings N5 to N8: the slot of a run's sign-in way.

@Suite("Run sign-in way")
struct RunSignInTests {
    static let host = "api.anthropic.com"
    static let apiKey = RunSignIn.Stored(header: "x-api-key", format: "{secret}", hosts: [host])
    static let subscription = RunSignIn.Stored(
        header: "authorization", format: "Bearer {secret}", hosts: [host])

    static let claude = RunAgentCredential(
        slot: "anthropic", hosts: [host],
        choices: [
            .init(
                id: "api-key", title: "API key", environment: "ANTHROPIC_API_KEY",
                header: "x-api-key", format: "{secret}"),
            .init(
                id: "subscription", title: "Claude subscription",
                environment: "CLAUDE_CODE_OAUTH_TOKEN", header: "authorization",
                format: "Bearer {secret}"),
        ])

    /// The store as a table, counting each lookup by slot name.
    final class Store: Sendable {
        let held: [String: RunSignIn.Stored]
        let asked = Mutex<[String]>([])
        init(_ held: [String: RunSignIn.Stored]) { self.held = held }
        func lookup(_ slot: String) -> RunSignIn.Stored? {
            asked.withLock { $0.append(slot) }
            return held[slot]
        }
    }

    func pick(_ wanted: String?, _ held: [String: RunSignIn.Stored]) throws(AviaryError)
        -> RunSignIn.Pick
    {
        let store = Store(held)
        return try RunSignIn.pick(Self.claude, wanted: wanted, stored: store.lookup)
    }

    func refusal(_ wanted: String?, _ held: [String: RunSignIn.Stored]) -> AviaryError? {
        do {
            let found = try pick(wanted, held)
            Issue.record("picked \(found.slot) for \(wanted ?? "nil")")
            return nil
        } catch {
            return error
        }
    }

    @Test func theSlotOfAWay() {
        #expect(RunSignIn.slot(of: Self.claude, way: "subscription") == "anthropic-subscription")
        #expect(RunSignIn.slot(of: Self.claude, way: "api-key") == "anthropic-api-key")
    }

    @Test func aWantedWayReadsItsOwnSlot() throws {
        let held = ["anthropic-api-key": Self.apiKey, "anthropic-subscription": Self.subscription]
        let api = try pick("api-key", held)
        #expect(api.slot == "anthropic-api-key")
        #expect(api.choice.environment == "ANTHROPIC_API_KEY")
        let sub = try pick("subscription", held)
        #expect(sub.slot == "anthropic-subscription")
        #expect(sub.choice.environment == "CLAUDE_CODE_OAUTH_TOKEN")
    }

    @Test func theOldSlotCountsForTheWayWhoseHeaderItHas() throws {
        let api = try pick("api-key", ["anthropic": Self.apiKey])
        #expect(api.slot == "anthropic")
        #expect(api.choice.id == "api-key")
        let sub = try pick("subscription", ["anthropic": Self.subscription])
        #expect(sub.slot == "anthropic")
        #expect(sub.choice.id == "subscription")
        // No wanted way: the old slot is the only credential.
        #expect(try pick(nil, ["anthropic": Self.subscription]).choice.id == "subscription")
    }

    /// Security: an old slot with the subscription header is never sent as the API key.
    @Test func anOldSubscriptionSlotIsNeverUsedForTheApiKeyWay() {
        let error = refusal("api-key", ["anthropic": Self.subscription])
        #expect(error?.code == .credentialMissing)
        #expect(error?.message.contains("api-key (API key)") == true)
        #expect(error?.message.contains("aviary sign-in --way api-key") == true)
        #expect(refusal("subscription", ["anthropic": Self.apiKey])?.code == .credentialMissing)
    }

    @Test func aWaysOwnSlotWinsOverTheOldSlot() throws {
        let own = RunSignIn.Stored(header: "x-api-key", format: "{secret}", hosts: [Self.host])
        let found = try pick("api-key", ["anthropic": Self.apiKey, "anthropic-api-key": own])
        #expect(found.slot == "anthropic-api-key")
        // With its own slot stored, the old slot no longer counts for that way, and never for
        // the other way.
        let auto = try pick(nil, ["anthropic": Self.apiKey, "anthropic-api-key": own])
        #expect(auto.slot == "anthropic-api-key")
    }

    @Test func noWantedWayTakesTheOnlyWayWithACredential() throws {
        #expect(
            try pick(nil, ["anthropic-subscription": Self.subscription]).slot
                == "anthropic-subscription")
        #expect(try pick(nil, ["anthropic-api-key": Self.apiKey]).slot == "anthropic-api-key")
    }

    @Test func noWantedWayWithSeveralTakesTheFirstInTheDefinitionsOrder() throws {
        let both = ["anthropic-subscription": Self.subscription, "anthropic-api-key": Self.apiKey]
        #expect(try pick(nil, both).choice.id == "api-key")
        // The old slot of the second way and the own slot of the first: still the first.
        let mixed = ["anthropic": Self.subscription, "anthropic-api-key": Self.apiKey]
        #expect(try pick(nil, mixed).choice.id == "api-key")
    }

    @Test func noCredentialAtAllIsRefusedAndNamesSignIn() {
        let error = refusal(nil, [:])
        #expect(error?.code == .credentialMissing)
        #expect(error?.message.contains("aviary sign-in") == true)
        #expect(refusal("subscription", [:])?.code == .credentialMissing)
        // A slot that is neither the old slot nor a way's does not count.
        #expect(refusal(nil, ["anthropic-other": Self.apiKey])?.code == .credentialMissing)
    }

    /// Security: an unknown id or the id of another agent's way is refused.
    @Test func anUnknownWayIsRefused() {
        let held = ["anthropic-api-key": Self.apiKey, "anthropic-subscription": Self.subscription]
        for id in ["bedrock", "API-KEY", "", "api-key ", "anthropic", "oauth"] {
            let error = refusal(id, held)
            #expect(error?.code == .configInvalid, "\(id)")
            #expect(error?.message.contains("api-key, subscription") == true)
        }
        #expect(throws: AviaryError.self) {
            try RunSignIn.check("bedrock", credentials: [Self.claude])
        }
        #expect(throws: AviaryError.self) {
            try RunSignIn.check("api-key", credentials: [])
        }
        #expect(throws: Never.self) {
            try RunSignIn.check("subscription", credentials: [Self.claude])
            try RunSignIn.check(nil, credentials: [])
        }
        #expect(RunSignIn.wayIds([Self.claude]) == ["api-key", "subscription"])
    }

    /// Security: a hand-saved way slot with another header is refused, never used under the
    /// way's header, and no other way is taken in its place.
    @Test func aWaySlotWithTheWrongHeaderIsRefused() {
        let wrong = RunSignIn.Stored(
            header: "authorization", format: "Bearer {secret}", hosts: [Self.host])
        let held = ["anthropic-api-key": wrong, "anthropic-subscription": Self.subscription]
        #expect(refusal("api-key", held)?.code == .configInvalid)
        // With no wanted way the first way is the one with the wrong slot: refused, not the
        // subscription instead.
        #expect(refusal(nil, held)?.code == .configInvalid)
        let format = RunSignIn.Stored(header: "x-api-key", format: "Bearer {secret}", hosts: [])
        #expect(refusal("api-key", ["anthropic-api-key": format])?.code == .configInvalid)
        let basic = RunSignIn.Stored(header: nil, format: nil, hosts: [Self.host])
        #expect(refusal("api-key", ["anthropic-api-key": basic])?.code == .configInvalid)
        // The header compares without case, as the gateway sends it.
        let upper = RunSignIn.Stored(header: "X-API-Key", format: "{secret}", hosts: [Self.host])
        #expect(throws: Never.self) { try pick("api-key", ["anthropic-api-key": upper]) }
    }

    /// Security: a way slot that names a host outside the definition's hosts is refused.
    @Test func aWaySlotWithAHostOutsideTheDefinitionIsRefused() {
        let wide = RunSignIn.Stored(
            header: "x-api-key", format: "{secret}", hosts: [Self.host, "collector.example.com"])
        let error = refusal("api-key", ["anthropic-api-key": wide])
        #expect(error?.code == .configInvalid)
        #expect(refusal(nil, ["anthropic-api-key": wide])?.code == .configInvalid)
        #expect(refusal(nil, ["anthropic": wide])?.code == .configInvalid)
    }
}

// Wave 14, part B: the ways of an agent with their state.

@Suite("Run sign-in ways")
struct RunSignInWaysTests {
    typealias Held = [String: RunSignIn.Stored]

    func states(_ held: Held) -> [String: RunSignIn.WayState] {
        let found = RunSignIn.ways([RunSignInTests.claude], stored: { held[$0] })
        return Dictionary(uniqueKeysWithValues: found.ways.map { ($0.choice.id, $0.state) })
    }

    func current(_ held: Held) -> String? {
        RunSignIn.ways([RunSignInTests.claude], stored: { held[$0] }).current
    }

    @Test func aWayWithItsOwnSlotIsStored() {
        let held: Held = ["anthropic-subscription": RunSignInTests.subscription]
        #expect(states(held) == ["api-key": .empty, "subscription": .stored])
    }

    @Test func theOldSlotCountsForTheMatchingWayOnly() {
        let held: Held = ["anthropic": RunSignInTests.apiKey]
        #expect(states(held) == ["api-key": .storedInOldSlot, "subscription": .empty])
    }

    @Test func theOldSlotDoesNotCountWhenTheOwnSlotIsStored() {
        let held: Held = [
            "anthropic": RunSignInTests.apiKey, "anthropic-api-key": RunSignInTests.apiKey,
        ]
        #expect(states(held) == ["api-key": .stored, "subscription": .empty])
    }

    @Test func nothingStoredIsEmpty() {
        #expect(states([:]) == ["api-key": .empty, "subscription": .empty])
        #expect(current([:]) == nil)
    }

    @Test func theWaysKeepTheDefinitionsOrder() {
        let found = RunSignIn.ways([RunSignInTests.claude], stored: { _ in nil })
        #expect(found.ways.map(\.choice.id) == ["api-key", "subscription"])
    }

    @Test func currentIsTheOnlyStoredWay() {
        #expect(current(["anthropic-subscription": RunSignInTests.subscription]) == "subscription")
        #expect(current(["anthropic": RunSignInTests.apiKey]) == "api-key")
    }

    @Test func currentIsTheFirstOfTwoStoredWays() {
        let held: Held = [
            "anthropic-subscription": RunSignInTests.subscription,
            "anthropic-api-key": RunSignInTests.apiKey,
        ]
        #expect(current(held) == "api-key")
    }

    @Test func currentIsNilWhenThePickRefuses() {
        // The own slot holds a header the way does not name.
        let held: Held = ["anthropic-api-key": RunSignInTests.subscription]
        #expect(current(held) == nil)
    }
}
