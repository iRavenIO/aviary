import AviaryConfig
import AviaryKit
import Foundation
import Testing

@testable import aviaryd

// Each feature's calls ask the policy
// first. A feature the policy turns off refuses the call, naming the policy, before anything of
// it starts; with no policy every call reaches its service as before. No test reads the real
// `~/.aviary` or `/Library`.

private func reply(_ call: (@escaping @Sendable (Data?, Data?) -> Void) -> Void) async
    -> AviaryError?
{
    let (payload, error) = await withCheckedContinuation { continuation in
        call { payload, error in continuation.resume(returning: (payload, error)) }
    }
    return failure(payload, error)
}

private func handleReply(
    _ call: (@escaping @Sendable (FileHandle?, Data?) -> Void) -> Void
) async -> AviaryError? {
    let error = await withCheckedContinuation { continuation in
        call { _, error in continuation.resume(returning: error) }
    }
    return failure(nil, error)
}

private func failure(_ payload: Data?, _ error: Data?) -> AviaryError? {
    guard error != nil else { return nil }
    do {
        _ = try XPCEnvelope.decodeReply(BrowserDoneReply.self, payload: payload, error: error)
        return nil
    } catch {
        return error
    }
}

/// A policy that turns `features` off by `force` and `access` narrowed, parsed from YAML.
func featurePolicy(_ body: String) throws -> PolicyDocument {
    let text = "schema: 1\nkind: Policy\nid: acme\nversion: 7\n" + body
    let file = "/test/policy.yaml"
    let root = try YamsParser().parse(Data(text.utf8), fileURL: URL(fileURLWithPath: file)).root
    let parsed = PolicyDocument.parse(root, file: file)
    #expect(parsed.diagnostics.map { $0.render() } == [])
    return try #require(parsed.document)
}

@Suite struct FeaturePolicyAPITests {
    /// The policy that forces every feature off.
    static func allOff() throws -> PolicyDocument {
        let lines = PolicyFeature.allCases.map { "    \($0.rawValue): false" }
        return try featurePolicy("force:\n  features:\n" + lines.joined(separator: "\n") + "\n")
    }

    private func api(
        _ policy: PolicyDocument?, asked: Shared<[String]> = Shared([]),
        effective: RecordJSON = .object([:])
    ) throws -> (DaemonAPI, ServeFixture) {
        let fixture = try ServeFixture(runs: FakeRuns(order: Shared([])), stored: [])
        var services = fixture.services
        services.featureSwitches = { run in
            asked.withLock { $0.append(run?.rawValue ?? "now") }
            return FeatureSwitches(effective: effective, policy: policy)
        }
        return (DaemonAPI(services: services, state: ServeState()), fixture)
    }

    /// One call of each feature method the gate guards, with a body its own check would take.
    private func calls(_ api: DaemonAPI, run: String) throws
        -> [(PolicyFeature, String, () async -> AviaryError?)]
    {
        let browser = try XPCEnvelope.encode(BrowserStateRequest(runId: run))
        let lock = try XPCEnvelope.encode(BrowserLockRequest(runId: run, held: true))
        let containers = try XPCEnvelope.encode(ContainersRequest(runId: run))
        let context = try XPCEnvelope.encode(ContextFilesRequest(runId: run))
        let empty = Data("{}".utf8)
        return [
            (
                .browser, "browserState",
                { await reply { api.browserState(request: browser, reply: $0) } }
            ),
            (
                .browser, "browserLock",
                { await reply { api.browserLock(request: lock, reply: $0) } }
            ),
            (
                .browser, "browserSignIns",
                { await reply { api.browserSignIns(request: empty, reply: $0) } }
            ),
            (
                .containers, "containers",
                { await reply { api.containers(request: containers, reply: $0) } }
            ),
            (.containers, "containerImages", { await reply { api.containerImages(reply: $0) } }),
            (
                .desktopSSH, "openDesktopSSH",
                { await handleReply { api.openDesktopSSH(reply: $0) } }
            ),
            (.desktopSSH, "sshKeyPath", { await reply { api.sshKeyPath(reply: $0) } }),
            (.desktopSSH, "desktopRoots", { await reply { api.desktopRoots(reply: $0) } }),
            (
                .desktopSSH, "setDesktopRoots",
                { await reply { api.setDesktopRoots(roots: empty, reply: $0) } }
            ),
            (
                .desktopSSH, "removeDesktopWritable",
                {
                    await reply { api.removeDesktopWritable(path: "/a", reply: $0) }
                }
            ),
            (
                .memory, "memoryOverview",
                { await reply { api.memoryOverview(request: empty, reply: $0) } }
            ),
            (
                .memory, "setMemoryLink",
                { await reply { api.setMemoryLink(request: empty, reply: $0) } }
            ),
            (
                .memory, "decideMemoryProposal",
                {
                    await reply { api.decideMemoryProposal(request: empty, reply: $0) }
                }
            ),
            (
                .contextFiles, "contextFiles",
                { await reply { api.contextFiles(request: context, reply: $0) } }
            ),
            (
                .customImages, "startImageSession",
                {
                    await reply { api.startImageSession(request: empty, reply: $0) }
                }
            ),
            (
                .customImages, "openImageSessionShell",
                {
                    await handleReply {
                        api.openImageSessionShell(sessionId: "x", rows: 24, columns: 80, reply: $0)
                    }
                }
            ),
            (
                .customImages, "createCustomImage",
                {
                    await reply { api.createCustomImage(request: empty, reply: $0) }
                }
            ),
            (
                .customImages, "setCustomImageChoice",
                {
                    await reply { api.setCustomImageChoice(request: empty, reply: $0) }
                }
            ),
        ]
    }

