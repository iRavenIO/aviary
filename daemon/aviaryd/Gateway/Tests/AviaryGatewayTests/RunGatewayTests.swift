import AviaryCredentials
import AviaryKit
import Darwin
import Foundation
import Synchronization
import Testing

@testable import AviaryGateway

// The helpers here are shell scripts in a temporary folder, run under sandbox-exec with open
// test profiles that use the same parameters as the real ones. They read and write only that
// folder. Each one checks its descriptors, writes its arguments, sends its prepared records and
// then copies its control channel to a file until it is stopped.

final class Collector<Element: Sendable>: Sendable {
    private let items = Mutex<[Element]>([])
    func add(_ item: Element) { items.withLock { $0.append(item) } }
    var all: [Element] { items.withLock { $0 } }
}

func eventually(
    _ timeout: Duration = .seconds(5), _ condition: () -> Bool
) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return condition()
}

func processIsGone(_ pid: Int32) -> Bool {
    kill(pid, 0) != 0 && errno == ESRCH
}

/// A folder of fake helpers, profiles and rules.
final class FakeGateway: Sendable {
    let folder: URL
    var helpers: URL { folder.appendingPathComponent("helpers") }
    var sandbox: URL { folder.appendingPathComponent("sandbox") }
    var rules: URL { folder.appendingPathComponent("rules") }
    var out: URL { folder.appendingPathComponent("out") }

    let logs = Collector<String>()
    let records = Collector<GatewayRecord>()
    /// The stack size of the thread each record was handed on.
    let recordStacks = Collector<Int>()
    let stopped = Collector<String>()
    /// The inodes of the sockets the gateway made, and of the VM's host end.
    let made = Collector<UInt64>()
    let vmInode = Mutex<UInt64>(0)

