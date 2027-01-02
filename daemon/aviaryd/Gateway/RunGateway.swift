import AviaryCredentials
import AviaryKit
import Darwin
import Foundation
import Synchronization

// One VM's network gateway: `av-netstack`, `av-proxy`
// and `av-injector`, each under `sandbox-exec` with its own profile, an empty environment and
// only the descriptors listed below.
//
//   av-netstack  3 VM end (datagram)   4 proxy link   5 control   6 records
//   av-proxy     3 netstack link       4 injector link 5 control  6 records
//   av-injector  3 proxy link          4 control      5 records
//
// Control order: netstack gets start, then only stop. The proxy gets start, then allow-rule
// and stop; its first record is the run CA certificate. The injector gets injector-config, then
// start, then allow-rule and stop.

/// The agent's own rules for each network mode: the plain rules for `allowlist`,
/// the opened ones for `open`. A live switch sends the set of the new mode.
public struct GatewayModeRules: Sendable, Equatable {
    public var allowlist: [GatewayRule]
    public var open: [GatewayRule]
    /// The rule ids and Mac loopback ports of the run's MCP servers. Sent only
    /// in mode `agent-mcp`; every other mode sends an empty set and the helpers clear theirs.
    public var mcp: GatewayMcp

    public init(
        allowlist: [GatewayRule] = [], open: [GatewayRule] = [], mcp: GatewayMcp = GatewayMcp()
    ) {
        self.allowlist = allowlist
        self.open = open
        self.mcp = mcp
    }

    /// The MCP part for `mode`: the run's in `agent-mcp`, empty in every other mode.
    func mcp(for mode: GatewayMode) -> GatewayMcp {
        mode == .agentMcp ? mcp : GatewayMcp()
    }

    /// `blocked` sends the plain rules: their ids are the only rules that hold.
    func rules(for mode: GatewayMode) -> [GatewayRule] {
        switch mode {
        case .open: open
        case .allowlist, .blocked, .agentMcp: allowlist
        }
    }
}

/// What a VM's gateway enforces, made from the run's `network` block.
public struct GatewayPlan: Sendable {
    /// The run's id. It names the CA ("Aviary Run <id>"): 1 to 53 bytes of `[A-Za-z0-9._-]`.
    public var runID: String
    public var mode: GatewayMode
    /// The allow rules, with every default filled in.
    public var rules: [GatewayRule]
    /// `run.network.deny` and the always-blocked hosts, merged.
    public var deny: [String]
    /// `run.network.allowPrivate`, CIDR ranges.
    public var allowPrivate: [String]
    /// The run's credentials. A rule names one by its slot.
    public var credentials: [GatewayCredential]
    /// The VM's MAC address, for `av-netstack --mac`.
    public var macAddress: String
    /// The folder with `av-netstack`, `av-proxy` and `av-injector`.
    public var helpersFolder: URL
    /// The folder with `netstack.sb`, `proxy.sb` and `injector.sb`.
    public var sandboxFolder: URL
    /// The model API rules folder `av-proxy --rules` reads.
    public var rulesFolder: URL
    /// The agent's own rules for both modes, kept for a live switch.
    public var modeRules: GatewayModeRules
    /// The firewall ranges av-injector blocks, from `FirewallRanges.resolve`. Sent
    /// in `block-ranges` frames between the injector's config and its start.
    public var blockRanges: [GatewayBlockRange] = []
    /// `run.network.tlsPassthrough`, the bypass list, in the start of all helpers.
    public var bypass: [String] = []
    /// The Mac loopback port of av-registry, or 0 when the cache is off. Sent in the
    /// start of every helper; the gateway opens the forward only for a run whose policy allows
    /// the registry.
    public var registryPort: Int = 0
    /// `run.agent.fold`: `off`, `rules` or `model`, in the start of av-proxy.
    public var fold: String = "off"
    /// `run.maxModelCalls`, in the start of the helpers; nil is no limit.
    public var maxModelCalls: Int?
    /// Called once when the run asks for one more call to a model than that.
    public var onModelCallLimit: (@Sendable () -> Void)?
    /// Called with whose ceiling the model gateway named when it refused a call.
    public var onModelGatewayCeiling: (@Sendable (String) -> Void)?

    public init(
        runID: String, mode: GatewayMode, rules: [GatewayRule] = [], deny: [String] = [],
        allowPrivate: [String] = [], credentials: [GatewayCredential] = [], macAddress: String,
        helpersFolder: URL, sandboxFolder: URL, rulesFolder: URL,
        modeRules: GatewayModeRules = GatewayModeRules()
    ) {
        self.modeRules = modeRules
        self.runID = runID
        self.mode = mode
        self.rules = rules
        self.deny = deny
        self.allowPrivate = allowPrivate
        self.credentials = credentials
        self.macAddress = macAddress
        self.helpersFolder = helpersFolder
        self.sandboxFolder = sandboxFolder
        self.rulesFolder = rulesFolder
    }

    /// The `start` message: the rules' hosts as names, in rule order, each once.
    public var start: GatewayStart {
        var seen = Set<String>()
        let names = rules.map(\.host).filter { seen.insert($0).inserted }
        var denySeen = Set<String>()
        let deny = self.deny.filter { denySeen.insert($0).inserted }
        // A blocked start names the agent's own rules, the only ones that hold.
        // Ids the plan's rules do not hold are left out; the helpers refuse them.
        let held = Set(rules.map(\.id))
        let agentRuleIds =
            mode == .blocked || mode == .agentMcp
            ? modeRules.allowlist.map(\.id).filter { held.contains($0) } : []
        // The MCP ids the plan's rules do not hold are left out, as above.
        var mcp = modeRules.mcp(for: mode)
        mcp.ruleIds = mcp.ruleIds.filter { held.contains($0) }
        var start = GatewayStart(
            mode: mode, names: names,
            policy: GatewayPolicy(
                rules: rules, deny: deny, allowPrivate: allowPrivate, bypass: bypass),
            agentRuleIds: agentRuleIds, mcp: mcp, registryPort: registryPort, fold: fold)
        start.maxModelCalls = maxModelCalls
        return start
    }

    public var injectorConfig: GatewayInjectorConfig {
        GatewayInjectorConfig(
            credentials: credentials, allowPrivate: allowPrivate, blockRanges: blockRanges.count)
    }
}

