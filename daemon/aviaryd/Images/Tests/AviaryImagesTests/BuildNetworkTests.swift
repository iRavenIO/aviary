import AviaryConfig
import AviaryGateway
import AviaryKit
import AviaryStorage
import AviaryVM
import Darwin
import Foundation
import Synchronization
import Testing

@testable import AviaryImages

// M3 plan tasks 19 and 20: the build VM's network policy (ruling G11) and the image builder's
// sandbox (ruling G10).

extension ScriptFolder {
    /// The image builder over `helper`, with a profile that allows everything, so a test of the
    /// runner is not a test of the profile. The inputs folder is this folder.
    func tool(_ helper: URL, processRecords: URL? = nil) -> HelperImageBuilder {
        let profiles = url.appendingPathComponent("profiles", isDirectory: true)
        try? FileManager.default.createDirectory(at: profiles, withIntermediateDirectories: true)
        let profile = profiles.appendingPathComponent(HelperImageBuilder.profileName)
        try? Data("(version 1)\n(allow default)\n".utf8).write(to: profile)
        return HelperImageBuilder(
            executable: helper, sandboxProfile: profile, inputs: url,
            processRecords: processRecords)
    }
}

/// Records what the driver asked of the build gateways.
final class FakeBuildGateways: BuildGateways {
    struct State {
        var calls: [String] = []
        var registered: BuildNetworkPolicy?
        var certificate: Result<String?, AviaryError> = .success("PEM-OF-THE-BUILD-CA")
        var stopped: String?
        var refuseRegister = false
    }

    let state = Mutex(State())
    var calls: [String] { state.withLock { $0.calls } }

    func register(_ policy: BuildNetworkPolicy, build: BuildID) throws(AviaryError) {
        let refuse = state.withLock { state -> Bool in
            state.calls.append("register")
            state.registered = policy
            return state.refuseRegister
        }
        if refuse { throw AviaryError(.conflict, message: "The build has a plan already.") }
    }

    func caCertificate(build: BuildID) throws(AviaryError) -> String? {
        let result = state.withLock { state in
            state.calls.append("caCertificate")
            return state.certificate
        }
        return try result.get()
    }

    func stoppedMessage(build: BuildID) -> String? { state.withLock { $0.stopped } }

    func release(build: BuildID) async { state.withLock { $0.calls.append("release") } }
}

