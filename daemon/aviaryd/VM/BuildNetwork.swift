import AviaryGateway
import AviaryKit
import Darwin
import Foundation
import Synchronization

// The network of a build VM in M1 (plan ruling Q1, task 27; MC-5).
//
// In a Debug build a build VM's socket pair goes to its own `av-netstack`, started through the
// helper supervisor, whose development relay lets the build download (DNS, TCP 80 and 443 to
// public addresses). In a Release build every VM, build VMs included, gets the drained socket pair
// of ruling R7: no network until M3. A Release base build then cannot download; the base build's
// own Release refusal (task 18, Q16) already stops it before that. No build of aviaryd has a NAT
// or bridged attachment (MC-5, NP-12). Run VMs keep the drain in every build (R7).

/// The network attacher of the daemon and the integration runner, with what it does when a build
/// VM's `av-netstack` dies.
///
/// Use it in three steps: make it, give `attacher` to the `VMManager`, then call
/// `stopsVMs(of:)` with that manager, so a dead netstack stops its build VM.
public final class BuildNetwork: Sendable {
    /// The helper's name in the bundle, `Contents/Helpers/av-netstack` (spec 15.4).
    public static let netstackName = "av-netstack"

    /// True when this build of aviaryd gives build VMs `av-netstack`: Debug builds only.
    public static var startsNetstack: Bool {
        #if DEBUG
            return true
        #else
            return false
        #endif
    }

    /// What the `VMManager` gets. Debug: `NetstackAttacher`. Release: `DrainingNetworkAttacher`.
    public let attacher: any VMNetworkAttacher

    private struct WeakManager: Sendable {
        weak var value: VMManager?
    }

    private let manager = Mutex(WeakManager())
    private let report: @Sendable (String) -> Void

    /// - Parameters:
    ///   - netstack: the `av-netstack` binary. Used only in a Debug build.
    ///   - log: every line the helper writes to standard error, and its start and end, for the
    ///     daemon's log.
    ///   - report: the message when a build VM's netstack dies, for the person.
    ///   - netstackArguments: the helper's arguments for a VM's MAC address; nil is
    ///     `--fd 3 --mac <address>`. Tests give other ones.
    public init(
        netstack: URL,
        log: @escaping @Sendable (String) -> Void = { _ in },
        report: @escaping @Sendable (String) -> Void = { _ in },
        netstackArguments: (@Sendable (_ macAddress: String) -> [String])? = nil
    ) {
        self.report = report
        #if DEBUG
            let lost = Mutex<(@Sendable (VMID, String) -> Void)?>(nil)
            attacher = NetstackAttacher(
                executable: netstack,
                arguments: netstackArguments ?? NetstackAttacher.defaultArguments, log: log,
                onGatewayStopped: { vm, message in
                    lost.withLock { $0 }?(vm, message)
                })
            // The handler is set once `self` exists. It holds `self` weakly, since the manager
            // holds the attacher.
            let handler: @Sendable (VMID, String) -> Void = { [weak self] vm, message in
                self?.gatewayStopped(vm, message)
            }
            lost.withLock { $0 = handler }
        #else
            _ = netstack
            _ = log
            _ = netstackArguments
            attacher = DrainingNetworkAttacher()
        #endif
    }