/// Test hooks. Not for the daemon.
struct RunGatewayOptions: Sendable {
    /// Called with every descriptor the gateway made, before any helper starts.
    var onDescriptorsMade: (@Sendable ([Int32]) -> Void)?
    var caCertificateTimeout: Duration = RunGateway.caCertificateTimeout
    var stopGrace: Duration = RunGateway.stopGrace
    var startCheck: Duration = RunGateway.startCheck
    /// Called with the helper of each control message, before it is written. For tests of order.
    var onControlSend: (@Sendable (GatewayHelper) -> Void)?
    /// Called with the frame of a `set-credential` before it is sent, so a test can see that
    /// its bytes are zeroed afterwards.
    var onSetCredentialFrame: (@Sendable (GatewayFrame) -> Void)?
}

/// One VM's three gateway helpers.
public final class RunGateway: Sendable {
    /// How long the start waits for the proxy's CA certificate. 10 seconds.
    public static let caCertificateTimeout: Duration = .seconds(10)
    /// How long the start waits for the last helper to end at once, for example on a bad
    /// argument. 300 ms. A helper that dies later fires `onStopped`.
    public static let startCheck: Duration = .milliseconds(300)
    /// The time between the stop message and SIGTERM, and between SIGTERM and SIGKILL. 2 seconds each.
    public static let stopGrace: Duration = .seconds(2)
    /// How long a control write may block on a full channel. 2 seconds.
    public static let controlWriteTimeout = 2
    /// How long `stop` waits for the record readers to drain. 2 seconds.
    public static let readerDrain: Duration = .seconds(2)
    /// How long a closed record channel of a live helper is given before it counts as a fault.
    /// 500 ms, so the helper's exit status wins when it is ending anyway.
    static let closedChannelGrace: Duration = .milliseconds(500)
    /// The stack of each record reader thread. The handler of a record runs on this thread and
    /// reaches the record sink, the standby clocks and the clock of the system; the default
    /// stack of a `Thread` (512 KiB) overflowed there and stopped aviaryd.
    /// 8 MiB matches the main thread.
    public static let readerStackSize = 8 << 20
    /// The start of the message when a gateway ends on its own.
    public static let stoppedMessage = "network gateway stopped"
    /// The longest run id: a CA common name is at most 64 bytes ("Aviary Run " is 11).
    public static let maxRunIDBytes = 64 - GatewayWire.caCommonNamePrefix.utf8.count

    private enum Phase {
        case starting
        case running
        case stopping
        case stopped
    }

    private struct State {
        var phase: Phase = .starting
        var helpers: [GatewayHelper: HelperProcess] = [:]
        var caCertificate: String?
        var caWaiter: CheckedContinuation<Void, Never>?
        var startFault: String?
        var fired = false
        /// The rules the helpers hold: the plan's and every rule pushed since, oldest first.
        var rules: [LiveRule] = []
        var mode: GatewayMode = .allowlist
        /// The names of the plan's credential slots. Never a secret or a placeholder.
        var credentialSlots: [String] = []
        /// The slots the injector-config named: the plan's credentials only, never a name only
        /// a rule holds. Only these take `set-credential`.
        var injectorSlots: Set<String> = []
        var modeRules = GatewayModeRules()
        /// The plan's bypass list. It does not change during the run.
        var bypass: [String] = []
    }

    /// One rule of the live gateway.
    public struct LiveRule: Sendable, Equatable {
        public var rule: GatewayRule
        /// Pushed after the start (`push(allowRule:)`), not part of the start configuration.
        public var addedDuringRun: Bool

        public init(rule: GatewayRule, addedDuringRun: Bool) {
            self.rule = rule
            self.addedDuringRun = addedDuringRun
        }

        public var hasCredential: Bool { !(rule.credential ?? "").isEmpty }
        /// Only a rule added during the run, and without a credential, can be removed.
        public var removable: Bool { addedDuringRun && !hasCredential }
    }

    /// The rules and the mode of a running gateway, for `runPolicy`.
    public struct LivePolicy: Sendable, Equatable {
        public var mode: GatewayMode
        public var rules: [LiveRule]
        public var credentialSlots: [String]

        public init(mode: GatewayMode, rules: [LiveRule], credentialSlots: [String]) {
            self.mode = mode
            self.rules = rules
            self.credentialSlots = credentialSlots
        }
    }

    public let runID: String
    private let state = Mutex(State())
    private let supervisor: HelperSupervisor
    private let descriptors = DescriptorSet()
    private let channels: Mutex<[GatewayHelper: ControlChannel]> = Mutex([:])
    /// Held across a mode switch: the change of state and the three sends are one step.
    private let modeLock = Mutex(())
    private let readers: Mutex<[RecordReader]> = Mutex([])
    private let readersDone = DispatchGroup()
    private let pacer = RecordPacer()
    private let log: @Sendable (String) -> Void
    private let records: @Sendable (GatewayRecord) -> Void
    /// Released when the gateway's helpers end, so a reader that waits for room in the record
    /// sink goes on and can end.
    private let recordRelease: RecordRelease
    /// Where `browser-cookie-seen` records go: the run's encrypted store. Nil drops them.
    private let cookieSink = Mutex<(@Sendable (GatewayBrowserCookieSeen) -> Void)?>(nil)
    private let onStopped: @Sendable (String) -> Void
    private let onModelCallLimit: (@Sendable () -> Void)?
    private let onModelGatewayCeiling: (@Sendable (String) -> Void)?
    private let options: RunGatewayOptions

    /// Internal for tests of the record routing (missing test 4).
    init(
        runID: String, log: @escaping @Sendable (String) -> Void,
        records: @escaping @Sendable (GatewayRecord) -> Void,
        onStopped: @escaping @Sendable (String) -> Void, options: RunGatewayOptions,
        onModelCallLimit: (@Sendable () -> Void)? = nil,
        onModelGatewayCeiling: (@Sendable (String) -> Void)? = nil
    ) {
        self.runID = runID
        self.log = log
        // The records closure may block its reader thread while the sink's queue is full
        // The release lets that reader go once the gateway stops.
        let release = RecordRelease()
        self.recordRelease = release
        self.records = { record in
            RecordRelease.$current.withValue(release) { records(record) }
        }
        self.onStopped = onStopped
        self.onModelCallLimit = onModelCallLimit
        self.onModelGatewayCeiling = onModelGatewayCeiling
        self.options = options
        self.supervisor = HelperSupervisor { line in
            log("\(line.helper)[\(line.pid)]: \(line.text)")
        }
    }