@Suite(.timeLimit(.minutes(1))) struct BuildNetworkTests {
    /// A build with no known agent reaches Ubuntu and Node.js only (amendment C59).
    static let baseHosts = [
        "ports.ubuntu.com", "nodejs.org", "storage.googleapis.com", "registry.npmjs.org",
    ]

    // MARK: Policy

    @Test func noNetworkSectionGivesTheBaseHostsInAllowlistMode() throws {
        let policy = try BuildNetworkPolicy(try EffectiveImage(ConfigImage()))
        #expect(policy == .base)
        #expect(policy.mode == .allowlist)
        #expect(policy.hosts == Self.baseHosts)
        #expect(policy.rules == BuildNetwork.buildRules(agentId: nil))
    }

    @Test func allowRulesAddHostsAfterTheBaseHosts() throws {
        let policy = try BuildNetworkPolicy.make(
            mode: .allowlist,
            allow: [
                ConfigRule(host: "registry.npmjs.org"),
                ConfigRule(host: "*.pythonhosted.org", id: "pypi-files", port: 443),
            ])
        #expect(policy.hosts == Self.baseHosts + ["*.pythonhosted.org"])
        #expect(policy.rules.suffix(2).map(\.id) == ["allow-1", "pypi-files"])
        let entry = policy.entry(build: BuildID(generator: ULIDGenerator()))
        #expect(entry.mode == .allowlist)
        #expect(entry.credentials.isEmpty)
        #expect(entry.rules == policy.rules)
    }

    @Test func openModeIsRefusedWithTheKeyNamed() {
        #expect {
            try BuildNetworkPolicy.make(mode: .open, allow: [])
        } throws: { error in
            let error = error as? AviaryError
            return error?.code == .configInvalid
                && error?.message.contains("image.build.network.mode") == true
        }
    }

    /// Security: a build rule cannot reach an address, localhost, or carry a credential.
    @Test(arguments: [
        ConfigRule(host: "10.0.0.1"),
        ConfigRule(host: "localhost"),
        ConfigRule(host: "Example.COM"),
        ConfigRule(host: "example.com", port: 70000),
        ConfigRule(credential: "github", host: "api.github.com"),
        ConfigRule(host: "api.example.com", schema: "anthropic-messages"),
        ConfigRule(host: "example.com", id: "nodejs"),
    ])
    func aBadRuleIsRefusedWithTheKeyNamed(rule: ConfigRule) {
        #expect {
            try BuildNetworkPolicy.make(mode: nil, allow: [rule])
        } throws: { error in
            let error = error as? AviaryError
            return error?.code == .configInvalid
                && error?.message.contains("image.build.network.allow") == true
        }
    }

    @Test func tooManyRulesAreRefused() {
        let rules = (0..<GatewayWire.maxRules).map { ConfigRule(host: "h\($0).example.com") }
        #expect(throws: AviaryError.self) { try BuildNetworkPolicy.make(mode: nil, allow: rules) }
    }

    @Test func aBadRuleRefusesTheBuildBeforeAnythingIsRecorded() async throws {
        let h = try await BuildHarness()
        var config = ConfigImage(disk: "1MB")
        config.build = .init(network: .init(mode: .open))
        await #expect(throws: AviaryError.self) {
            _ = try await h.builder.build(h.request(image: try EffectiveImage(config)))
        }
        #expect(try await h.builds().isEmpty)
        #expect(h.host.sessions.isEmpty)
        await h.remove()
    }

    // MARK: Driver

    private func driver(_ h: BuildHarness, _ gateways: FakeBuildGateways) -> GoldenImageBuilder {
        let driver = BuildDriver(
            folder: h.folder, database: h.database, host: h.host, freeBytes: h.free.function,
            clock: h.clock, wallClock: h.wall.function, notes: { h.notes.add($0) },
            gateways: gateways)
        return GoldenImageBuilder(driver: driver, guest: h.guest)
    }

    private func configure(_ session: FakeBuildSession?) -> ConfigureBuild? {
        for case .configureBuild(let configure) in session?.sent ?? [] { return configure }
        return nil
    }

    @Test func theDriverRegistersBeforeBootSendsTheCAAndReleases() async throws {
        let h = try await BuildHarness()
        let gateways = FakeBuildGateways()
        var config = ConfigImage(disk: "1MB")
        config.build = .init(network: .init(allow: [ConfigRule(host: "registry.npmjs.org")]))
        let outcome = try await driver(h, gateways).build(
            h.request(image: try EffectiveImage(config)))
        guard case .built(let report) = outcome else {
            Issue.record("expected a build, got \(outcome)")
            return
        }
        #expect(report.outcome == .built)
        #expect(gateways.calls == ["register", "caCertificate", "release"])
        let registered = try #require(gateways.state.withLock { $0.registered })
        // Amendment C59: a Golden Image build gets its own agent's download host.
        #expect(h.request(image: nil).agent.id == "claude-code")
        #expect(
            registered.hosts == Self.baseHosts + ["downloads.claude.ai"])
        #expect(configure(h.host.last)?.caCertificate == "PEM-OF-THE-BUILD-CA")
        await h.remove()
    }

    @Test func aMissingCAFailsTheBuildAtConfigureBuildAndReleases() async throws {
        let h = try await BuildHarness()
        let gateways = FakeBuildGateways()
        gateways.state.withLock {
            $0.certificate = .failure(
                AviaryError(.imageBuildFailed, message: "The gateway gave no CA certificate."))
        }
        let outcome = try await driver(h, gateways).build(
            h.request(image: try BuildHarness.image()))
        guard case .built(let report) = outcome else {
            Issue.record("expected a build report, got \(outcome)")
            return
        }
        #expect(report.outcome == .failed)
        #expect(report.failedStep == "configureBuild")
        #expect(report.message?.contains("no CA certificate") == true)
        #expect(configure(h.host.last) == nil, "no ConfigureBuild without a CA")
        #expect(gateways.calls.last == "release")
        await h.remove()
    }

    @Test func aRefusedRegistrationFailsBeforeBoot() async throws {
        let h = try await BuildHarness()
        let gateways = FakeBuildGateways()
        gateways.state.withLock { $0.refuseRegister = true }
        let outcome = try await driver(h, gateways).build(
            h.request(image: try BuildHarness.image()))
        guard case .built(let report) = outcome else {
            Issue.record("expected a build report, got \(outcome)")
            return
        }
        #expect(report.outcome == .failed)
        #expect(report.failedStep == "network")
        #expect(h.host.sessions.isEmpty, "no VM boots without its plan")
        #expect(gateways.calls == ["register"])
        await h.remove()
    }

    @Test func aFailedStepReleasesAndUsesTheGatewaysStopMessage() async throws {
        let h = try await BuildHarness()
        h.host.set(GuestScript(exitCodes: ["install-runtime": 1]))
        let gateways = FakeBuildGateways()
        gateways.state.withLock { $0.stopped = "network gateway stopped" }
        let outcome = try await driver(h, gateways).build(
            h.request(image: try BuildHarness.image()))
        guard case .built(let report) = outcome else {
            Issue.record("expected a build report, got \(outcome)")
            return
        }
        #expect(report.outcome == .failed)
        #expect(report.message == "network gateway stopped")
        #expect(gateways.calls.last == "release")
        await h.remove()
    }

    @Test func liveGatewaysRefuseABuildWithoutAVMOrCertificate() async throws {
        let plans = GatewayPlans()
        let id = BuildID(generator: ULIDGenerator())
        let live = LiveBuildGateways(
            plans: plans, certificate: { _ in nil }, stop: { _ in })
        try live.register(.base, build: id)
        #expect(throws: AviaryError.self) { _ = try live.caCertificate(build: id) }
        #expect(throws: AviaryError.self) { try live.register(.base, build: id) }
        await live.release(build: id)
        try live.register(.base, build: id)
        await live.release(build: id)
    }
}

