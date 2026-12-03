import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

final class FakePolicyClient: RunPolicyClient, @unchecked Sendable {
    private let lock = NSLock()
    private var policy: RunPolicyReply
    private var refusal: AviaryError?
    private(set) var added: [String] = []
    private(set) var removed: [String] = []
    private(set) var reads = 0

    init(_ policy: RunPolicyReply) { self.policy = policy }

    func refuse(_ error: AviaryError?) { lock.withLock { refusal = error } }

    func runPolicy(runId: String) async throws -> RunPolicyReply {
        lock.withLock {
            reads += 1
            return policy
        }
    }

    func addHost(runId: String, ruleId: String, host: String) async throws -> AllowRuleReply {
        try lock.withLock {
            if let refusal { throw refusal }
            added.append(host)
            policy.rules.append(
                RunPolicyRule(id: ruleId, host: host, addedDuringRun: true, removable: policy.live))
            return AllowRuleReply(runId: runId, ruleId: ruleId, file: "f")
        }
    }

    func removeRule(runId: String, ruleId: String) async throws -> RemoveRuleReply {
        try lock.withLock {
            if let refusal { throw refusal }
            removed.append(ruleId)
            policy.rules.removeAll { $0.id == ruleId }
            return RemoveRuleReply(runId: runId, ruleId: ruleId)
        }
    }
}

@MainActor @Suite struct SessionSettingsModelTests {
    private static func policy(live: Bool = true) -> RunPolicyReply {
        RunPolicyReply(
            live: live, profile: "standard", networkMode: .allowlist,
            rules: [
                RunPolicyRule(id: "base", host: "registry.npmjs.org", port: 443),
                RunPolicyRule(
                    id: "api", host: "api.example.com", hasCredential: true),
                RunPolicyRule(
                    id: "added", host: "extra.test", addedDuringRun: true, removable: live),
            ], credentialSlots: ["anthropic"], filesystemMode: .isolated,
            changeApplyMode: .manual, agentSkipsPermissions: false)
    }

    private func make(live: Bool = true) -> (SessionSettingsModel, FakePolicyClient) {
        let client = FakePolicyClient(Self.policy(live: live))
        return (SessionSettingsModel(client: client, runId: "r"), client)
    }