    /// The run CA certificate in PEM, for the VM's trust store. Set once the start is through.
    public var caCertificatePEM: String {
        state.withLock { $0.caCertificate } ?? ""
    }

    /// Starts the gateway of one VM and returns once `av-proxy` has sent its CA certificate.
    ///
    /// - Parameters:
    ///   - vmEnd: the host end of the VM's datagram socket pair. Its owner's `closeParentCopy`
    ///     runs once `av-netstack` runs; when the start fails before that, it stays with the
    ///     caller.
    ///   - log: helper standard error lines and the gateway's start and end, for the daemon log.
    ///     No line holds a secret.
    ///   - records: every record the helpers send, decoded and checked, on a background thread.
    ///   - onStopped: called once when the gateway ends on its own after the start (a helper
    ///     died, or sent a record that was refused), with a message that starts with
    ///     "network gateway stopped". The other helpers are stopped too.
    /// A failed start leaves no helper and no descriptor of its own behind.
    public static func start(
        plan: GatewayPlan, vmEnd: HandedDescriptor,
        log: @escaping @Sendable (String) -> Void = { _ in },
        records: @escaping @Sendable (GatewayRecord) -> Void = { _ in },
        onStopped: @escaping @Sendable (String) -> Void = { _ in }
    ) async throws(AviaryError) -> RunGateway {
        try await start(
            plan: plan, vmEnd: vmEnd, log: log, records: records, onStopped: onStopped,
            options: RunGatewayOptions())
    }

    static func start(
        plan: GatewayPlan, vmEnd: HandedDescriptor,
        log: @escaping @Sendable (String) -> Void,
        records: @escaping @Sendable (GatewayRecord) -> Void,
        onStopped: @escaping @Sendable (String) -> Void,
        options: RunGatewayOptions
    ) async throws(AviaryError) -> RunGateway {
        try checkRunID(plan.runID)
        let paths = try Paths(plan: plan)
        let frames: [GatewayHelper: [GatewayFrame]]
        do {
            let start = try GatewayWire.frame(.start(plan.start))
            var injector = [try GatewayWire.frame(.injectorConfig(plan.injectorConfig))]
            for part in try GatewayBlockRanges.parts(plan.blockRanges) {
                injector.append(try GatewayWire.frame(.blockRanges(part)))
            }
            injector.append(start)
            frames = [
                .netstack: [start],
                .proxy: [start],
                .injector: injector,
            ]
        } catch {
            throw AviaryError(
                .configInvalid, message: "The network plan of \(plan.runID) was refused: \(error)")
        }
        let gateway = RunGateway(
            runID: plan.runID, log: log, records: records, onStopped: onStopped, options: options,
            onModelCallLimit: plan.onModelCallLimit,
            onModelGatewayCeiling: plan.onModelGatewayCeiling)
        gateway.state.withLock { state in
            state.rules = plan.start.policy.rules.map { LiveRule(rule: $0, addedDuringRun: false) }
            state.mode = plan.mode
            state.credentialSlots = Self.slotNames(plan)
            state.injectorSlots = Set(plan.credentials.map(\.slot))
            state.modeRules = plan.modeRules
            state.bypass = plan.bypass
        }
        do throws(AviaryError) {
            try await gateway.launch(plan: plan, paths: paths, frames: frames, vmEnd: vmEnd)
        } catch {
            await gateway.tearDown()
            throw error
        }
        return gateway
    }

    /// The slots of the plan's credentials and of its rules, by name, without duplicates.
    private static func slotNames(_ plan: GatewayPlan) -> [String] {
        var names: [String] = []
        for name in plan.credentials.map(\.slot) + plan.rules.compactMap(\.credential)
        where !name.isEmpty && !names.contains(name) {
            names.append(name)
        }
        return names
    }

    /// The rules and the mode now in force, or nil when the gateway is not running.
    public func livePolicy() -> LivePolicy? {
        state.withLock { state in
            guard state.phase == .running else { return nil }
            return LivePolicy(
                mode: state.mode, rules: state.rules, credentialSlots: state.credentialSlots)
        }
    }

    static func checkRunID(_ runID: String) throws(AviaryError) {
        let bytes = Array(runID.utf8)
        let allowed = bytes.allSatisfy { b in
            (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A) || (b >= 0x30 && b <= 0x39)
                || b == 0x2E || b == 0x5F || b == 0x2D
        }
        guard !bytes.isEmpty, bytes.count <= maxRunIDBytes, allowed else {
            throw AviaryError(
                .configInvalid,
                message: "The run id is not 1 to \(maxRunIDBytes) bytes of letters, digits, "
                    + "dots, underscores and hyphens, so it cannot name a run CA.")
        }
    }

    /// The real paths of the helpers, their profiles and the rules folder.
    struct Paths {
        var helpers: [GatewayHelper: String] = [:]
        var profiles: [GatewayHelper: String] = [:]
        var helpersFolder: String
        var rulesFolder: String

        init(plan: GatewayPlan) throws(AviaryError) {
            guard let folder = Self.real(plan.helpersFolder.path) else {
                throw AviaryError(
                    .notFound,
                    message: "The network helpers folder \(plan.helpersFolder.path) is missing.")
            }
            helpersFolder = folder
            guard let rules = Self.real(plan.rulesFolder.path) else {
                throw AviaryError(
                    .notFound,
                    message: "The model API rules folder \(plan.rulesFolder.path) is missing.")
            }
            rulesFolder = rules
            for helper in GatewayHelper.allCases {
                let path = plan.helpersFolder.appendingPathComponent(helper.name).path
                guard let real = Self.real(path),
                    FileManager.default.isExecutableFile(atPath: real)
                else {
                    throw AviaryError(
                        .notFound,
                        message: "The network helper \(path) is missing, so the VM would have "
                            + "no network.")
                }
                helpers[helper] = real
                let profile = plan.sandboxFolder.appendingPathComponent(helper.profileName).path
                guard let realProfile = Self.real(profile) else {
                    throw AviaryError(
                        .notFound, message: "The sandbox profile \(profile) is missing.")
                }
                profiles[helper] = realProfile
            }
        }

        static func real(_ path: String) -> String? {
            guard let resolved = realpath(path, nil) else { return nil }
            defer { free(resolved) }
            return String(cString: resolved)
        }
    }

    // MARK: Start