// MARK: Image builder sandbox

@Suite(.timeLimit(.minutes(1))) struct ImageBuilderSandboxTests {
    /// The repository's `sandbox/imagebuilder.sb`.
    static let realProfile = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("sandbox/imagebuilder.sb")

    @Test func theSpecRunsTheHelperUnderSandboxExecWithOnlyTMPDIR() throws {
        let scripts = try ScriptFolder()
        let helper = try scripts.script("avx-imagebuilder", "exit 0")
        let tool = scripts.tool(helper)
        let work = scripts.url.appendingPathComponent("staging", isDirectory: true)
        let output = scripts.url.appendingPathComponent("downloads", isDirectory: true)
        let spec = try tool.spec(["convert"], work: work, output: output)
        let real = { (url: URL) in try #require(HelperImageBuilder.real(url.path)) }

        #expect(spec.environment == ["TMPDIR": try real(work) + "/tmp"])
        #expect(FileManager.default.fileExists(atPath: output.path), "made before the start")
        #expect(
            spec.sandboxParameters == [
                "HELPER": try real(helper), "HELPER_DIR": try real(scripts.url),
                "INPUTS_DIR": try real(scripts.url), "OUTPUT_DIR": try real(output),
                "WORK_DIR": try real(work),
            ])
        let line = try HelperSupervisor.commandLine(for: spec)
        #expect(line.path == "/usr/bin/sandbox-exec")
        #expect(
            Array(line.argv.suffix(4)) == [
                "-f", try real(scripts.url) + "/profiles/imagebuilder.sb", try real(helper),
                "convert",
            ])
    }

    @Test func aSeedInputOutsideTheInputsFolderIsRefused() throws {
        let scripts = try ScriptFolder()
        let helper = try scripts.script("avx-imagebuilder", "exit 0")
        let elsewhere = try ScriptFolder()
        let outside = elsewhere.url.appendingPathComponent("guest")
        try Data().write(to: outside)
        let inside = scripts.url.appendingPathComponent("unit")
        try Data().write(to: inside)
        let ids = ULIDGenerator()
        let request = SeedRequest(
            templates: inside, guestBinary: outside, guestUnit: inside,
            imageId: BaseImageID(generator: ids), instanceId: BuildID(generator: ids),
            agentId: "claude-code", agentVersion: "2.1.3",
            output: scripts.url.appendingPathComponent("seed.iso"))
        #expect(throws: AviaryError.self) { try scripts.tool(helper).checkInputs(request) }
    }

    /// Security, ruling G10: under the real profile the helper writes in its output folder and
    /// nowhere else. The same helper under an allow-all profile writes both files, which shows
    /// that the profile, not the helper, stops the second write.
    @Test func theRealProfileKeepsTheHelperInsideItsFolders() async throws {
        try #require(FileManager.default.fileExists(atPath: Self.realProfile.path))
        for sandboxed in [true, false] {
            let scripts = try ScriptFolder()
            // A copy of a system binary is killed on start, so the helper is touch in place.
            let helper = URL(fileURLWithPath: "/usr/bin/touch")
            let work = scripts.url.appendingPathComponent("work", isDirectory: true)
            let output = scripts.url.appendingPathComponent("out", isDirectory: true)
            let inside = output.appendingPathComponent("inside")
            let outside = scripts.url.appendingPathComponent("outside")
            let inputs = scripts.url.appendingPathComponent("inputs", isDirectory: true)
            try FileManager.default.createDirectory(at: inputs, withIntermediateDirectories: true)
            let tool =
                sandboxed
                ? HelperImageBuilder(
                    executable: helper, sandboxProfile: Self.realProfile, inputs: inputs)
                : scripts.tool(helper)
            _ = try? await tool.run(
                [inside.path, outside.path], work: work, output: output, log: { _ in })
            #expect(exists(inside), "sandboxed: \(sandboxed)")
            #expect(exists(outside) == !sandboxed, "sandboxed: \(sandboxed)")
        }
    }

    /// The helper's temporary folder is inside its work folder, made before the start.
    @Test func theHelperGetsItsTemporaryFolder() async throws {
        let scripts = try ScriptFolder()
        let helper = try scripts.script("avx-imagebuilder", "printf '%s\\n' $$ > \"$TMPDIR/pid\"")
        let work = scripts.url.appendingPathComponent("work", isDirectory: true)
        let records = scripts.url.appendingPathComponent("records", isDirectory: true)
        _ = try? await scripts.tool(helper, processRecords: records).run(
            ["probe"], work: work, output: work, log: { _ in })
        let pid = try String(
            contentsOf: work.appendingPathComponent("tmp/pid"), encoding: .utf8)
        #expect(Int32(pid.trimmingCharacters(in: .whitespacesAndNewlines)) != nil)
    }
}