    /// Security negative test: with every feature off, each guarded call is refused with a
    /// message that names the policy and the key, never by its service's own answer.
    @Test func everyGuardedCallIsRefusedNamingThePolicy() async throws {
        let (api, fixture) = try api(try Self.allOff())
        defer { fixture.remove() }
        for (feature, name, call) in try calls(api, run: FakeRuns.newID().rawValue) {
            let error = await call()
            #expect(error?.code == .invalidState, "\(name)")
            let message = error?.message ?? ""
            #expect(
                message.contains("acme") && message.contains("version 7")
                    && message.contains("features.\(feature.rawValue)"), "\(name): \(message)")
        }
    }

    /// With no policy the same calls reach their services: no answer names a policy.
    @Test func withNoPolicyEveryCallReachesItsService() async throws {
        let (api, fixture) = try api(nil)
        defer { fixture.remove() }
        for (_, name, call) in try calls(api, run: FakeRuns.newID().rawValue) {
            let message = await call()?.message ?? ""
            #expect(!message.contains("policy"), "\(name): \(message)")
        }
    }

    /// Security negative test: the person's own `features.<x>: false`,
    /// with no policy, refuses that feature's calls naming the key, and only those.
    @Test func thePersonsOwnFalseRefusesTheCalls() async throws {
        for off in PolicyFeature.allCases {
            let effective = RecordJSON.object(["features": .object([off.rawValue: .bool(false)])])
            let (api, fixture) = try api(nil, effective: effective)
            defer { fixture.remove() }
            for (feature, name, call) in try calls(api, run: FakeRuns.newID().rawValue) {
                let message = await call()?.message ?? ""
                #expect(
                    message.contains("features.\(off.rawValue) is false") == (feature == off),
                    "\(off) \(name): \(message)")
            }
        }
    }

    /// One feature off leaves the others on.
    @Test func oneFeatureOffLeavesTheOthersOn() async throws {
        let policy = try featurePolicy("allow:\n  features.browser: [false]\n")
        let (api, fixture) = try api(policy)
        defer { fixture.remove() }
        for (feature, name, call) in try calls(api, run: FakeRuns.newID().rawValue) {
            let message = await call()?.message ?? ""
            #expect(message.contains("acme") == (feature == .browser), "\(name): \(message)")
        }
    }

    /// A call that names a run asks for that run's policy; one that names none asks for
    /// the policy read now.
    @Test func aRunCallAsksForTheRunsPolicy() async throws {
        let asked = Shared<[String]>([])
        let (api, fixture) = try api(nil, asked: asked)
        defer { fixture.remove() }
        let run = FakeRuns.newID().rawValue
        let body = try XPCEnvelope.encode(BrowserStateRequest(runId: run))
        _ = await reply { api.browserState(request: body, reply: $0) }
        _ = await reply { api.desktopRoots(reply: $0) }
        #expect(asked.withLock { $0 } == [run, "now"])
    }

    /// A release of the browser lock passes when the browser is off, so a lock can end.
    @Test func aBrowserLockReleasePassesWhenOff() async throws {
        let (api, fixture) = try api(try Self.allOff())
        defer { fixture.remove() }
        let body = try XPCEnvelope.encode(
            BrowserLockRequest(runId: FakeRuns.newID().rawValue, held: false))
        let message = await reply { api.browserLock(request: body, reply: $0) }?.message ?? ""
        #expect(!message.contains("acme"))
    }
}
