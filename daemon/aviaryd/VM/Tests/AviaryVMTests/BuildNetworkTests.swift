import AviaryGateway
import AviaryKit
import AviaryStorage
import Darwin
import Foundation
import Synchronization
import Testing

@testable import AviaryVM

// Every VM's network from M3 on: a RunGateway per VM, and the gateway crash of ADR 0007 when a
// helper dies. The helpers here are shell scripts in a temporary folder under open test
// profiles, never the real helpers, and no VM boots.

/// Collects the messages of the attacher and the network.
private final class Messages: Sendable {
    private let lines = Mutex<[String]>([])
    private let losses = Mutex<[(VMID, String)]>([])

    var all: [String] { lines.withLock { $0 } }
    var lost: [(VMID, String)] { losses.withLock { $0 } }

    func add(_ line: String) { lines.withLock { $0.append(line) } }
    func lose(_ vm: VMID, _ message: String) { losses.withLock { $0.append((vm, message)) } }
}

private let vmID = VMID(rawValue: "vm-027")
private let mac = "02:00:00:aa:bb:01"
private let runID = "run-test-1"

/// A CA certificate for "Aviary Run run-test-1", made with openssl; the key was thrown away.
private let caPEM = """
    -----BEGIN CERTIFICATE-----
    MIIBdTCCARqgAwIBAgIUUdJXGd2TIzAssipOmqlEKuArEi4wCgYIKoZIzj0EAwIw
    IDEeMBwGA1UEAwwVQXZpYXJ5IFJ1biBydW4tdGVzdC0xMB4XDTI2MTIwMjExNTkw
    MFoXDTM2MTEyOTExNTkwMFowIDEeMBwGA1UEAwwVQXZpYXJ5IFJ1biBydW4tdGVz
    dC0xMFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEeQXK5xEc3YR9f1VMzkEeSpVd
    zHIGb2ly3IGik0p5hzpC2mGmPTUqwmDjBhTF76/z93qCy5j+bBZoorLXshAOuaMy
    MDAwHQYDVR0OBBYEFDnfxGgj5HIfoWvirzyFhaq5xotFMA8GA1UdEwEB/wQFMAMB
    Af8wCgYIKoZIzj0EAwIDSQAwRgIhALhEgMUt4W2d43cUCY61eHmjHwJuHLb73z2B
    UM18Mta8AiEAw9hJBZDqv5u8li+pEGRaMOoLge9PCErqc2ogg4K0XAw=
    -----END CERTIFICATE-----

    """

/// Fake helpers, profiles and a rules folder in a temporary folder.
private final class FakeHelpers: Sendable {
    let folder: URL
    var helpers: URL { folder.appendingPathComponent("helpers") }
    var sandbox: URL { folder.appendingPathComponent("sandbox") }
    var rules: URL { folder.appendingPathComponent("rules") }