    private func launch(
        plan: GatewayPlan, paths: Paths, frames: [GatewayHelper: [GatewayFrame]],
        vmEnd: HandedDescriptor
    ) async throws(AviaryError) {
        let netstackProxy = try descriptors.pair()
        let proxyInjector = try descriptors.pair()
        var controls: [GatewayHelper: (parent: Int32, child: Int32)] = [:]
        var recordEnds: [GatewayHelper: (parent: Int32, child: Int32)] = [:]
        for helper in GatewayHelper.allCases {
            let control = try descriptors.pair()
            // aviaryd only writes control frames and only reads records.
            _ = shutdown(control.parent, SHUT_RD)
            var timeout = timeval(tv_sec: Self.controlWriteTimeout, tv_usec: 0)
            _ = setsockopt(
                control.parent, SOL_SOCKET, SO_SNDTIMEO, &timeout,
                socklen_t(MemoryLayout<timeval>.size))
            controls[helper] = control
            let record = try descriptors.pair()
            _ = shutdown(record.parent, SHUT_WR)
            recordEnds[helper] = record
        }
        options.onDescriptorsMade?(descriptors.all)

        channels.withLock { channels in
            for (helper, control) in controls {
                channels[helper] = ControlChannel(fd: control.parent, descriptors: descriptors)
            }
        }
        for helper in GatewayHelper.allCases {
            guard let end = recordEnds[helper]?.parent else { continue }
            startReader(helper, fd: end)
        }

        func handed(_ fd: Int32, _ number: Int32) -> HandedDescriptor {
            HandedDescriptor(fd, as: number) { [descriptors] in descriptors.close(fd) }
        }
        let specs: [(GatewayHelper, [String], [HandedDescriptor], [String: String])] = [
            (
                .netstack,
                [
                    "--vm-fd", "3", "--proxy-fd", "4", "--control-fd", "5", "--record-fd", "6",
                    "--mac", plan.macAddress,
                ],
                [
                    HandedDescriptor(
                        vmEnd.descriptor, as: 3, closeParentCopy: vmEnd.closeParentCopy),
                    handed(netstackProxy.child, 4), handed(controls[.netstack]!.child, 5),
                    handed(recordEnds[.netstack]!.child, 6),
                ],
                ["HELPER": paths.helpers[.netstack]!]
            ),
            (
                .proxy,
                [
                    "--netstack-fd", "3", "--injector-fd", "4", "--control-fd", "5",
                    "--record-fd", "6", "--rules", paths.rulesFolder, "--run-id", plan.runID,
                ],
                [
                    handed(netstackProxy.parent, 3), handed(proxyInjector.child, 4),
                    handed(controls[.proxy]!.child, 5), handed(recordEnds[.proxy]!.child, 6),
                ],
                ["HELPER": paths.helpers[.proxy]!, "RULES_DIR": paths.rulesFolder]
            ),
            (
                .injector,
                [
                    "--proxy-fd", "3", "--control-fd", "4", "--record-fd", "5", "--run-id",
                    plan.runID,
                ],
                [
                    handed(proxyInjector.parent, 3), handed(controls[.injector]!.child, 4),
                    handed(recordEnds[.injector]!.child, 5),
                ],
                ["HELPER": paths.helpers[.injector]!, "HELPER_DIR": paths.helpersFolder]
            ),
        ]

        for (helper, arguments, handedDescriptors, parameters) in specs {
            let spec = HelperSpec(
                name: helper.name, executable: paths.helpers[helper]!, arguments: arguments,
                environment: [:], descriptors: handedDescriptors,
                sandboxProfile: paths.profiles[helper], sandboxParameters: parameters)
            let process = try await supervisor.start(spec) { [weak self] _, exit in
                self?.helperExited(helper, exit)
            }
            state.withLock { $0.helpers[helper] = process }
            log("\(helper.name) for \(runID) started as process \(process.pid).")
            for frame in frames[helper] ?? [] {
                try send(frame, to: helper)
            }
            if let fault = state.withLock({ $0.startFault }) {
                throw AviaryError(.internal, message: fault)
            }
        }

        // Av-proxy makes the CA and sends its certificate as its first record.
        let timeout = options.caCertificateTimeout
        let timer = Task { [weak self] in
            // A cancelled timer must not fail the start: the CA came in time.
            guard (try? await Task.sleep(for: timeout)) != nil else { return }
            self?.startFailed("\(GatewayHelper.proxy.name) sent no CA certificate in time.")
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let ready = state.withLock { state -> Bool in
                if state.caCertificate != nil || state.startFault != nil { return true }
                state.caWaiter = continuation
                return false
            }
            if ready { continuation.resume() }
        }
        timer.cancel()

        // The start check: the injector started last, so it gets `startCheck` to show that it
        // ends at once. Then a helper that has already ended fails the start, also when its
        // exit has not been reported yet.
        let helpers = state.withLock { $0.helpers }
        if state.withLock({ $0.startFault == nil }), let injector = helpers[.injector] {
            _ = await injector.waitForExit(timeout: options.startCheck)
        }
        let dead = GatewayHelper.allCases.first { helper in
            guard let process = helpers[helper] else { return true }
            return process.exit != nil || Self.hasEnded(process.pid)
        }
        let outcome: String? = state.withLock { state in
            if let fault = state.startFault { return fault }
            if let dead { return "\(dead.name) ended at once." }
            state.phase = .running
            return nil
        }
        if let outcome {
            throw AviaryError(
                .internal,
                message: "The network gateway of \(runID) did not start: \(outcome) The VM "
                    + "would have no network. The helpers' last lines are in the daemon's log.")
        }
        log("The network gateway of \(runID) runs.")
    }

    /// Ends a start that failed: every helper, every reader and every descriptor.
    private func tearDown() async {
        let helpers = state.withLock { state in
            state.phase = .stopping
            return Array(state.helpers.values)
        }
        await withTaskGroup(of: Void.self) { group in
            for helper in helpers {
                group.addTask { [supervisor] in
                    await supervisor.stop(helper, grace: .milliseconds(500))
                }
            }
        }
        await endReaders(drain: .zero)
        descriptors.closeAll()
        state.withLock { $0.phase = .stopped }
    }

    /// Fails the start with `fault`. False when the start is already over.
    @discardableResult
    private func startFailed(_ fault: String) -> Bool {
        let (starting, waiter) = state.withLock {
            state -> (Bool, CheckedContinuation<Void, Never>?) in
            guard state.phase == .starting else { return (false, nil) }
            if state.startFault == nil { state.startFault = fault }
            defer { state.caWaiter = nil }
            return (true, state.caWaiter)
        }
        waiter?.resume()
        return starting
    }

