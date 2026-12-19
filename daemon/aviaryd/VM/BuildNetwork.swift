import AviaryGateway
import AviaryKit
import Darwin
import Foundation
import Synchronization

// The network of every VM from M3 on (spec 14, plan task 13). Each VM's socket pair goes to its
// own network gateway, `RunGateway`: `av-netstack`, `av-proxy` and `av-injector`, each in its
// sandbox. This holds for Debug and Release builds alike. No build of aviaryd has a NAT or
// bridged attachment (MC-5, NP-12).

/// The network attacher of the daemon and the integration runner, with what it does when a VM's
/// gateway dies.
///
/// Use it in three steps: make it, give `attacher` to the `VMManager`, then call
/// `stopsVMs(of:)` with that manager, so a dead gateway stops its VM.
public final class BuildNetwork: Sendable {
    /// The netstack helper's name in the bundle, `Contents/Helpers/av-netstack` (spec 15.4).
    public static let netstackName = GatewayHelper.netstack.name

    /// What the `VMManager` gets.
    public var attacher: any VMNetworkAttacher { gateways }

    /// The attacher, with each VM's gateway.
    public let gateways: GatewayAttacher

    private struct WeakManager: Sendable {
        weak var value: VMManager?
    }

    private let manager = Mutex(WeakManager())
    private let report: @Sendable (String) -> Void

    /// The registered plans: what the VM of a run or a build enforces.
    public let plans: GatewayPlans

    /// - Parameters:
    ///   - helpersFolder: the folder with the three helpers, `Contents/Helpers` in the bundle.
    ///   - sandboxFolder: the folder with their sandbox profiles.
    ///   - rulesFolder: the model API rules folder `av-proxy` reads.
    ///   - plans: the registered plans. A VM whose owner has an entry gets that entry.
    ///   - owner: finds the run or build a VM serves (`GatewayPlans.owner(in:)`); nil means no
    ///     VM has a registered plan.
    ///   - plan: what a VM's gateway enforces when its owner registered nothing, from its id,
    ///     role and MAC address; nil is `defaultPlan`.
    ///   - records: every record of every gateway, with its VM.
    ///   - log: helper standard error lines and each gateway's start and end, for the daemon log.
    ///   - report: the message when a VM's gateway dies, for the person.
    public init(
        helpersFolder: URL,
        sandboxFolder: URL,
        rulesFolder: URL,
        plans: GatewayPlans = GatewayPlans(),
        owner: (@Sendable (VMID) async -> GatewayOwner?)? = nil,
        plan: (@Sendable (VMID, LinuxVMRole, String) -> GatewayPlan)? = nil,
        records: @escaping @Sendable (VMID, GatewayRecord) -> Void = { _, _ in },
        log: @escaping @Sendable (String) -> Void = { _ in },
        report: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.report = report
        self.plans = plans
        let lost = Mutex<(@Sendable (VMID, String) -> Void)?>(nil)
        let makePlan =
            plan ?? { vm, role, mac in
                BuildNetwork.defaultPlan(
                    vm: vm, role: role, macAddress: mac, helpersFolder: helpersFolder,
                    sandboxFolder: sandboxFolder, rulesFolder: rulesFolder)
            }
        let registered: (@Sendable (VMID, String) async -> GatewayPlan?)?
        if let owner {
            registered = { vm, mac in
                guard let found = await owner(vm), let entry = plans.claim(found, vm: vm) else {
                    return nil
                }
                return entry.plan(
                    vm: vm, macAddress: mac, helpersFolder: helpersFolder,
                    sandboxFolder: sandboxFolder, rulesFolder: rulesFolder,
                    registryPort: plans.registryPort)
            }
        } else {
            registered = nil
        }
        gateways = GatewayAttacher(
            plan: makePlan, registered: registered, records: records, log: log,
            onDetached: { plans.detached(vm: $0) },
            onGatewayStopped: { vm, message in lost.withLock { $0 }?(vm, message) })
        // The handler is set once `self` exists. It holds `self` weakly, since the manager holds
        // the attacher.
        let handler: @Sendable (VMID, String) -> Void = { [weak self] vm, message in
            self?.gatewayStopped(vm, message)
        }
        lost.withLock { $0 = handler }
    }