    init() throws {
        // Resolved, so the paths the helpers see match the ones the tests build.
        let base = URL(fileURLWithPath: RunGateway.Paths.real(NSTemporaryDirectory())!)
        folder = base.appendingPathComponent("aviary-gateway-\(UUID().uuidString)")
        for sub in [helpers, sandbox, rules, out] {
            try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        }
        let profiles = [
            "netstack.sb": #"(allow file-read* (literal (param "HELPER")))"#,
            "proxy.sb":
                #"(allow file-read* (literal (param "HELPER")) (subpath (param "RULES_DIR")))"#,
            "injector.sb":
                #"(allow file-read* (literal (param "HELPER")) (subpath (param "HELPER_DIR")))"#,
        ]
        for (name, rule) in profiles {
            try "(version 1)\n(allow default)\n\(rule)\n".write(
                to: sandbox.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        try script(.netstack, fds: [3, 4, 5, 6], control: 5, records: 6)
        try script(.proxy, fds: [3, 4, 5, 6], control: 5, records: 6)
        try script(.injector, fds: [3, 4, 5], control: 4, records: 5)
        try setRecords(.proxy, [caRecord(TestCertificates.valid)])
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    func file(_ helper: GatewayHelper, _ suffix: String) -> URL {
        out.appendingPathComponent("\(helper.name).\(suffix)")
    }

    /// Writes the default script of `helper`, or `body` in its place.
    func script(
        _ helper: GatewayHelper, fds: [Int32], control: Int32, records: Int32, body: String? = nil
    ) throws {
        let o = out.path
        let n = helper.name
        // Each numbered descriptor must be a socket; its inode goes to `<name>.fds`, so the test
        // can check it is one of this gateway's own sockets. A stat through /dev/fd can report a
        // socket as something else for a moment (seen on macOS 27 for a half-closed Unix socket),
        // so the type is asked up to 20 times. A wrong descriptor stays wrong and fails anyway,
        // here or at the inode check.
        let checks = fds.map { "sock \($0)" }.joined(separator: "\n")
        let text = """
            #!/bin/sh
            echo "$@" > \(o)/\(n).args
            sock() {
                i=0
                while [ $i -lt 20 ]; do
                    s=$(/usr/bin/stat -L -f '%HT %i' /dev/fd/$1 2>&1)
                    case "$s" in Socket\\ *)
                        [ $i -gt 0 ] && echo "fd $1 read as a socket after $i tries ($s0)" >&2
                        echo "$1 ${s#Socket }" >> \(o)/\(n).fds; return 0;; esac
                    [ $i -eq 0 ] && s0=$s
                    i=$((i+1)); /bin/sleep 0.01
                done
                echo "fd $1 is not a socket: $s" >&2; exit 3
            }
            \(checks)
            echo "\(n) up" >&2
            \(body ?? "")
            [ -f \(o)/\(n).records ] && /bin/cat \(o)/\(n).records >&\(records)
            [ -f \(o)/\(n).late ] && (
                i=0; while [ ! -f \(o)/release ] && [ $i -lt 250 ]; do /bin/sleep 0.02; i=$((i+1)); done
                [ -f \(o)/release ] && /bin/cat \(o)/\(n).late >&\(records) ) &
            exec /bin/cat <&\(control) > \(o)/\(n).control
            """
        let url = helpers.appendingPathComponent(n)
        try text.write(to: url, atomically: true, encoding: .utf8)
        chmod(url.path, 0o755)
    }

    /// What is wrong with the descriptors the helpers got; empty when each numbered descriptor
    /// of each helper is its own socket of this gateway, and the netstack's 3 is the VM's end.
    /// A descriptor number closed twice or reused would show here as a stranger inode.
    func descriptorProblems() async -> [String] {
        let expected: [GatewayHelper: [Int32]] = [
            .netstack: [3, 4, 5, 6], .proxy: [3, 4, 5, 6], .injector: [3, 4, 5],
        ]
        var problems: [String] = []
        for line in logs.all where line.contains("read as a socket after") {
            print("helper: \(line)")
        }
        var seen: [UInt64: String] = [:]
        let made = Set(self.made.all)
        let vm = vmInode.withLock { $0 }
        for helper in GatewayHelper.allCases {
            let numbers = expected[helper]!
            let read = {
                String(decoding: self.contents(helper, "fds"), as: UTF8.self)
                    .split(separator: "\n").map { $0.split(separator: " ") }
            }
            _ = await eventually { read().count >= numbers.count }
            let lines = read()
            if lines.map({ Int32($0.first ?? "") }) != numbers.map(Optional.some) {
                problems.append("\(helper.name) reported \(lines)")
                continue
            }
            for line in lines {
                let place = "\(helper.name) fd \(line[0])"
                guard line.count == 2, let inode = UInt64(line[1]) else {
                    problems.append("\(place): \(line)")
                    continue
                }
                if let other = seen[inode] { problems.append("\(place) is also \(other)") }
                seen[inode] = place
                let isVM = helper == .netstack && line[0] == "3"
                if isVM ? inode != vm : !made.contains(inode) {
                    problems.append("\(place) is not a socket of this gateway")
                }
            }
        }
        return problems
    }

    /// Lets the helpers send their late records. Called after `start` returned, so a late record
    /// always reaches a running gateway, never one that is still starting.
    func release() throws {
        try Data().write(to: out.appendingPathComponent("release"))
    }

    func setRecords(_ helper: GatewayHelper, _ payloads: [[UInt8]], late: Bool = false) throws {
        let bytes = try payloads.flatMap { try GatewayWire.frame(payload: $0) }
        try Data(bytes).write(to: file(helper, late ? "late" : "records"))
    }

    func plan(
        credentials: [GatewayCredential] = [], rules: [GatewayRule] = [],
        mode: GatewayMode = .allowlist, modeRules: GatewayModeRules = GatewayModeRules()
    ) -> GatewayPlan {
        GatewayPlan(
            runID: TestCertificates.runID, mode: mode, rules: rules,
            deny: ["evil.example", "evil.example"], credentials: credentials,
            macAddress: "02:00:00:00:00:01", helpersFolder: helpers, sandboxFolder: sandbox,
            rulesFolder: self.rules, modeRules: modeRules)
    }

    /// Starts a gateway with a fresh datagram pair; returns the VM's end too.
    func start(
        _ plan: GatewayPlan? = nil, options: RunGatewayOptions = FakeGateway.fastOptions
    ) async throws(AviaryError) -> (RunGateway, Int32) {
        var fds: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_DGRAM, 0, &fds) == 0 else {
            throw AviaryError(.internal, message: "no socket pair")
        }
        let hostEnd = fds[1]
        if let id = identity(hostEnd) { vmInode.withLock { $0 = UInt64(id.1) } }
        var options = options
        let earlier = options.onDescriptorsMade
        options.onDescriptorsMade = { [made] fds in
            for fd in fds { if let id = identity(fd) { made.add(UInt64(id.1)) } }
            earlier?(fds)
        }
        let closed = Mutex(false)
        let vmEnd = HandedDescriptor(hostEnd, as: 3) {
            closed.withLock { done in
                if !done { _ = close(hostEnd) }
                done = true
            }
        }
        do {
            let gateway = try await RunGateway.start(
                plan: plan ?? self.plan(), vmEnd: vmEnd, log: { [logs] in logs.add($0) },
                records: { [records, recordStacks] in
                    recordStacks.add(Thread.current.stackSize)
                    records.add($0)
                },
                onStopped: { [stopped] in stopped.add($0) }, options: options)
            return (gateway, fds[0])
        } catch {
            vmEnd.closeParentCopy()
            close(fds[0])
            for line in logs.all where line.contains("is not a socket") { print("helper: \(line)") }
            throw error
        }
    }

    static let fastOptions = RunGatewayOptions(
        caCertificateTimeout: .seconds(5), stopGrace: .milliseconds(300))

    /// The pids of the helpers from the start lines of the log.
    var pids: [GatewayHelper: Int32] {
        var found: [GatewayHelper: Int32] = [:]
        for line in logs.all {
            for helper in GatewayHelper.allCases
            where line.hasPrefix("\(helper.name) for ") && line.contains(" started as process ") {
                found[helper] = Int32(line.split(separator: " ").last!.dropLast())
            }
        }
        return found
    }

    func contents(_ helper: GatewayHelper, _ suffix: String) -> [UInt8] {
        (try? Array(Data(contentsOf: file(helper, suffix)))) ?? []
    }

    /// The args line of a helper. `start` can return before the last helper has written it,
    /// so this waits, with a deadline, for the whole line.
    func args(_ helper: GatewayHelper) async -> String {
        _ = await eventually { contents(helper, "args").last == UInt8(ascii: "\n") }
        return String(decoding: contents(helper, "args"), as: UTF8.self)
    }
}

private func frames(_ messages: [GatewayControl]) throws -> [UInt8] {
    try messages.flatMap { try GatewayWire.frame($0).bytes }
}

private func identity(_ fd: Int32) -> (dev_t, ino_t)? {
    var info = stat()
    guard fstat(fd, &info) == 0 else { return nil }
    return (info.st_dev, info.st_ino)
}

@Suite(.serialized) struct RunGatewayTests {

    @Test func helpersStartInOrderWithTheirDescriptorsFlagsAndFirstFrames() async throws {
        let fake = try FakeGateway()
        let secret = try Secret(text: secretMarker)
        let credential = GatewayCredential(
            slot: "anthropic", header: "x-api-key",
            placeholder: "avx_ph_anthropic_0123456789abcdef",
            secret: secret)
        let rule = GatewayRule(
            id: "claude", host: "api.anthropic.com", port: 443, credential: "anthropic")
        let plan = fake.plan(credentials: [credential], rules: [rule])
        let (gateway, vm) = try await fake.start(plan)
        defer { close(vm) }
        #expect(gateway.caCertificatePEM == TestCertificates.valid)

        // Start order, from the log.
        let starts = fake.logs.all.filter { $0.contains(" started as process ") }.map {
            String($0.prefix(while: { $0 != " " }))
        }
        #expect(starts == ["av-netstack", "av-proxy", "av-injector"])

        let rulesPath = fake.rules.path
        #expect(
            await fake.args(.netstack)
                == "--vm-fd 3 --proxy-fd 4 --control-fd 5 --record-fd 6 --mac 02:00:00:00:00:01\n")
        #expect(
            await fake.args(.proxy)
                == "--netstack-fd 3 --injector-fd 4 --control-fd 5 --record-fd 6 --rules \(rulesPath) --run-id run-test-1\n"
        )
        #expect(
            await fake.args(.injector)
                == "--proxy-fd 3 --control-fd 4 --record-fd 5 --run-id run-test-1\n")
        #expect(await fake.descriptorProblems() == [])