    init() throws {
        let resolved = try #require(realpath(NSTemporaryDirectory(), nil))
        defer { free(resolved) }
        folder = URL(fileURLWithPath: String(cString: resolved)).appendingPathComponent(
            "aviary-buildnetwork-helpers-\(UUID().uuidString)")
        for sub in [helpers, sandbox, rules] {
            try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        }
        for helper in GatewayHelper.allCases {
            try "(version 1)\n(allow default)\n(allow file-read* (literal (param \"HELPER\")))\n"
                .write(
                    to: sandbox.appendingPathComponent(helper.profileName), atomically: true,
                    encoding: .utf8)
        }
        let json = try JSONSerialization.data(withJSONObject: ["certificate": caPEM])
        let payload =
            Array(
                "{\"version\":1,\"type\":\"ca-certificate\",\"body\":".utf8) + Array(json) + [0x7D]
        let ca = folder.appendingPathComponent("ca.frame")
        try Data(try GatewayWire.frame(payload: payload)).write(to: ca)
        try script(.netstack, "test -S /dev/fd/3 || exit 7; exec /bin/cat <&5 >/dev/null")
        try script(.proxy, "/bin/cat \(ca.path) >&6; exec /bin/cat <&5 >/dev/null")
        try script(.injector, "exec /bin/cat <&4 >/dev/null")
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    func script(_ helper: GatewayHelper, _ body: String) throws {
        let url = helpers.appendingPathComponent(helper.name)
        try "#!/bin/sh\n\(body)\n".write(to: url, atomically: true, encoding: .utf8)
        chmod(url.path, 0o755)
    }

    func plan(_ vm: VMID, _ role: LinuxVMRole, _ macAddress: String) -> GatewayPlan {
        var plan = BuildNetwork.defaultPlan(
            vm: vm, role: role, macAddress: macAddress, helpersFolder: helpers,
            sandboxFolder: sandbox, rulesFolder: rules)
        plan.runID = runID
        return plan
    }

    func attacher(_ messages: Messages) -> GatewayAttacher {
        GatewayAttacher(
            plan: { self.plan($0, $1, $2) }, log: { messages.add($0) },
            onGatewayStopped: { messages.lose($0, $1) })
    }
}

/// True once a send on `fd` fails for a reason other than a full buffer: the peer is gone.
private func linkIsCut(_ fd: Int32) async -> Bool {
    var byte: UInt8 = 1
    for _ in 0..<100 {
        if send(fd, &byte, 1, MSG_DONTWAIT) == -1, errno != EAGAIN, errno != ENOBUFS {
            return true
        }
        try? await Task.sleep(for: .milliseconds(50))
    }
    return false
}

/// The pid of a helper the gateway started, from its start line.
private func helperPID(_ messages: Messages, _ helper: GatewayHelper = .netstack) -> pid_t? {
    for line in messages.all
    where line.hasPrefix("\(helper.name) for ") && line.contains("started as process ") {
        let digits = line.split(separator: " ").last?.trimmingCharacters(in: .punctuationCharacters)
        return digits.flatMap { pid_t($0) }
    }
    return nil
}

@Suite(.timeLimit(.minutes(1))) struct GatewayAttacherTests {
    @Test func theDefaultPlanOpensOnlyTheBuildHosts() {
        let folder = URL(fileURLWithPath: "/nonexistent")
        let build = BuildNetwork.defaultPlan(
            vm: vmID, role: .goldenBuild, macAddress: mac, helpersFolder: folder,
            sandboxFolder: folder, rulesFolder: folder)
        #expect(build.mode == .allowlist)
        #expect(build.runID == vmID.rawValue)
        #expect(build.credentials.isEmpty)
        #expect(
            build.rules.map { "\($0.host):\($0.port ?? 0)" } == [
                "ports.ubuntu.com:443", "ports.ubuntu.com:80", "nodejs.org:443",
                "storage.googleapis.com:443", "registry.npmjs.org:443",
            ], "a build VM whose agent is not known gets only the common hosts")
        #expect(build.rules.allSatisfy { $0.credential == nil && $0.maxRequestBytes == 1 << 20 })
        let run = BuildNetwork.defaultPlan(
            vm: vmID, role: .run, macAddress: mac, helpersFolder: folder, sandboxFolder: folder,
            rulesFolder: folder)
        #expect(run.mode == .allowlist && run.rules.isEmpty && run.credentials.isEmpty)
        #expect(BuildNetwork.netstackName == "av-netstack")
    }

    @Test func aVMGetsAGatewayAndTheParentDropsItsCopy() async throws {
        let fake = try FakeHelpers()
        let messages = Messages()
        let attacher = fake.attacher(messages)
        let pair = try NetworkSocketPair()
        let attachment = try await attacher.attach(
            pair, vm: vmID, role: .goldenBuild, macAddress: mac)
        let gateway = try #require(attachment as? GatewayAttachment)
        #expect(pair.hostEnd == -1, "B16: the parent closed its copy of the helper's end")
        #expect(gateway.caCertificatePEM == caPEM)
        #expect(attacher.gateway(for: vmID) === gateway.gateway)
        try gateway.push(allowRule: GatewayRule(id: "extra", host: "example.com"))
        await attachment.detach()
        #expect(attacher.gateway(for: vmID) == nil)
        #expect(await linkIsCut(pair.vmEnd), "the netstack held the only other end")
        #expect(messages.lost.isEmpty, "a stop asked for is no gateway crash")
        pair.closeVMEnd()
    }