    /// The hosts every build VM may reach, whatever its agent: Ubuntu packages, Node.js, the
    /// pinned Chrome for Testing build and the npm registry (the agent browser's downloads).
    public static let commonBuildRules: [GatewayRule] = [
        GatewayRule(id: "ubuntu-ports-https", host: "ports.ubuntu.com", port: 443),
        GatewayRule(id: "ubuntu-ports-http", host: "ports.ubuntu.com", port: 80),
        GatewayRule(id: "nodejs", host: "nodejs.org", port: 443),
        GatewayRule(id: "chrome-for-testing", host: "storage.googleapis.com", port: 443),
        GatewayRule(id: "npm-registry", host: "registry.npmjs.org", port: 443),
    ]

    /// The download hosts of each agent's install (amendment C59). An agent's build reaches only
    /// its own row, never another agent's.
    ///
    /// Spec is silent on the host GitHub redirects a release download to. These two are a guess
    /// (premium plan F, section 1.7) and must be checked against a live redirect in a VM.
    public static let agentBuildRules: [String: [GatewayRule]] = [
        "claude-code": [
            GatewayRule(id: "claude-downloads", host: "downloads.claude.ai", port: 443)
        ],
        "codex": [
            GatewayRule(id: "codex-github", host: "github.com", port: 443),
            GatewayRule(
                id: "codex-release-assets", host: "release-assets.githubusercontent.com",
                port: 443),
            GatewayRule(
                id: "codex-objects", host: "objects.githubusercontent.com", port: 443),
        ],
    ]

    /// The hosts a build VM of `agentId` may reach: the common hosts and that agent's own
    /// download hosts. An unknown or missing agent gets the common hosts only. A run VM gets no
    /// rule; the run's own plan brings its rules.
    public static func buildRules(agentId: String?) -> [GatewayRule] {
        commonBuildRules + (agentId.flatMap { agentBuildRules[$0] } ?? [])
    }

    /// The plan when none is given: allowlist mode, `buildRules(agentId:)` for a build VM, no
    /// rule for a run VM, and no credential. The VM's id is the run id of its CA. A build VM
    /// whose agent is not known gets only the common hosts.
    public static func defaultPlan(
        vm: VMID, role: LinuxVMRole, macAddress: String, helpersFolder: URL, sandboxFolder: URL,
        rulesFolder: URL, agentId: String? = nil
    ) -> GatewayPlan {
        GatewayPlan(
            runID: vm.rawValue, mode: .allowlist,
            rules: role.isBuild ? buildRules(agentId: agentId) : [],
            macAddress: macAddress, helpersFolder: helpersFolder, sandboxFolder: sandboxFolder,
            rulesFolder: rulesFolder)
    }

    /// The running gateway of a VM, for its CA certificate and `push(allowRule:)`.
    public func gateway(for vm: VMID) -> RunGateway? {
        gateways.gateway(for: vm)
    }

    /// The running gateway of the VM of `owner`, once the attacher gave it the owner's plan.
    public func gateway(for owner: GatewayOwner) -> RunGateway? {
        plans.vm(of: owner).flatMap { gateways.gateway(for: $0) }
    }

    /// The manager whose VMs this network serves. A VM whose gateway dies is stopped through it.
    public func stopsVMs(of manager: VMManager) {
        self.manager.withLock { $0.value = manager }
    }

    /// How often a stop is tried while the VM is still starting, and the wait between tries.
    /// Spec is silent: 50 tries, 100 ms apart.
    static let stopTries = 50
    static let stopRetryDelay: Duration = .milliseconds(100)

    /// ADR 0007, gateway crash: the VM loses its network and ends as a Stop does. For a build VM
    /// that fails the build at the step it was on. The stop carries the message as its fault, so
    /// the build reads "network gateway stopped" as its reason, and the stop is never clean.
    ///
    /// Spec is silent, and ADR 0007 and B16 do not say when a gateway death stops mattering. The
    /// safe reading: a death at any time before the VM has stopped fails it, since aviaryd
    /// cannot know whether the guest still needed the network.
    private func gatewayStopped(_ vm: VMID, _ message: String) {
        report(message)
        // The owner learns of it before the VM is stopped, so a run reads the stop as the
        // gateway's and not as a VM that failed.
        plans.gatewayStopped(vm: vm, message: message)
        let manager = self.manager.withLock { $0.value }
        guard let manager else {
            report("No VM manager is set to stop \(vm.rawValue); it keeps running without network.")
            return
        }
        let report = self.report
        Task {
            for attempt in 1...Self.stopTries {
                do throws(AviaryError) {
                    try await manager.stop(vm, fault: message)
                    return
                } catch  where error.code == .notFound {
                    // The gateway died while the VM was still starting, before the manager knew
                    // it. It is tried again until the start is through.
                    if attempt == Self.stopTries { return }
                    try? await Task.sleep(for: Self.stopRetryDelay)
                } catch {
                    report("The VM \(vm.rawValue) could not be stopped: \(error.message)")
                    return
                }
            }
        }
    }
}