    /// The manager whose build VMs this network serves. A VM whose netstack dies is stopped
    /// through it.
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
    /// safe reading: a death at any time before the VM has stopped fails the build, also after
    /// `cleanImage`, since aviaryd cannot know whether the guest still needed the network.
    private func gatewayStopped(_ vm: VMID, _ message: String) {
        report(message)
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
                    // The netstack died while the VM was still starting, before the manager
                    // knew it. It is tried again until the start is through.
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

#if DEBUG

    /// Starts one `av-netstack` per build VM through the helper supervisor, with the host end of the
    /// VM's socket pair at descriptor 3 (spec 14.4), and drains the socket pair of a run VM (R7).
    /// Exists only in Debug builds.
    public final class NetstackAttacher: VMNetworkAttacher {
        /// The descriptor number the helper reads the VM's frames on.
        public static let childDescriptor: Int32 = 3
        /// How long the start waits for a helper that ends at once, for example on a bad argument.
        /// Spec is silent: 500 ms. A helper that dies later is a gateway crash like any other.
        public static let startCheck: Duration = .milliseconds(500)
        /// Time between SIGTERM and SIGKILL when the VM stops. Spec is silent: 2 seconds.
        public static let stopGrace: Duration = .seconds(2)

        private let executable: URL
        private let arguments: @Sendable (_ macAddress: String) -> [String]
        private let supervisor: HelperSupervisor
        private let log: @Sendable (String) -> Void
        private let onGatewayStopped: @Sendable (VMID, String) -> Void

        /// - Parameters:
        ///   - executable: the `av-netstack` binary.
        ///   - arguments: its arguments for a VM's MAC address. Tests give other ones.
        ///   - log: the helper's standard error lines and its start and end.
        ///   - onGatewayStopped: called once, on a background queue, when a build VM's netstack
        ///     ends while the VM still needs it, with a message that says so.
        /// `--fd 3 --mac <address>`, as `av-netstack` takes them.
        public static let defaultArguments: @Sendable (_ macAddress: String) -> [String] = {
            ["--fd", "\(childDescriptor)", "--mac", $0]
        }

        public init(
            executable: URL,
            arguments: @escaping @Sendable (_ macAddress: String) -> [String] = defaultArguments,
            log: @escaping @Sendable (String) -> Void = { _ in },
            onGatewayStopped: @escaping @Sendable (VMID, String) -> Void
        ) {
            self.executable = executable
            self.arguments = arguments
            self.log = log
            self.onGatewayStopped = onGatewayStopped
            self.supervisor = HelperSupervisor { line in
                log("\(line.helper)[\(line.pid)]: \(line.text)")
            }
        }

        public func attach(
            _ pair: NetworkSocketPair, vm: VMID, role: LinuxVMRole, macAddress: String
        ) async throws(AviaryError) -> any VMNetworkAttachment {
            guard role.isBuild else {
                return try await DrainingNetworkAttacher().attach(
                    pair, vm: vm, role: role, macAddress: macAddress)
            }
            guard FileManager.default.isExecutableFile(atPath: executable.path) else {
                throw AviaryError(
                    .notFound,
                    message: "The build network helper \(executable.path) is missing, so the "
                        + "build VM would have no network. A Debug build of Aviary needs "
                        + "av-netstack built with the aviary_devrelay tag there.")
            }
            let hostEnd = pair.hostEnd
            guard hostEnd >= 0 else {
                throw AviaryError(
                    .internal, message: "The host end of the VM's network socket pair is closed.")
            }
            let attachment = NetstackAttachment(
                vm: vm, supervisor: supervisor, log: log, onGatewayStopped: onGatewayStopped)
            // Amendment B16: the supervisor closes this process's copy of the host end once the
            // helper runs, so the pair does not outlive the helper.
            let spec = HelperSpec(
                name: BuildNetwork.netstackName, executable: executable.path,
                arguments: arguments(macAddress),
                descriptors: [
                    HandedDescriptor(hostEnd, as: Self.childDescriptor) { pair.closeHostEnd() }
                ])
            let helper = try await supervisor.start(spec) { _, exit in
                attachment.helperEnded(exit)
            }
            log("\(BuildNetwork.netstackName) for \(vm.rawValue) started as process \(helper.pid).")
            if let exit = await helper.waitForExit(timeout: Self.startCheck) {
                attachment.helperEnded(exit)
            }
            try attachment.started(helper)
            return attachment
        }
    }

    /// One build VM's `av-netstack`.
    final class NetstackAttachment: VMNetworkAttachment {
        private enum Phase {
            case starting
            case running(HelperProcess)
            case detaching
            case ended
        }

        private struct State {
            var phase: Phase = .starting
            var exit: HelperExit?
        }

        let vm: VMID
        private let supervisor: HelperSupervisor
        private let log: @Sendable (String) -> Void
        private let onGatewayStopped: @Sendable (VMID, String) -> Void
        private let state = Mutex(State())

        init(
            vm: VMID, supervisor: HelperSupervisor, log: @escaping @Sendable (String) -> Void,
            onGatewayStopped: @escaping @Sendable (VMID, String) -> Void
        ) {
            self.vm = vm
            self.supervisor = supervisor
            self.log = log
            self.onGatewayStopped = onGatewayStopped
        }

        /// The helper's exit, once it has ended.
        var exit: HelperExit? { state.withLock { $0.exit } }

        /// Called when the start check is over. Throws when the helper already ended.
        func started(_ helper: HelperProcess) throws(AviaryError) {
            let exit: HelperExit? = state.withLock { state in
                if let exit = state.exit { return exit }
                state.phase = .running(helper)
                return nil
            }
            if let exit {
                throw AviaryError(
                    .internal,
                    message: "The build network helper \(BuildNetwork.netstackName) ended at once "
                        + "(\(Self.describe(exit))), so the build VM would have no network. "
                        + "Its last lines are in the daemon's log.")
            }
        }

        /// Called once when the helper has been reaped.
        func helperEnded(_ exit: HelperExit) {
            let lost: Bool = state.withLock { state in
                guard state.exit == nil else { return false }
                state.exit = exit
                if case .running = state.phase {
                    state.phase = .ended
                    return true
                }
                return false
            }
            log("\(BuildNetwork.netstackName) for \(vm.rawValue) ended: \(Self.describe(exit)).")
            if lost {
                onGatewayStopped(
                    vm,
                    "network gateway stopped: \(BuildNetwork.netstackName) of \(vm.rawValue) ended "
                        + "(\(Self.describe(exit))). The build VM has no network any more, so it "
                        + "is stopped and its build fails.")
            }
        }

        func detach() async {
            let helper: HelperProcess? = state.withLock { state in
                guard case .running(let helper) = state.phase else { return nil }
                state.phase = .detaching
                return helper
            }
            guard let helper else { return }
            await supervisor.stop(helper, grace: NetstackAttacher.stopGrace)
        }

        static func describe(_ exit: HelperExit) -> String {
            switch exit {
            case .exited(let code): return "exit status \(code)"
            case .signaled(let signal): return "signal \(signal)"
            case .unknown: return "its status is not known"
            }
        }
    }

#endif