    @Test func loadsThePolicy() async {
        let (model, _) = make()
        await model.load()
        #expect(model.policy?.rules.count == 3)
        #expect(model.canChange)
        let lines = SessionSettingsText.lines(model.policy!)
        #expect(
            lines.map(\.key) == [
                "Profile", "Network", "Files", "Changes", "Credentials", "Agent permission prompts",
            ])
        #expect(lines.last?.value == "Asked")
        #expect(lines[4].value == "anthropic")
        #expect(SessionSettingsText.ruleTitle(model.policy!.rules[0]) == "registry.npmjs.org:443")
    }

    @Test func addingAHostShowsAfterTheReload() async {
        let (model, client) = make()
        await model.load()
        model.hostInput = "  Docs.Example.com "
        await model.addHost()
        #expect(client.added == ["docs.example.com"])
        #expect(client.reads == 2)
        #expect(model.policy?.rules.last?.host == "docs.example.com")
        #expect(model.hostInput.isEmpty && model.errorText == nil)
    }

    @Test func removingARuleReloads() async {
        let (model, client) = make()
        await model.load()
        await model.remove(ruleId: "added")
        #expect(client.removed == ["added"])
        #expect(model.policy?.rules.map(\.id) == ["base", "api"])
    }

    @Test func aRuleThatIsNotRemovableIsNotSent() async {
        let (model, client) = make()
        await model.load()
        await model.remove(ruleId: "base")
        await model.remove(ruleId: "api")
        #expect(client.removed.isEmpty)
    }

    @Test func aRefusalKeepsTheListAndShowsTheDaemonsSentence() async {
        let (model, client) = make()
        await model.load()
        client.refuse(AviaryError(.invalidState, message: "The run is not running."))
        model.hostInput = "extra2.test"
        await model.addHost()
        #expect(model.errorText == "The run is not running.")
        #expect(model.policy?.rules.count == 3)
        #expect(model.hostInput == "extra2.test")
        await model.remove(ruleId: "added")
        #expect(model.policy?.rules.count == 3)
        #expect(model.errorText == "The run is not running.")
    }

    @Test func anEndedRunHasNoControls() async {
        let (model, client) = make(live: false)
        await model.load()
        #expect(!model.canChange)
        model.hostInput = "x.test"
        await model.addHost()
        await model.remove(ruleId: "added")
        #expect(client.added.isEmpty && client.removed.isEmpty)
        #expect(model.policy?.rules.allSatisfy { !$0.removable } == true)
    }

    @Test func badHostsAreNotSent() async {
        let (model, client) = make()
        await model.load()
        for bad in [
            "", "   ", "https://x.test", "x.test/path", "a b.test", "x.test:443", "a@x.test", "*",
            "x*.test", "..", "x.test?q",
        ] {
            model.hostInput = bad
            await model.addHost()
            #expect(model.errorText != nil, "\(bad)")
        }
        #expect(client.added.isEmpty)
        #expect(SessionSettingsModel.check(host: "*.example.com") == .valid("*.example.com"))
        #expect(SessionSettingsModel.check(host: "Example.com") == .valid("example.com"))
    }

    @Test func ruleIdsFollowTheDaemonsCheckAndNeverCollide() {
        let hosts = [
            "example.com", "*.example.com", "a-b.com", "a.b.com", "api.example.com",
            "localhost", "x", "1.2.3.4", "xn--bcher-kva.example", "A.EXAMPLE.COM.",
            String(repeating: "a", count: 80) + ".one.test",
            String(repeating: "a", count: 80) + ".two.test",
            String(repeating: "a.", count: 40) + "com",
        ]
        var seen: [String: String] = [:]
        for host in hosts {
            let id = SessionSettingsModel.ruleId(forHost: host)
            #expect(id.count <= SessionSettingsModel.maxRuleIdLength, "\(host)")
            #expect(id.range(of: "^[a-z][a-z0-9-]*$", options: .regularExpression) != nil, "\(id)")
            if let other = seen[id], other != host.lowercased() {
                Issue.record("\(host) and \(other) share the id \(id)")
            }
            seen[id] = host.lowercased()
        }
        // The same host always gets the same id, whatever its case.
        #expect(
            SessionSettingsModel.ruleId(forHost: "Api.Example.com")
                == SessionSettingsModel.ruleId(forHost: "api.example.com"))
        #expect(SessionSettingsModel.ruleId(forHost: "localhost") == "allow-localhost")
        #expect(
            SessionSettingsModel.ruleId(forHost: "*.example.com")
                != SessionSettingsModel.ruleId(forHost: "example.com"))
    }

    @Test func hostsWithBidiOrControlCharactersAreShownAsEscapes() {
        let rule = RunPolicyRule(id: "x", host: "evil\u{202E}moc.test", methods: ["G\u{0}ET"])
        #expect(SessionSettingsText.ruleTitle(rule) == "evil<U+202E>moc.test")
        #expect(SessionSettingsText.ruleDetail(rule) == "G<U+0000>ET")
    }

    @Test func aFailedLoadKeepsTheOldPolicyAndSaysSo() async {
        struct Down: RunPolicyClient {
            func runPolicy(runId: String) async throws -> RunPolicyReply {
                throw CancellationError()
            }
            func addHost(runId: String, ruleId: String, host: String) async throws
                -> AllowRuleReply
            { throw CancellationError() }
            func removeRule(runId: String, ruleId: String) async throws -> RemoveRuleReply {
                throw CancellationError()
            }
        }
        let model = SessionSettingsModel(client: Down(), runId: "r")
        await model.load()
        #expect(model.policy == nil)
        #expect(model.errorText == SessionSettingsModel.loadFailed)
    }
}