        // An allow rule reaches the proxy and the injector, never the netstack.
        let extra = GatewayRule(id: "extra", host: "example.com")
        try gateway.push(allowRule: extra)
        await gateway.stop()

        let start = GatewayControl.start(plan.start)
        #expect(plan.start.policy.deny == ["evil.example"])
        #expect(plan.start.names == ["api.anthropic.com"])
        #expect(fake.contents(.netstack, "control") == (try frames([start, .stop(reason: nil)])))
        #expect(
            fake.contents(.proxy, "control")
                == (try frames([start, .allowRule(extra), .stop(reason: nil)])))
        #expect(
            fake.contents(.injector, "control")
                == (try frames([
                    .injectorConfig(plan.injectorConfig), start, .allowRule(extra),
                    .stop(reason: nil),
                ])))
        for (_, pid) in fake.pids { #expect(processIsGone(pid)) }
        #expect(fake.pids.count == 3)
        #expect(fake.stopped.all.isEmpty)
        // The secret went to the injector only, and to no log line.
        #expect(
            String(decoding: fake.contents(.injector, "control"), as: UTF8.self).contains(
                secretMarker))
        #expect(!fake.logs.all.contains { $0.contains(secretMarker) })
        #expect(
            fake.logs.all.contains("av-injector up")
                || fake.logs.all.contains { $0.hasSuffix("av-injector up") })
    }

    /// Review C-1: a pushed rule never replaces one. The ids are those of the agent's own
    /// rules (`AgentRules.builtIn`) and of a rule pushed before.
    @Test func aPushedRuleWithAnIDInUseIsRefusedAndNotSent() async throws {
        let fake = try FakeGateway()
        let own = ["anthropic-messages", "anthropic-count-tokens"]
        let plan = fake.plan(rules: own.map { GatewayRule(id: $0, host: "api.anthropic.com") })
        let (gateway, vm) = try await fake.start(plan)
        defer { close(vm) }
        let extra = GatewayRule(id: "extra", host: "example.com")
        try gateway.push(allowRule: extra)
        for id in own + ["extra"] {
            let error = #expect(throws: AviaryError.self) {
                try gateway.push(allowRule: GatewayRule(id: id, host: "evil.example.org"))
            }
            #expect(error?.code == .configInvalid)
            #expect(error?.message.contains(id) == true)
        }
        await gateway.stop()

        let start = GatewayControl.start(plan.start)
        #expect(
            fake.contents(.proxy, "control")
                == (try frames([start, .allowRule(extra), .stop(reason: nil)])))
        #expect(
            fake.contents(.injector, "control")
                == (try frames([
                    .injectorConfig(plan.injectorConfig), start, .allowRule(extra),
                    .stop(reason: nil),
                ])))
        #expect(fake.stopped.all.isEmpty)
    }

    /// Security negative test (review 3, A-L3): a pushed rule with a limit for a host of the
    /// bypass list is refused with the plan's message and is not sent; a host-wide one is sent.
    @Test func aPushedRuleWithLimitsForABypassHostIsRefusedAndNotSent() async throws {
        let fake = try FakeGateway()
        var plan = fake.plan(rules: [])
        plan.bypass = ["*.bank.example"]
        let (gateway, vm) = try await fake.start(plan)
        defer { close(vm) }
        let limited = [
            GatewayRule(id: "methods", host: "api.bank.example", methods: ["GET"]),
            GatewayRule(id: "schema", host: "*.bank.example", schema: "s1"),
            GatewayRule(id: "body", host: "x.bank.example", maxRequestBytes: 10),
        ]
        for rule in limited {
            let error = #expect(throws: AviaryError.self) { try gateway.push(allowRule: rule) }
            #expect(error?.code == .configInvalid)
            #expect(error?.message.contains("not inspected") == true)
            #expect(error?.message.contains("*.bank.example") == true)
        }
        let wide = GatewayRule(id: "wide", host: "api.bank.example")
        try gateway.push(allowRule: wide)
        await gateway.stop()
        let start = GatewayControl.start(plan.start)
        #expect(
            fake.contents(.proxy, "control")
                == (try frames([start, .allowRule(wide), .stop(reason: nil)])))
    }

    @Test func recordsReachTheHandlerWithTheirHelper() async throws {
        let fake = try FakeGateway()
        try fake.setRecords(
            .proxy, [caRecord(TestCertificates.valid), recordJSON("connection", connectionBody)])
        try fake.setRecords(.netstack, [recordJSON("drop-counters", dropBody)])
        try fake.setRecords(.injector, [recordJSON("alert", alertBody)])
        let (gateway, vm) = try await fake.start()
        defer { close(vm) }
        #expect(await eventually { fake.records.all.count == 3 })
        await gateway.stop()
        let byHelper = Dictionary(grouping: fake.records.all, by: \.helper)
        #expect(byHelper[.proxy]?.map(\.message.typeName) == ["connection"])
        #expect(byHelper[.netstack]?.map(\.message.typeName) == ["drop-counters"])
        #expect(byHelper[.injector]?.map(\.message.typeName) == ["alert"])
        #expect(fake.stopped.all.isEmpty)
    }

    /// The record handler runs deep into the daemon (record sink, standby clocks). On the
    /// default 512 KiB stack of a `Thread` it overflowed and stopped aviaryd; each reader
    /// thread must have the large stack.
    @Test func recordsAreHandedOnAReaderThreadWithTheLargeStack() async throws {
        let fake = try FakeGateway()
        try fake.setRecords(
            .proxy, [caRecord(TestCertificates.valid), recordJSON("connection", connectionBody)])
        try fake.setRecords(.netstack, [recordJSON("drop-counters", dropBody)])
        try fake.setRecords(.injector, [recordJSON("alert", alertBody)])
        let (gateway, vm) = try await fake.start()
        defer { close(vm) }
        #expect(await eventually { fake.recordStacks.all.count == 3 })
        await gateway.stop()
        #expect(RunGateway.readerStackSize >= 8 << 20)
        #expect(fake.recordStacks.all.allSatisfy { $0 == RunGateway.readerStackSize })
    }

    /// Security negative test: several gateways start at once while another task opens and
    /// closes descriptors without pause. A number closed twice, or closed before the spawn,
    /// would be reused by that task or by another gateway, and a helper would get a stranger
    /// descriptor. Each helper's descriptors must be its own gateway's sockets.
    @Test func helpersGetTheirOwnSocketsWhenGatewaysStartAtOnce() async throws {
        let churning = Mutex(true)
        let churn = Thread {
            while churning.withLock({ $0 }) {
                var fds: [Int32] = [-1, -1]
                if pipe(&fds) == 0 {
                    close(fds[0])
                    close(fds[1])
                }
                let file = open("/dev/null", O_RDONLY)
                if file >= 0 { close(file) }
            }
        }
        churn.start()
        defer { churning.withLock { $0 = false } }

        let fakes = try (0..<6).map { _ in try FakeGateway() }
        let started = try await withThrowingTaskGroup(
            of: (Int, RunGateway, Int32).self
        ) { group in
            for (index, fake) in fakes.enumerated() {
                group.addTask {
                    let (gateway, vm) = try await fake.start()
                    return (index, gateway, vm)
                }
            }
            return try await group.reduce(into: []) { $0.append($1) }
        }
        for (index, _, _) in started {
            #expect(await fakes[index].descriptorProblems() == [], "gateway \(index)")
        }
        for (_, gateway, vm) in started {
            await gateway.stop()
            close(vm)
        }
    }

    @Test func aDyingHelperStopsTheGatewayOnceAndEndsTheOthers() async throws {
        let fake = try FakeGateway()
        let (gateway, vm) = try await fake.start()
        defer { close(vm) }
        let pids = fake.pids
        kill(pids[.netstack]!, SIGKILL)
        #expect(await eventually { fake.stopped.all.count == 1 })
        #expect(await eventually { pids.values.allSatisfy(processIsGone) })
        try? await Task.sleep(for: .milliseconds(300))
        let messages = fake.stopped.all
        #expect(messages.count == 1)
        #expect(messages.first?.hasPrefix("network gateway stopped") == true)
        #expect(messages.first?.contains("av-netstack") == true)
        #expect(messages.first?.contains("signal 9") == true)
        #expect(throws: AviaryError.self) {
            try gateway.push(allowRule: GatewayRule(id: "x", host: "x.example"))
        }
        await gateway.stop()
        #expect(fake.stopped.all.count == 1)
    }

    // MARK: Security negative tests

    @Test func aRecordFromTheWrongHelperOrOutOfFormStopsTheGateway() async throws {
        let fake = try FakeGateway()
        // The netstack never sends exchanges: refused, and the gateway fails closed.
        try fake.setRecords(.netstack, [recordJSON("exchange", exchangeBody)], late: true)
        let (gateway, vm) = try await fake.start()
        defer { close(vm) }
        try fake.release()
        let pids = fake.pids
        #expect(await eventually { fake.stopped.all.count == 1 })
        #expect(fake.stopped.all.first?.contains("refused") == true)
        #expect(await eventually { pids.values.allSatisfy(processIsGone) })
        #expect(fake.records.all.isEmpty)
        await gateway.stop()
    }

    @Test func aSecondCACertificateIsRefused() async throws {
        let fake = try FakeGateway()
        try fake.setRecords(.proxy, [caRecord(TestCertificates.valid)])
        try fake.setRecords(.proxy, [caRecord(TestCertificates.valid)], late: true)
        let (gateway, vm) = try await fake.start()
        defer { close(vm) }
        try fake.release()
        #expect(await eventually { fake.stopped.all.count == 1 })
        #expect(gateway.caCertificatePEM == TestCertificates.valid)
        await gateway.stop()
    }

    @Test func pushRefusesARuleThatNamesACredential() async throws {
        let fake = try FakeGateway()
        let (gateway, vm) = try await fake.start()
        defer { close(vm) }
        #expect(throws: AviaryError.self) {
            try gateway.push(
                allowRule: GatewayRule(id: "x", host: "x.example", credential: "anthropic"))
        }
        #expect(throws: AviaryError.self) {
            try gateway.push(allowRule: GatewayRule(id: "x", host: "localhost"))
        }
        await gateway.stop()
        let proxyControl = String(decoding: fake.contents(.proxy, "control"), as: UTF8.self)
        #expect(!proxyControl.contains("allow-rule"))
    }

    /// Each way a start can fail, with what must be left: no helper, and none of the gateway's
    /// descriptors.
    @Test(arguments: [
        "missing-injector", "injector-dies", "no-ca", "wrong-run-ca", "not-a-ca",
        "bad-netstack-record",
        "record-before-ca",
    ])
    func aFailedStartLeavesNothingBehind(_ failure: String) async throws {
        let fake = try FakeGateway()
        var options = FakeGateway.fastOptions
        options.caCertificateTimeout = .milliseconds(800)
        let made = Collector<(Int32, dev_t, ino_t)>()
        options.onDescriptorsMade = { fds in
            for fd in fds {
                if let id = identity(fd) { made.add((fd, id.0, id.1)) }
            }
        }
        var plan = fake.plan(credentials: [
            GatewayCredential(
                slot: "s", header: "x-key", placeholder: "avx_ph_s_0123456789abcdef",
                secret: try Secret(text: secretMarker))
        ])
        switch failure {
        case "missing-injector":
            try FileManager.default.removeItem(
                at: fake.helpers.appendingPathComponent("av-injector"))
        case "injector-dies":
            try fake.script(.injector, fds: [3, 4, 5], control: 4, records: 5, body: "exit 1")
            // Long enough that the start check always sees the exit; it returns at the exit.
            options.startCheck = .seconds(5)
        case "no-ca":
            try FileManager.default.removeItem(at: fake.file(.proxy, "records"))
        case "wrong-run-ca":
            plan.runID = "run-test-2"
        case "not-a-ca":
            try fake.setRecords(.proxy, [caRecord(TestCertificates.notCA)])
        case "bad-netstack-record":
            try fake.setRecords(.netstack, [recordJSON("drop-counters", #"{"counters":null}"#)])
            options.caCertificateTimeout = .seconds(5)
            try fake.setRecords(.proxy, [])
        default:
            try fake.setRecords(
                .proxy,
                [recordJSON("connection", connectionBody), caRecord(TestCertificates.valid)])
        }
        var thrown: AviaryError?
        do {
            let (gateway, vm) = try await fake.start(plan, options: options)
            close(vm)
            await gateway.stop()
        } catch {
            thrown = error
        }
        #expect(thrown != nil)
        #expect(thrown.map { !$0.message.contains(secretMarker) } ?? true)
        #expect(!fake.logs.all.contains { $0.contains(secretMarker) })
        let pids = fake.pids
        if failure == "missing-injector" {
            #expect(thrown?.code == .notFound)
            #expect(pids.isEmpty)
        } else {
            #expect(!pids.isEmpty)
        }
        for (_, pid) in pids { #expect(processIsGone(pid)) }
        for (fd, dev, ino) in made.all {
            let now = identity(fd)
            #expect(now == nil || now! != (dev, ino), "descriptor \(fd) left open")
        }
        #expect(fake.stopped.all.isEmpty)
    }

    @Test func aBadRunIDIsRefusedBeforeAnything() async throws {
        let fake = try FakeGateway()
        for runID in ["", "a/b", String(repeating: "a", count: RunGateway.maxRunIDBytes + 1)] {
            var plan = fake.plan()
            plan.runID = runID
            await #expect(throws: AviaryError.self) { _ = try await fake.start(plan) }
        }
        #expect(fake.pids.isEmpty)
    }
}

@Suite struct HelperSandboxParameterTests {
    @Test func parametersGoBeforeTheProfileInKeyOrder() throws {
        let line = try HelperSupervisor.commandLine(
            for: HelperSpec(
                name: "h", executable: "/opt/h", arguments: ["a"], sandboxProfile: "/p/h.sb",
                sandboxParameters: ["RULES_DIR": "/r", "HELPER": "/opt/h"]))
        #expect(
            line.argv == [
                "/usr/bin/sandbox-exec", "-D", "HELPER=/opt/h", "-D", "RULES_DIR=/r", "-f",
                "/p/h.sb", "/opt/h", "a",
            ])
    }

    @Test func badParametersAreRefused() {
        let bad: [[String: String]] = [
            ["lower": "x"], ["A=B": "x"], ["HELPER": ""], ["HELPER": "a\0b"], ["-f": "x"],
        ]
        for parameters in bad {
            #expect(throws: AviaryError.self) {
                try HelperSupervisor.commandLine(
                    for: HelperSpec(
                        name: "h", executable: "/opt/h", sandboxProfile: "/p/h.sb",
                        sandboxParameters: parameters))
            }
        }
        #expect(throws: AviaryError.self) {
            try HelperSupervisor.commandLine(
                for: HelperSpec(
                    name: "h", executable: "/opt/h", sandboxParameters: ["HELPER": "/h"]))
        }
    }
}