    @Test func aKilledHelperIsAGatewayCrash() async throws {
        let fake = try FakeHelpers()
        let messages = Messages()
        let pair = try NetworkSocketPair()
        let attachment = try await fake.attacher(messages).attach(
            pair, vm: vmID, role: .run, macAddress: mac)
        let pid = try #require(helperPID(messages, .proxy))
        #expect(kill(pid, SIGKILL) == 0)

        #expect(await eventually(timeout: 5) { !messages.lost.isEmpty })
        let lost = messages.lost
        #expect(lost.count == 1)
        #expect(lost.first?.0 == vmID)
        let message = lost.first?.1 ?? ""
        #expect(message.hasPrefix("network gateway stopped"), "ADR 0007's reason: \(message)")
        #expect(message.contains("signal 9"))
        #expect(await linkIsCut(pair.vmEnd), "the netstack is stopped with the proxy")

        await attachment.detach()
        #expect(messages.lost.count == 1, "the crash is reported once")
        pair.closeVMEnd()
    }

    @Test func aMissingHelperFailsTheStartAndTheCallerKeepsTheEnd() async throws {
        let fake = try FakeHelpers()
        try FileManager.default.removeItem(at: fake.helpers.appendingPathComponent("av-netstack"))
        let messages = Messages()
        let pair = try NetworkSocketPair()
        do {
            _ = try await fake.attacher(messages).attach(
                pair, vm: vmID, role: .goldenBuild, macAddress: mac)
            Issue.record("the start without a helper succeeded")
        } catch {
            #expect(error.code == .notFound)
            #expect(error.message.contains("av-netstack"))
        }
        #expect(pair.hostEnd >= 0, "the caller still owns the host end")
        pair.closeHostEnd()
        pair.closeVMEnd()
    }
}

/// A VM manager over a temporary data folder and the fake driver, with the network.
private final class NetworkHarness: Sendable {
    let home: URL
    let folder: DataFolder
    let database: AviaryDatabase
    let records: LoggingRecords
    let factory = FakeDriverFactory()
    let fake: FakeHelpers
    let network: BuildNetwork
    let manager: VMManager
    let sourceDisk: URL
    let messages = Messages()
    let events = EventLog()

    init() throws {
        home = FileManager.default.temporaryDirectory
            .appendingPathComponent("aviary-buildnetwork-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        folder = try DataFolder.open(home: home)
        database = try AviaryDatabase(folder: folder)
        records = LoggingRecords(database: database)
        let imageFolder = folder.projectImages.appendingPathComponent("img_test", isDirectory: true)
        try FileManager.default.createDirectory(at: imageFolder, withIntermediateDirectories: true)
        sourceDisk = imageFolder.appendingPathComponent("disk.raw")
        try Data(repeating: 0xA5, count: 64 * 1024).write(to: sourceDisk)
        let messages = self.messages
        let fake = try FakeHelpers()
        self.fake = fake
        network = BuildNetwork(
            helpersFolder: fake.helpers, sandboxFolder: fake.sandbox, rulesFolder: fake.rules,
            plan: { fake.plan($0, $1, $2) }, log: { messages.add($0) },
            report: { messages.add("report: \($0)") })
        manager = VMManager(
            folder: folder, records: records, driverFactory: factory,
            config: LinuxConfig(rosettaAvailability: { .installed }, validator: { _ in }),
            budget: MemoryBudget(totalBytes: 64 << 30), network: network.attacher,
            freeBytes: { 50 << 30 }, events: events.handler)
        network.stopsVMs(of: manager)
    }

    func request(role: LinuxVMRole) -> VMStartRequest {
        VMStartRequest(
            role: role, imageId: .golden(ImageID(generator: ULIDGenerator())),
            sourceDisk: sourceDisk,
            buildId: role.isBuild ? BuildID(generator: ULIDGenerator()) : nil, cpuCount: 2,
            memorySize: 2 << 30)
    }

    func remove() async {
        factory.closeAll()
        try? await database.close()
        try? FileManager.default.removeItem(at: home)
    }
}

@Suite(.timeLimit(.minutes(1))) struct BuildNetworkTests {
    @Test func everyBuildGivesVMsTheGateway() throws {
        let fake = try FakeHelpers()
        let network = BuildNetwork(
            helpersFolder: fake.helpers, sandboxFolder: fake.sandbox, rulesFolder: fake.rules)
        #expect(network.attacher is GatewayAttacher)
    }

    @Test func aDeadGatewayStopsItsBuildVM() async throws {
        let h = try NetworkHarness()
        let vm = try await h.manager.start(h.request(role: .goldenBuild))
        #expect(await eventually { h.records.states(of: vm.id).contains(.running) })
        #expect(h.network.gateway(for: vm.id)?.caCertificatePEM == caPEM)
        let pid = try #require(helperPID(h.messages))
        #expect(kill(pid, SIGKILL) == 0)

        #expect(
            await eventually { h.records.states(of: vm.id).last == .stopped },
            "the gateway crash stops the VM (ADR 0007)")
        #expect(await h.manager.runningVMs.isEmpty)
        let reports = h.messages.all.filter { $0.hasPrefix("report: ") }
        #expect(reports.count == 1)
        #expect(reports.first?.contains("network gateway stopped") == true)
        #expect(
            await eventually { h.factory.drivers.first?.fake.received == [.poweroff] },
            "it ends as a Stop does")
        #expect(h.events.stopReason(vm.id) == .forced)
        #expect(vm.fault?.hasPrefix("network gateway stopped") == true, "\(vm.fault ?? "none")")
        #expect(vm.fault?.contains("signal 9") == true)
        await h.remove()
    }

    @Test(arguments: [LinuxVMRole.goldenBuild, .run])
    func aVMThatStopsStopsItsGatewayWithoutACrash(_ role: LinuxVMRole) async throws {
        let h = try NetworkHarness()
        let vm = try await h.manager.start(h.request(role: role))
        let pids = GatewayHelper.allCases.compactMap { helperPID(h.messages, $0) }
        #expect(pids.count == 3)
        try await h.manager.stop(vm.id)
        for pid in pids { #expect(kill(pid, 0) == -1, "the helper is gone after the VM stopped") }
        #expect(h.messages.all.allSatisfy { !$0.hasPrefix("report: ") })
        #expect(h.network.gateway(for: vm.id) == nil)
        await h.remove()
    }
}