/// Amendment C59, premium plan F5b: a build's policy holds its own agent's download hosts and
/// never another agent's, for a base build and for a Golden Image build.
@Suite struct BuildNetworkPerAgentPolicyTests {
    static let common = [
        "ports.ubuntu.com", "nodejs.org", "storage.googleapis.com", "registry.npmjs.org",
    ]
    static let githubRelease = [
        "github.com", "release-assets.githubusercontent.com", "objects.githubusercontent.com",
    ]

    static func golden(_ agentId: String?) throws -> BuildNetworkPolicy {
        try BuildNetworkPolicy.make(
            mode: .allowlist, allow: [ConfigRule(host: "registry.npmjs.org")], agentId: agentId)
    }

    @Test func aCodexBaseBuildHasTheGitHubReleaseHostsAndNoClaudeHost() {
        let hosts = BuildNetworkPolicy.base(agentId: "codex").hosts
        #expect(hosts == Self.common + Self.githubRelease)
        #expect(!hosts.contains { $0.contains("claude") || $0.contains("anthropic") })
    }

    @Test func aClaudeBaseBuildHasNoGitHubHost() {
        let hosts = BuildNetworkPolicy.base(agentId: "claude-code").hosts
        #expect(hosts == Self.common + ["downloads.claude.ai"])
        #expect(!hosts.contains { $0.contains("github") })
    }

    @Test func aBuildWithNoKnownAgentGetsUbuntuAndNodeOnly() throws {
        for agent in [nil, "", "droid", "CODEX", "codex\n"] {
            #expect(BuildNetworkPolicy.base(agentId: agent).hosts == Self.common)
            #expect(try Self.golden(agent).hosts == Self.common)
        }
        #expect(BuildNetworkPolicy.base.hosts == Self.common)
        #expect(try BuildNetworkPolicy(try EffectiveImage(ConfigImage())) == .base)
    }

    @Test func aGoldenBuildKeepsItsAgentsHostsOnly() throws {
        let codex = try Self.golden("codex").hosts
        #expect(codex == Self.common + Self.githubRelease)
        #expect(!codex.contains("downloads.claude.ai"))
        let claude = try Self.golden("claude-code").hosts
        #expect(claude == Self.common + ["downloads.claude.ai"])
        #expect(!claude.contains { $0.contains("github") })
        let image = try EffectiveImage(ConfigImage())
        #expect(try BuildNetworkPolicy(image, agentId: "codex") == .base(agentId: "codex"))
    }

    /// The project's rules cannot take an id of the agent's own rules.
    @Test func aProjectRuleCannotReuseAnAgentRuleId() {
        #expect(throws: AviaryError.self) {
            try BuildNetworkPolicy.make(
                mode: nil, allow: [ConfigRule(host: "example.com", id: "codex-github")],
                agentId: "codex")
        }
    }
}
