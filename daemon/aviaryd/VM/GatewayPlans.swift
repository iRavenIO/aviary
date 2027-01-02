import AviaryGateway
import AviaryKit
import AviaryStorage
import Foundation
import Synchronization

// What each VM's gateway enforces. The VM manager picks a VM's id
// while it starts the VM, after the caller has asked for it, so a plan is registered under the
// run or the build the VM serves, and the attacher finds that owner from the VM's row.

/// The run or the build a VM serves: the key of a registered plan.
public enum GatewayOwner: Sendable, Hashable, CustomStringConvertible {
    case run(RunID)
    /// A build VM, by its build id (the `vms.buildId` column).
    case build(String)

    public var description: String {
        switch self {
        case .run(let id): "run \(id.rawValue)"
        case .build(let id): "build \(id)"
        }
    }
}

/// What the gateway of one VM must enforce. The secrets of `credentials` leave the registry
/// when the attacher takes the entry; the entry keeps no copy after that.
public struct GatewayPlanEntry: Sendable {
    public var mode: GatewayMode
    /// The allow rules, every default filled in.
    public var rules: [GatewayRule]
    /// `run.network.deny`.
    public var deny: [String]
    /// `run.network.allowPrivate`, CIDR ranges.
    public var allowPrivate: [String]
    /// The credentials the rules name. Never printed (`GatewayCredential` redacts its secret).
    public var credentials: [GatewayCredential]
    /// The id in the CA's name, "Aviary Run <id>". Nil names the CA after the VM.
    public var caName: String?
    /// Called once with the VM's id when the attacher takes the entry, before the gateway
    /// starts: the place to bind the VM's records.
    public var onAttached: (@Sendable (VMID) -> Void)?
    /// Called once, on a background queue, when the VM's gateway ends on its own,
    /// with a message that starts with "network gateway stopped".
    public var onStopped: (@Sendable (String) -> Void)?
    /// The agent's own rules for each mode.
    public var modeRules = GatewayModeRules()
    /// The firewall ranges of the run.
    public var blockRanges: [GatewayBlockRange] = []
    /// The bypass list of the run.
    public var bypass: [String] = []
    /// `run.agent.fold`: `off`, `rules` or `model`.
    public var fold = "off"
    /// `run.maxModelCalls`, and what is called when the run has made them all.
    public var maxModelCalls: Int?
    public var onModelCallLimit: (@Sendable () -> Void)?
    /// Called when the model gateway refused a call because of a ceiling, with whose it is.
    public var onModelGatewayCeiling: (@Sendable (String) -> Void)?

    public init(
        mode: GatewayMode, rules: [GatewayRule] = [], deny: [String] = [],
        allowPrivate: [String] = [], credentials: [GatewayCredential] = [],
        caName: String? = nil, onAttached: (@Sendable (VMID) -> Void)? = nil,
        onStopped: (@Sendable (String) -> Void)? = nil
    ) {
        self.mode = mode
        self.rules = rules
        self.deny = deny
        self.allowPrivate = allowPrivate
        self.credentials = credentials
        self.caName = caName
        self.onAttached = onAttached
        self.onStopped = onStopped
    }

    /// The gateway's plan for `vm`. `registryPort` is the port of av-registry, or 0.
    public func plan(
        vm: VMID, macAddress: String, helpersFolder: URL, sandboxFolder: URL, rulesFolder: URL,
        registryPort: Int = 0
    ) -> GatewayPlan {
        var plan = GatewayPlan(
            runID: caName ?? vm.rawValue, mode: mode, rules: rules, deny: deny,
            allowPrivate: allowPrivate, credentials: credentials, macAddress: macAddress,
            helpersFolder: helpersFolder, sandboxFolder: sandboxFolder, rulesFolder: rulesFolder,
            modeRules: modeRules)
        plan.blockRanges = blockRanges
        plan.bypass = bypass
        plan.registryPort = registryPort
        plan.fold = fold
        plan.maxModelCalls = maxModelCalls
        plan.onModelCallLimit = onModelCallLimit
        plan.onModelGatewayCeiling = onModelGatewayCeiling
        return plan
    }
}

/// The plans of the VMs that are about to boot or are running, one per owner. Code registers an
/// owner's entry before its VM boots and removes it once the VM is gone. A VM whose owner has
/// no entry gets `BuildNetwork.defaultPlan`; for a run VM that is a closed network.
public final class GatewayPlans: Sendable {
    private struct Held {
        var entry: GatewayPlanEntry
        var vm: VMID?
        var claimed = false
        var stopped: String?
    }