/// Starts one `RunGateway` per VM, with the host end of the VM's socket pair at the netstack's
/// descriptor 3 (spec 14.4).
public final class GatewayAttacher: VMNetworkAttacher {
    private let plan: @Sendable (VMID, LinuxVMRole, String) -> GatewayPlan
    private let registered: (@Sendable (VMID, String) async -> GatewayPlan?)?
    private let records: @Sendable (VMID, GatewayRecord) -> Void
    private let log: @Sendable (String) -> Void
    private let onDetached: @Sendable (VMID) -> Void
    private let onGatewayStopped: @Sendable (VMID, String) -> Void
    private let attached = Mutex<[VMID: RunGateway]>([:])

    /// - Parameters:
    ///   - plan: what a VM's gateway enforces when no plan was registered for it.
    ///   - registered: the plan registered for a VM, from its id and MAC address, or nil.
    ///   - records: every record, with its VM.
    ///   - log: helper standard error lines and each gateway's start and end.
    ///   - onDetached: called when a VM's gateway is gone, after a failed start too.
    ///   - onGatewayStopped: called once, on a background queue, when a VM's gateway ends on its
    ///     own, with a message that starts with "network gateway stopped".
    public init(
        plan: @escaping @Sendable (VMID, LinuxVMRole, String) -> GatewayPlan,
        registered: (@Sendable (VMID, String) async -> GatewayPlan?)? = nil,
        records: @escaping @Sendable (VMID, GatewayRecord) -> Void = { _, _ in },
        log: @escaping @Sendable (String) -> Void = { _ in },
        onDetached: @escaping @Sendable (VMID) -> Void = { _ in },
        onGatewayStopped: @escaping @Sendable (VMID, String) -> Void
    ) {
        self.plan = plan
        self.registered = registered
        self.records = records
        self.log = log
        self.onDetached = onDetached
        self.onGatewayStopped = onGatewayStopped
    }

    /// The running gateway of a VM.
    public func gateway(for vm: VMID) -> RunGateway? {
        attached.withLock { $0[vm] }
    }

    public func attach(
        _ pair: NetworkSocketPair, vm: VMID, role: LinuxVMRole, macAddress: String
    ) async throws(AviaryError) -> any VMNetworkAttachment {
        let hostEnd = pair.hostEnd
        guard hostEnd >= 0 else {
            throw AviaryError(
                .internal, message: "The host end of the VM's network socket pair is closed.")
        }
        let records = self.records
        let onGatewayStopped = self.onGatewayStopped
        let onDetached = self.onDetached
        let chosen: GatewayPlan
        if let registered, let found = await registered(vm, macAddress) {
            chosen = found
        } else {
            chosen = plan(vm, role, macAddress)
        }
        // Amendment B16: the host end is closed here once av-netstack runs.
        let gateway: RunGateway
        do throws(AviaryError) {
            gateway = try await RunGateway.start(
                plan: chosen,
                vmEnd: HandedDescriptor(hostEnd, as: 3) { pair.closeHostEnd() },
                log: log,
                records: { records(vm, $0) },
                onStopped: { onGatewayStopped(vm, $0) })
        } catch {
            onDetached(vm)
            throw error
        }
        attached.withLock { $0[vm] = gateway }
        return GatewayAttachment(vm: vm, gateway: gateway) { [weak self] in
            self?.attached.withLock { _ = $0.removeValue(forKey: vm) }
            onDetached(vm)
        }
    }
}

/// One VM's gateway, stopped after the VM stops.
public final class GatewayAttachment: VMNetworkAttachment {
    public let vm: VMID
    public let gateway: RunGateway
    private let forget: @Sendable () -> Void

    init(vm: VMID, gateway: RunGateway, forget: @escaping @Sendable () -> Void) {
        self.vm = vm
        self.gateway = gateway
        self.forget = forget
    }

    /// The run CA certificate in PEM.
    public var caCertificatePEM: String { gateway.caCertificatePEM }

    /// Adds an allow rule to the running gateway.
    public func push(allowRule rule: GatewayRule) throws(AviaryError) {
        try gateway.push(allowRule: rule)
    }

    public func detach() async {
        forget()
        await gateway.stop()
    }
}