    /// A fault of a helper: during the start it fails the start; after it, it stops the gateway
    /// once. One decision under the lock, so no fault falls between the two.
    private func fault(_ text: String, ended: Bool = false) {
        if !startFailed(text) { fail(text, ended: ended) }
    }

    /// True when the process has ended, reaped or not. It is not reaped here.
    static func hasEnded(_ pid: Int32) -> Bool {
        var info = siginfo_t()
        info.si_pid = 0
        let result = waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT)
        if result == -1 { return errno == ECHILD }
        return info.si_pid == pid
    }

    // MARK: Control

    /// Adds an allow rule to the running gateway (`aviary allow`). It goes to
    /// `av-proxy` and `av-injector`; `av-netstack` takes no rule. A rule that names a
    /// credential is refused, and so is a rule with a limit for a host of the bypass
    /// list. So is a rule whose id the gateway already holds,
    /// from the plan or from an earlier push: a pushed rule never replaces one.
    public func push(allowRule rule: GatewayRule) throws(AviaryError) {
        if let credential = rule.credential, !credential.isEmpty {
            throw AviaryError(
                .configInvalid,
                message: "A rule added to a running gateway cannot name a credential.")
        }
        // A limit for a host of the bypass list could never hold. av-proxy and
        // av-injector refuse the rule too.
        let bypass = state.withLock { $0.bypass }
        if let why = GatewayBypass.conflict(rule, bypass: bypass) {
            throw AviaryError(.configInvalid, message: why)
        }
        let frame: GatewayFrame
        do {
            frame = try GatewayWire.frame(.allowRule(rule))
        } catch {
            throw AviaryError(.configInvalid, message: "The allow rule was refused: \(error)")
        }
        // The mode lock orders the push with a switch of mode, so no Allow goes out after a
        // switch to `blocked` has begun.
        try modeLock.withLock { _ throws(AviaryError) -> Void in
            // The id is taken before the send, so two pushes of one id cannot both go out.
            let outcome: AllowOutcome = state.withLock { state in
                guard state.phase == .running else { return .notRunning }
                // Mode agent-mcp is blocked plus the MCP servers.
                guard state.mode != .blocked && state.mode != .agentMcp else { return .blocked }
                guard !state.rules.contains(where: { $0.rule.id == rule.id }) else {
                    return .idInUse
                }
                state.rules.append(LiveRule(rule: rule, addedDuringRun: true))
                return .taken
            }
            switch outcome {
            case .notRunning:
                throw AviaryError(
                    .invalidState, message: "The network gateway of \(runID) is not running.")
            case .blocked:
                throw AviaryError(
                    .invalidState, message: Self.allowWhileBlockedMessage)
            case .idInUse:
                throw AviaryError(
                    .configInvalid,
                    message: "The run already has a rule with the id \(rule.id). "
                        + "Give the new rule another id.")
            case .taken:
                break
            }
            do throws(AviaryError) {
                try send(frame, to: .proxy)
                try send(frame, to: .injector)
            } catch {
                // The two helpers may now disagree, so the gateway fails closed.
                fail("could not take a new rule (\(error.message))")
                throw error
            }
        }
    }

    private enum AllowOutcome { case notRunning, blocked, idInUse, taken }

    /// The refusal of an Allow while the network mode is `blocked`.
    public static let allowWhileBlockedMessage =
        "The network is Blocked: only the agent's own service can be reached, so no host can be "
        + "allowed. Switch the network to Allowlist first."

    /// Takes a rule that was added during the run out of the running gateway. It
    /// goes to `av-proxy` and `av-injector`. Refused: an id the gateway does not hold
    /// (`notFound`), a rule of the start configuration, a rule with a credential, and a gateway
    /// that is not running (`invalidState`). A removal counts for new requests; an open
    /// connection goes on. When a helper does not take the message, the gateway fails closed.
    public func push(removeRule id: String) throws(AviaryError) {
        let frame: GatewayFrame
        do {
            frame = try GatewayWire.frame(.removeRule(id: id))
        } catch {
            throw AviaryError(.invalidState, message: "The rule id was refused: \(error)")
        }
        let refusal: AviaryError? = state.withLock { state in
            guard state.phase == .running else {
                return AviaryError(
                    .invalidState, message: "The network gateway of \(runID) is not running.")
            }
            guard let index = state.rules.firstIndex(where: { $0.rule.id == id }) else {
                return AviaryError(.notFound, message: "The run has no rule with the id \(id).")
            }
            let held = state.rules[index]
            guard held.addedDuringRun else {
                return AviaryError(
                    .invalidState,
                    message: "The rule \(id) is part of the run's configuration and cannot be "
                        + "removed while the run is live.")
            }
            guard !held.hasCredential else {
                return AviaryError(
                    .invalidState, message: "The rule \(id) has a credential and cannot be removed."
                )
            }
            // Taken out before the send, so two removals of one id cannot both go out.
            state.rules.remove(at: index)
            return nil
        }
        if let refusal { throw refusal }
        do throws(AviaryError) {
            try send(frame, to: .proxy)
            try send(frame, to: .injector)
        } catch {
            // The two helpers may now disagree, so the gateway fails closed.
            fail("could not take a rule away (\(error.message))")
            throw error
        }
    }

    /// Switches the live network mode and returns the mode it replaces. The
    /// message carries the agent's own rules for the new mode, and the gateway's
    /// own copy of those rules is replaced by id at the same time.
    ///
    /// One lock covers the change and the three sends, so two calls cannot interleave. The order
    /// keeps every partial state the stricter one: to `allowlist` or `blocked` the injector
    /// first, then the proxy, then the netstack; to `open` the proxy first, then the injector,
    /// then the netstack. The netstack takes the mode for its DNS.
    /// Refused when the gateway is not running. When a helper does not take the message the
    /// gateway fails closed.
    @discardableResult
    public func push(setMode mode: GatewayMode) throws(AviaryError) -> GatewayMode {
        try modeLock.withLock { _ throws(AviaryError) -> GatewayMode in
            let found: ([GatewayRule], GatewayMcp)? = state.withLock { state in
                state.phase == .running
                    ? (state.modeRules.rules(for: mode), state.modeRules.mcp(for: mode)) : nil
            }
            guard let (rules, mcp) = found else {
                throw AviaryError(
                    .invalidState, message: "The network gateway of \(runID) is not running.")
            }
            let frame: GatewayFrame
            do {
                frame = try GatewayWire.frame(.setMode(mode: mode, agentRules: rules, mcp: mcp))
            } catch {
                throw AviaryError(.invalidState, message: "The mode was refused: \(error)")
            }
            let order: [GatewayHelper] =
                mode == .open ? [.proxy, .injector, .netstack] : [.injector, .proxy, .netstack]
            do throws(AviaryError) {
                for helper in order { try send(frame, to: helper) }
            } catch {
                fail("could not take a new mode (\(error.message))")
                throw error
            }
            return state.withLock { state in
                let old = state.mode
                state.mode = mode
                for rule in rules {
                    if let index = state.rules.firstIndex(where: { $0.rule.id == rule.id }) {
                        state.rules[index].rule = rule
                    } else {
                        state.rules.append(LiveRule(rule: rule, addedDuringRun: false))
                    }
                }
                return old
            }
        }
    }

    /// Gives av-injector a new secret for a slot of the run: a linked sign-in's token was renewed during the run. It goes to av-injector only;
    /// av-proxy and av-netstack refuse the message. Refused before anything is written: a
    /// gateway that is not running (`invalidState`) and a slot the plan's credentials do not
    /// name (`notFound`), a name only a rule holds too. The
    /// frame's bytes are zeroed after the send, whatever its result. When av-injector does not
    /// take the message the gateway fails closed. No error names the secret.
    public func push(keyAnswer answer: GatewayKeyAnswer, id: UInt64) throws(AviaryError) {
        guard state.withLock({ $0.phase == .running }) else {
            throw AviaryError(
                .invalidState, message: "The network gateway of \(runID) is not running.")
        }
        let frame: GatewayFrame
        do {
            frame = try GatewayWire.frame(.keyAnswer(id: id, answer: answer))
        } catch {
            throw AviaryError(.invalidState, message: "The answer was refused: \(error)")
        }
        defer { frame.wipe() }
        do throws(AviaryError) {
            try send(frame, to: .injector)
        } catch {
            fail("could not take the answer about a key (\(error.message))")
            throw error
        }
    }

    public func push(setCredential slot: String, secret: Secret) throws(AviaryError) {
        let refusal: AviaryError? = state.withLock { state in
            guard state.phase == .running else {
                return AviaryError(
                    .invalidState, message: "The network gateway of \(runID) is not running.")
            }
            guard state.injectorSlots.contains(slot) else {
                return AviaryError(
                    .notFound,
                    message: "The network gateway of \(runID) has no credential slot with that "
                        + "name, so no new credential was sent.")
            }
            return nil
        }
        if let refusal { throw refusal }
        let frame: GatewayFrame
        do {
            frame = try GatewayWire.frame(.setCredential(slot: slot, secret: secret))
        } catch {
            // The error names a field and a limit, never a value.
            throw AviaryError(
                .invalidState, message: "The new credential for slot \(slot) was refused: \(error)")
        }
        options.onSetCredentialFrame?(frame)
        defer { frame.wipe() }
        do throws(AviaryError) {
            try send(frame, to: .injector)
        } catch {
            fail("could not take a new credential (\(error.message))")
            throw error
        }
    }

    /// Sends `set-browser-secret` to av-injector: a password fake of
    /// the agent browser and its real value. Refuses a gateway that is not running. The frame's
    /// bytes are zeroed after the send, whatever its result; no error names the fake or the
    /// secret. When av-injector does not take the message the gateway fails closed.
    public func push(browserSecret item: GatewayBrowserSecret) throws(AviaryError) {
        let running = state.withLock { $0.phase == .running }
        guard running else {
            throw AviaryError(
                .invalidState, message: "The network gateway of \(runID) is not running.")
        }
        let frame: GatewayFrame
        do {
            frame = try GatewayWire.frame(.setBrowserSecret(item))
        } catch {
            // The error names a field and a rule, never a value.
            throw AviaryError(
                .invalidState, message: "The typed password was refused: \(error)")
        }
        defer { frame.wipe() }
        do throws(AviaryError) {
            try send(frame, to: .injector)
        } catch {
            fail("could not take a browser password (\(error.message))")
            throw error
        }
    }

    /// Sets where the cookies sites set go: the encrypted store of the run's scope.
    public func setBrowserCookieSink(_ sink: (@Sendable (GatewayBrowserCookieSeen) -> Void)?) {
        cookieSink.withLock { $0 = sink }
    }

    /// Sends `browser-cookies` to av-injector: cookies of a scope, or with `run` set the
    /// run's scope, which switches the cookie swap on. The frame's bytes are zeroed after the
    /// send; no error names a value. When av-injector does not take it the gateway fails closed.
    public func push(browserCookies frames: [GatewayBrowserCookies]) throws(AviaryError) {
        let running = state.withLock { $0.phase == .running }
        guard running else {
            throw AviaryError(
                .invalidState, message: "The network gateway of \(runID) is not running.")
        }
        for item in frames {
            let frame: GatewayFrame
            do {
                frame = try GatewayWire.frame(.browserCookies(item))
            } catch {
                throw AviaryError(
                    .invalidState, message: "The browser cookies were refused: \(error)")
            }
            defer { frame.wipe() }
            do throws(AviaryError) {
                try send(frame, to: .injector)
            } catch {
                fail("could not take browser cookies (\(error.message))")
                throw error
            }
        }
    }

    /// Sends `clear-browser-scope` to av-injector: it drops the cookies and
    /// password fakes of a scope, or of some of its sites. When av-injector does not take it
    /// the gateway fails closed, so a removed sign-in is never swapped again.
    public func push(clearBrowserScope clear: GatewayBrowserClear) throws(AviaryError) {
        let running = state.withLock { $0.phase == .running }
        guard running else {
            throw AviaryError(
                .invalidState, message: "The network gateway of \(runID) is not running.")
        }
        let frame: GatewayFrame
        do {
            frame = try GatewayWire.frame(.clearBrowserScope(clear))
        } catch {
            throw AviaryError(
                .invalidState, message: "The sign-in clear was refused: \(error)")
        }
        defer { frame.wipe() }
        do throws(AviaryError) {
            try send(frame, to: .injector)
        } catch {
            fail("could not clear browser sign-ins (\(error.message))")
            throw error
        }
    }

    /// Stops the gateway: the stop message, then SIGTERM after `stopGrace`, then SIGKILL after
    /// another `stopGrace`. Records the helpers write while they stop are delivered; a reader
    /// waits for room in the sink up to `readerDrain`. Does not call `onStopped`.
    public func stop() async {
        let helpers: [GatewayHelper: HelperProcess]? = state.withLock { state in
            switch state.phase {
            case .stopping, .stopped: return nil
            case .starting, .running:
                state.phase = .stopping
                return state.helpers
            }
        }
        guard let helpers else { return }
        if let stop = try? GatewayWire.frame(.stop(reason: nil)) {
            for helper in GatewayHelper.allCases where helpers[helper] != nil {
                try? send(stop, to: helper)
            }
        }
        await endHelpers(helpers)
        state.withLock { $0.phase = .stopped }
        log("The network gateway of \(runID) stopped.")
    }

    /// `asked`: the helpers were sent the stop message and get `stopGrace` before SIGTERM.
    private func endHelpers(_ helpers: [GatewayHelper: HelperProcess], asked: Bool = true) async {
        recordRelease.release()
        let grace = options.stopGrace
        await withTaskGroup(of: Void.self) { group in
            for helper in helpers.values {
                group.addTask { [supervisor] in
                    if !asked {
                        await supervisor.stop(helper, grace: grace)
                    } else if await helper.waitForExit(timeout: grace) == nil {
                        await supervisor.stop(helper, grace: grace)
                    }
                }
            }
        }
        await endReaders(drain: Self.readerDrain)
        descriptors.closeAll()
    }

    private func send(_ frame: GatewayFrame, to helper: GatewayHelper) throws(AviaryError) {
        options.onControlSend?(helper)
        guard let channel = channels.withLock({ $0[helper] }) else {
            throw AviaryError(
                .invalidState, message: "The control channel of \(helper.name) is closed.")
        }
        guard channel.write(frame) else {
            throw AviaryError(
                .internal, message: "\(helper.name) of \(runID) did not take a control message.")
        }
    }

    // MARK: Faults

    private func helperExited(_ helper: GatewayHelper, _ exit: HelperExit) {
        log("\(helper.name) for \(runID) ended: \(Self.describe(exit)).")
        fault("\(helper.name) of \(runID) ended (\(Self.describe(exit))).", ended: true)
    }

    /// Ends a running gateway on its own: `onStopped` once, then the other helpers stop.
    private func fail(_ reason: String, ended: Bool = false) {
        let helpers: [GatewayHelper: HelperProcess]? = state.withLock { state in
            guard state.phase == .running, !state.fired else { return nil }
            state.fired = true
            state.phase = .stopping
            return state.helpers
        }
        guard let helpers else { return }
        let text = ended ? reason : "\(runID): \(reason)"
        let message = "\(Self.stoppedMessage): \(text) The VM has no network any more."
        log(message)
        onStopped(message)
        Task {
            await self.endHelpers(helpers, asked: false)
            self.state.withLock { $0.phase = .stopped }
        }
    }

    static func describe(_ exit: HelperExit) -> String {
        switch exit {
        case .exited(let code): return "exit status \(code)"
        case .signaled(let signal): return "signal \(signal)"
        case .unknown: return "its status is not known"
        }
    }

    // MARK: Records

    private func startReader(_ helper: GatewayHelper, fd: Int32) {
        let reader = RecordReader(helper: helper, fd: fd, descriptors: descriptors, pacer: pacer)
        readers.withLock { $0.append(reader) }
        readersDone.enter()
        let thread = Thread { [weak self, readersDone] in
            // A helper that ends cannot report the end of its SSH streams, so
            // the reader does, when its channel is done.
            var streams = OpenSSHStreams()
            reader.run { event in
                streams.note(event)
                self?.readerEvent(helper, event)
            }
            for stream in streams.ends {
                self?.readerEvent(helper, .record(.sshStream(stream)))
            }
            readersDone.leave()
        }
        thread.name = "aviary-gateway-records-\(helper.name)"
        thread.stackSize = Self.readerStackSize
        thread.start()
    }

    /// Internal for tests: `browser-cookie-seen` goes to the cookie sink only.
    func readerEvent(_ helper: GatewayHelper, _ event: RecordReader.Event) {
        switch event {
        case .record(let message):
            if case .caCertificate(let pem) = message {
                caCertificateArrived(pem)
                return
            }
            if case .browserCookieSeen(let seen) = message {
                // Only to the encrypted store, never to `records` (the trace) or the log. The
                // sink only queues it, so a site cannot stall this reader.
                let sink = cookieSink.withLock { $0 }
                sink?(seen)
                return
            }
            if case .modelCallLimit = message {
                onModelCallLimit?()
                return
            }
            if case .modelGatewayCeiling(let of) = message {
                onModelGatewayCeiling?(of)
                return
            }
            records(GatewayRecord(helper: helper, message: message))
        case .refused(let error):
            let fault = "\(helper.name) sent a record that was refused (\(error))."
            log("The network gateway of \(runID): \(fault)")
            self.fault(fault)
        case .closed:
            // A live helper that closes its record channel would hide what it does.
            let grace = Self.closedChannelGrace
            Task { [weak self] in
                try? await Task.sleep(for: grace)
                guard let self else { return }
                let alive = self.state.withLock { $0.helpers[helper]?.exit == nil }
                guard alive else { return }
                self.fault("\(helper.name) closed its record channel.")
            }
        }
    }

    private func caCertificateArrived(_ pem: String) {
        do {
            try GatewayWire.checkCommonName(ofCertificate: pem, runID: runID)
        } catch {
            startFailed("\(GatewayHelper.proxy.name) sent a CA certificate refused: \(error).")
            return
        }
        let waiter = state.withLock { state -> CheckedContinuation<Void, Never>? in
            guard state.phase == .starting, state.caCertificate == nil else { return nil }
            state.caCertificate = pem
            defer { state.caWaiter = nil }
            return state.caWaiter
        }
        waiter?.resume()
    }

    /// Lets the readers read what is left, up to `drain`, then ends them and waits.
    private func endReaders(drain: Duration) async {
        let group = readersDone
        if drain > .zero {
            await Self.wait(group, for: drain)
        }
        // Until here a reader waiting for room in the sink still waits; from here its
        // record is counted as not kept.
        recordRelease.expire()
        for reader in readers.withLock({ $0 }) { reader.end() }
        await Self.wait(group, for: .seconds(5))
    }

    private static func wait(_ group: DispatchGroup, for duration: Duration) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async {
                _ = group.wait(timeout: .now() + .milliseconds(Int(duration / .milliseconds(1))))
                continuation.resume()
            }
        }
    }
}