// Premium plan ruling G5, amendment C53: a renewed linked token goes to av-injector only.
extension RunGatewayTests {
    private static func credentialPlan(_ fake: FakeGateway) throws -> GatewayPlan {
        let credential = GatewayCredential(
            slot: "anthropic", header: "authorization", prefix: "Bearer ",
            placeholder: "avx_ph_anthropic_0123456789abcdef",
            secret: try Secret(text: "sk-ant-oat01-FIRST-0123"))
        let rule = GatewayRule(
            id: "claude", host: "api.anthropic.com", port: 443, credential: "anthropic")
        // A name only a rule holds: it is no slot of the injector-config.
        let ruleOnly = GatewayRule(
            id: "code", host: "api.github.com", port: 443, credential: "github")
        return fake.plan(credentials: [credential], rules: [rule, ruleOnly])
    }

    @Test func aNewCredentialGoesToTheInjectorOnlyAndItsFrameIsZeroed() async throws {
        let fake = try FakeGateway()
        let plan = try Self.credentialPlan(fake)
        let sentTo = Collector<GatewayHelper>()
        let held = Collector<GatewayFrame>()
        var options = FakeGateway.fastOptions
        options.onControlSend = { sentTo.add($0) }
        options.onSetCredentialFrame = { held.add($0) }
        let (gateway, vm) = try await fake.start(plan, options: options)
        defer { close(vm) }
        let before = sentTo.all.count
        try gateway.push(setCredential: "anthropic", secret: try Secret(text: secretMarker))
        #expect(Array(sentTo.all.dropFirst(before)) == [.injector])
        // Security: the frame the gateway sent holds only zeros once the push returns.
        let frame = try #require(held.all.first)
        #expect(frame.bytes.allSatisfy { $0 == 0 })
        #expect(gateway.livePolicy() != nil)
        await gateway.stop()

        let injector = String(decoding: fake.contents(.injector, "control"), as: UTF8.self)
        #expect(
            injector.contains(
                #"{"version":1,"type":"set-credential","body":{"slot":"anthropic","secret":"\#(secretMarker)"}}"#
            ))
        for helper in [GatewayHelper.proxy, .netstack] {
            let control = String(decoding: fake.contents(helper, "control"), as: UTF8.self)
            #expect(!control.contains("set-credential"))
            #expect(!control.contains(secretMarker))
        }
    }

    /// Security: a slot the plan does not name is refused before anything is written, and the
    /// error never names the secret.
    @Test func anUnknownSlotIsRefusedBeforeAnyWrite() async throws {
        let fake = try FakeGateway()
        let plan = try Self.credentialPlan(fake)
        let sentTo = Collector<GatewayHelper>()
        let held = Collector<GatewayFrame>()
        var options = FakeGateway.fastOptions
        options.onControlSend = { sentTo.add($0) }
        options.onSetCredentialFrame = { held.add($0) }
        let (gateway, vm) = try await fake.start(plan, options: options)
        defer { close(vm) }
        let before = sentTo.all.count
        // Security: "github" is a slot name of the live policy, but only a rule holds it.
        #expect(try #require(gateway.livePolicy()).credentialSlots.contains("github"))
        for slot in ["github", "Anthropic", ""] {
            let error = #expect(throws: AviaryError.self) {
                try gateway.push(setCredential: slot, secret: try Secret(text: secretMarker))
            }
            #expect(error?.code == .notFound)
            let message = error?.message ?? ""
            #expect(!message.contains(secretMarker))
        }
        #expect(sentTo.all.count == before)
        #expect(held.all.isEmpty)
        #expect(gateway.livePolicy() != nil)
        await gateway.stop()
        let injector = String(decoding: fake.contents(.injector, "control"), as: UTF8.self)
        #expect(!injector.contains("set-credential"))
        #expect(!injector.contains(secretMarker))
    }

    /// Security: a gateway that is not running takes no new credential.
    @Test func aGatewayThatIsNotRunningTakesNoCredential() async throws {
        let fake = try FakeGateway()
        let (gateway, vm) = try await fake.start(try Self.credentialPlan(fake))
        defer { close(vm) }
        await gateway.stop()
        let error = #expect(throws: AviaryError.self) {
            try gateway.push(setCredential: "anthropic", secret: try Secret(text: secretMarker))
        }
        #expect(error?.code == .invalidState)
        let message = error?.message ?? ""
        #expect(!message.contains(secretMarker))
        let injector = String(decoding: fake.contents(.injector, "control"), as: UTF8.self)
        #expect(!injector.contains("set-credential"))
    }
}