    private struct State {
        var owners: [GatewayOwner: Held] = [:]
        var vms: [VMID: GatewayOwner] = [:]
    }

    private let state = Mutex(State())
    private let registry = Mutex(0)

    public init() {}

    /// The Mac loopback port of av-registry that a newly attached gateway gets, or 0
    /// while the cache does not run. A running gateway keeps the port it started with.
    public var registryPort: Int {
        get { registry.withLock { $0 } }
        set { registry.withLock { $0 = newValue } }
    }

    /// Registers what the VM of `owner` must enforce. Throws `conflict` when `owner` has an
    /// entry already: an entry is never replaced silently.
    public func register(_ entry: GatewayPlanEntry, for owner: GatewayOwner) throws(AviaryError) {
        let added = state.withLock { s -> Bool in
            guard s.owners[owner] == nil else { return false }
            s.owners[owner] = Held(entry: entry)
            return true
        }
        guard added else {
            throw AviaryError(.conflict, message: "The \(owner) has a network plan already.")
        }
    }

    /// Removes the entry of `owner` and its secrets. Returns the VM it was given to, if any.
    /// Safe to repeat.
    @discardableResult public func remove(_ owner: GatewayOwner) -> VMID? {
        state.withLock { s -> VMID? in
            guard let held = s.owners.removeValue(forKey: owner) else { return nil }
            if let vm = held.vm, s.vms[vm] == owner { s.vms[vm] = nil }
            return held.vm
        }
    }

    /// Whether `owner` has an entry.
    public func contains(_ owner: GatewayOwner) -> Bool {
        state.withLock { $0.owners[owner] != nil }
    }

    /// Whether any entry is registered.
    public var isEmpty: Bool { state.withLock { $0.owners.isEmpty } }

    /// The VM the entry of `owner` was given to.
    public func vm(of owner: GatewayOwner) -> VMID? {
        state.withLock { $0.owners[owner]?.vm }
    }

    /// The owner of `vm`, once the attacher took its entry.
    public func owner(of vm: VMID) -> GatewayOwner? {
        state.withLock { $0.vms[vm] }
    }

    /// The message of a gateway of `owner` that ended on its own, or nil.
    public func stoppedMessage(of owner: GatewayOwner) -> String? {
        state.withLock { $0.owners[owner]?.stopped }
    }

    /// The credentials the entry of `owner` still holds: none once the attacher took it.
    public func heldCredentialCount(of owner: GatewayOwner) -> Int {
        state.withLock { $0.owners[owner]?.entry.credentials.count ?? 0 }
    }

    /// Gives the entry of `owner` to `vm`, for the attacher. The secrets leave the registry
    /// here. Nil when `owner` has no entry or its entry was given to a VM already, so a second
    /// VM never gets the first one's credentials. Calls `onAttached` before it returns.
    public func claim(_ owner: GatewayOwner, vm: VMID) -> GatewayPlanEntry? {
        let entry = state.withLock { s -> GatewayPlanEntry? in
            guard var held = s.owners[owner], !held.claimed else { return nil }
            let entry = held.entry
            held.entry.credentials = []
            held.claimed = true
            held.vm = vm
            s.owners[owner] = held
            s.vms[vm] = owner
            return entry
        }
        if let entry { entry.onAttached?(vm) }
        return entry
    }

    /// The gateway of `vm` is gone: the VM stopped or its start failed.
    public func detached(vm: VMID) {
        state.withLock { _ = $0.vms.removeValue(forKey: vm) }
    }

    /// The gateway of `vm` ended on its own. Records the message for the owner and calls the
    /// entry's `onStopped`, before the VM is stopped.
    public func gatewayStopped(vm: VMID, message: String) {
        let handler = state.withLock { s -> (@Sendable (String) -> Void)? in
            guard let owner = s.vms[vm], var held = s.owners[owner] else { return nil }
            held.stopped = held.stopped ?? message
            s.owners[owner] = held
            return held.entry.onStopped
        }
        handler?(message)
    }

    /// Finds the owner of a VM in its `vms` row, which the VM manager writes before it attaches
    /// the network. Nil when the row cannot be read or names no owner.
    public static func owner(in database: AviaryDatabase) -> @Sendable (VMID) async -> GatewayOwner?
    {
        { vm in
            guard let row = try? await database.read({ try $0.vm(id: vm) }) else { return nil }
            if let run = row.runId { return .run(run) }
            if let build = row.buildId { return .build(build) }
            return nil
        }
    }
}