// MARK: Descriptors

/// Every descriptor a gateway made, each closed once.
final class DescriptorSet: Sendable {
    private let open = Mutex(Set<Int32>())

    /// A Unix stream socket pair, close-on-exec, with no SIGPIPE.
    func pair() throws(AviaryError) -> (parent: Int32, child: Int32) {
        var fds: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else {
            throw AviaryError(
                .internal,
                message:
                    "A gateway socket pair could not be made: \(String(cString: strerror(errno))).")
        }
        open.withLock { $0.formUnion(fds) }
        for fd in fds {
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
            var on: Int32 = 1
            _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        }
        return (fds[0], fds[1])
    }

    var all: [Int32] { open.withLock { Array($0) } }

    func close(_ fd: Int32) {
        open.withLock { open in
            if open.remove(fd) != nil { _ = Darwin.close(fd) }
        }
    }

    /// Shuts a socket down when it is still open, under the same lock as `close`, so the number
    /// is never one the system has given to another file.
    func shutdown(_ fd: Int32) {
        open.withLock { open in
            if open.contains(fd) { _ = Darwin.shutdown(fd, SHUT_RDWR) }
        }
    }

    /// Runs `body` with `fd` while it is open; false when it was closed.
    func with(_ fd: Int32, _ body: (Int32) -> Void) -> Bool {
        open.withLock { open in
            guard open.contains(fd) else { return false }
            body(fd)
            return true
        }
    }