/// Amendment C59, premium plan F5b: a build reaches the common hosts and its own agent's
/// download hosts, never another agent's.
@Suite struct BuildRulesPerAgentTests {
    static let folder = URL(fileURLWithPath: "/nonexistent")

    static func hosts(_ agentId: String?) -> [String] {
        BuildNetwork.defaultPlan(
            vm: vmID, role: .baseBuild, macAddress: mac, helpersFolder: folder,
            sandboxFolder: folder, rulesFolder: folder, agentId: agentId
        ).rules.map(\.host)
    }

    @Test func everyBuildGetsUbuntuAndNode() {
        for agent in ["claude-code", "codex", nil] {
            let hosts = Self.hosts(agent)
            #expect(hosts.starts(with: ["ports.ubuntu.com", "ports.ubuntu.com", "nodejs.org"]))
        }
    }

    @Test func aCodexBuildHasNoClaudeHost() {
        let hosts = Self.hosts("codex")
        #expect(!hosts.contains("downloads.claude.ai"))
        #expect(!hosts.contains { $0.contains("claude") || $0.contains("anthropic") })
        #expect(hosts.contains("github.com"))
    }

    @Test func aClaudeBuildHasNoGitHubHost() {
        let hosts = Self.hosts("claude-code")
        #expect(hosts.contains("downloads.claude.ai"))
        #expect(!hosts.contains { $0.contains("github") })
    }

    @Test func anUnknownOrMissingAgentGetsNoAgentHost() {
        let common = BuildNetwork.commonBuildRules.map(\.host)
        for agent in [nil, "", "droid", "Codex", "codex ", "claude-code/../codex"] {
            #expect(Self.hosts(agent) == common, "agent \(agent.debugDescription)")
        }
    }

    @Test func noBuildRuleNamesACredentialOrASchema() {
        for agent in ["claude-code", "codex"] {
            let rules = BuildNetwork.buildRules(agentId: agent)
            #expect(rules.allSatisfy { $0.credential == nil && $0.schema == nil })
            #expect(Set(rules.map(\.id)).count == rules.count)
        }
    }

    @Test func aRunVMGetsNoBuildRuleWhateverTheAgent() {
        let run = BuildNetwork.defaultPlan(
            vm: vmID, role: .run, macAddress: mac, helpersFolder: Self.folder,
            sandboxFolder: Self.folder, rulesFolder: Self.folder, agentId: "codex")
        #expect(run.rules.isEmpty)
    }
}