    func closeAll() {
        open.withLock { open in
            for fd in open { _ = Darwin.close(fd) }
            open.removeAll()
        }
    }
}

/// aviaryd's end of one helper's control channel. Writes are whole frames, one at a time.
final class ControlChannel: Sendable {
    private let fd: Int32
    private let descriptors: DescriptorSet
    private let lock = Mutex(())

    init(fd: Int32, descriptors: DescriptorSet) {
        self.fd = fd
        self.descriptors = descriptors
    }

    /// False when the frame could not be written whole.
    func write(_ frame: GatewayFrame) -> Bool {
        lock.withLock { _ in
            var ok = false
            let open = descriptors.with(fd) { fd in
                ok = frame.withBytes { bytes in
                    var offset = 0
                    while offset < bytes.count {
                        let n = Darwin.write(fd, bytes.baseAddress! + offset, bytes.count - offset)
                        if n > 0 {
                            offset += n
                        } else if n < 0 && errno == EINTR {
                            continue
                        } else {
                            return false
                        }
                    }
                    return true
                }
            }
            return open && ok
        }
    }
}

/// The SSH streams one record channel reported open and not yet ended.
struct OpenSSHStreams {
    private var names: [UInt64: String] = [:]

    /// Follows the records of the channel. No more are kept than `RecordSink` lists.
    mutating func note(_ event: RecordReader.Event) {
        guard case .record(.sshStream(let stream)) = event else { return }
        if !stream.open {
            names[stream.id] = nil
        } else if names.count < RecordSink.maxSSHStreamsPerVM {
            names[stream.id] = stream.name
        }
    }

    /// The ends still owed, by id.
    var ends: [GatewaySSHStream] {
        names.sorted { $0.key < $1.key }
            .map { GatewaySSHStream(id: $0.key, name: $0.value, open: false) }
    }
}

/// Reads one helper's record channel on its own thread.
final class RecordReader: Sendable {
    enum Event {
        case record(GatewayRecordMessage)
        case refused(GatewayWireError)
        case closed
    }

    let helper: GatewayHelper
    private let fd: Int32
    private let descriptors: DescriptorSet
    private let pacer: RecordPacer

    init(helper: GatewayHelper, fd: Int32, descriptors: DescriptorSet, pacer: RecordPacer) {
        self.helper = helper
        self.fd = fd
        self.descriptors = descriptors
        self.pacer = pacer
    }

    /// Unblocks `run`.
    func end() { descriptors.shutdown(fd) }

    /// Reads until the channel ends or a frame is refused. After a refusal it reads no more.
    func run(_ deliver: (Event) -> Void) {
        defer { descriptors.close(fd) }
        var count = 0
        while true {
            var header = [UInt8](repeating: 0, count: GatewayWire.headerBytes)
            switch readFully(&header) {
            case .ended:
                deliver(.closed)
                return
            case .cut:
                deliver(.refused(GatewayWireError(.truncated, "")))
                return
            case .full:
                break
            }
            let size: Int
            do {
                size = try GatewayWire.payloadSize(header: header[...])
            } catch {
                deliver(.refused(error))
                return
            }
            // A helper over its budget waits on a full socket.
            let wait = pacer.reserve(bytes: GatewayWire.headerBytes + size)
            if wait > .zero {
                Thread.sleep(forTimeInterval: Double(wait / .microseconds(1)) / 1e6)
            }
            var payload = [UInt8](repeating: 0, count: size)
            guard case .full = readFully(&payload) else {
                deliver(.refused(GatewayWireError(.truncated, "")))
                return
            }
            let message: GatewayRecordMessage
            // A `browser-cookie-seen` payload holds a real cookie value: every payload is
            // zeroed once decoded, whatever the result.
            defer { GatewayBrowserCookieSeen.zero(&payload) }
            do {
                message = try GatewayWire.decodeRecord(payload)
            } catch {
                deliver(.refused(error))
                return
            }
            // The proxy's first record is its CA certificate, and only the first.
            let isCA: Bool
            if case .caCertificate = message { isCA = true } else { isCA = false }
            let allowed =
                helper.recordTypes.contains(message.typeName)
                && (helper != .proxy || (count == 0) == isCA)
            guard allowed else {
                deliver(.refused(GatewayWireError(.notFromThisHelper, message.typeName)))
                return
            }
            count += 1
            deliver(.record(message))
        }
    }

    private enum ReadResult {
        case full
        case ended
        case cut
    }

    private func readFully(_ buffer: inout [UInt8]) -> ReadResult {
        var offset = 0
        while offset < buffer.count {
            let n = buffer.withUnsafeMutableBytes { raw in
                Darwin.read(fd, raw.baseAddress! + offset, raw.count - offset)
            }
            if n > 0 {
                offset += n
            } else if n < 0 && errno == EINTR {
                continue
            } else {
                return offset == 0 ? .ended : .cut
            }
        }
        return .full
    }
}
