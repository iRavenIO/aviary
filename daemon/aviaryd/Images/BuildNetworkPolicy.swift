import AviaryGateway
import AviaryKit
import AviaryVM
import Foundation

// The network of a build VM (M3 plan task 19, ruling G11). A build goes through the same three
// gateway helpers as a run, in allowlist mode and with no credential. The hosts are the base
// hosts of `BuildNetwork.buildRules(agentId:)` (the common hosts and the build's own agent's
// download hosts, amendment C59) plus the rules of `image.build.network.allow`. The build gets
// a CA of its own from its gateway, sent in `ConfigureBuild.caCertificate`; the guest's clean step
// removes it from the image.

/// What the gateway of one build VM enforces.
public struct BuildNetworkPolicy: Sendable, Equatable {
    /// Every allow rule: the base rules first, then the project's, in the order written.
    public let rules: [GatewayRule]

    /// Always allowlist: ruling G11 gives builds no open mode.
    public var mode: GatewayMode { .allowlist }

    /// The hosts the build may reach, each once, in rule order.
    public var hosts: [String] {
        var seen = Set<String>()
        return rules.map(\.host).filter { seen.insert($0).inserted }
    }

    private init(rules: [GatewayRule]) {
        self.rules = rules
    }

    /// The policy of a build whose agent is not known: Ubuntu and Node.js only, no agent's
    /// download host (amendment C59). An image session uses it.
    public static let base = BuildNetworkPolicy(rules: BuildNetwork.buildRules(agentId: nil))

    /// The policy of a base image build of `agentId`, or of a project that names no extra host:
    /// the common hosts and that agent's own download hosts, never another agent's.
    public static func base(agentId: String?) -> BuildNetworkPolicy {
        BuildNetworkPolicy(rules: BuildNetwork.buildRules(agentId: agentId))
    }

    /// The policy of a Golden Image build of `agentId` from its image section. With no agent
    /// the build gets no agent's download host.
    public init(_ image: EffectiveImage, agentId: String? = nil) throws(AviaryError) {
        self = try Self.make(
            mode: image.buildNetworkMode, allow: image.buildNetworkAllow, agentId: agentId)
    }

    /// The policy from `image.build.network`.
    ///
    /// - `mode`: nil and `allowlist` mean allowlist. `open` is refused: ruling G11 runs every
    ///   build in allowlist mode, so the build reaches only the hosts it names.
    /// - `allow`: each rule is checked as a run's rule is (`AllowRules.gatewayRule`): an id of
    ///   the slot-name form, a lowercase host name or `*.` and one (no address, no `localhost`,
    ///   nothing the policy always blocks), a port from 1 to 65535, known methods, paths that
    ///   start with `/`. A rule that names a credential is refused, since a build VM never gets
    ///   one (spec 7.8). A rule that names a request schema is refused too.
    ///
    /// Throws `configInvalid` with a message that names the key.
    /// - `agentId`: the build's agent, whose download hosts the base rules hold; nil gives
    ///   the common hosts only.
    public static func make(
        mode: ConfigNetworkMode?, allow: [ConfigRule], agentId: String? = nil
    ) throws(AviaryError) -> BuildNetworkPolicy {
        if mode == .open {
            throw AviaryError(
                .configInvalid,
                message: "image.build.network.mode is \"open\", but an image build reaches only "
                    + "the hosts it names. Set image.build.network.mode to \"allowlist\" or "
                    + "remove it, and list the hosts the build needs in "
                    + "image.build.network.allow.")
        }
        // Amendment C65: mode blocked keeps the agent's own rules, and a build runs no agent.
        // Amendment C71: mode agent-mcp adds the run's MCP servers to blocked; a build has none.
        if let mode, mode == .blocked || mode == .agentMcp {
            throw AviaryError(
                .configInvalid,
                message: "image.build.network.mode is \"\(mode.rawValue)\", which is a mode for "
                    + "runs only. Set image.build.network.mode to \"allowlist\" or remove it.")
        }
        var rules = BuildNetwork.buildRules(agentId: agentId)
        var ids = Set(rules.map(\.id))
        guard allow.count <= GatewayWire.maxRules - rules.count else {
            throw AviaryError(
                .configInvalid,
                message: "image.build.network.allow has \(allow.count) rules; at most "
                    + "\(GatewayWire.maxRules - rules.count) are allowed.")
        }
        for (index, rule) in allow.enumerated() {
            let name = "Rule \(index + 1) of image.build.network.allow"
            if rule.credential != nil {
                throw AviaryError(
                    .configInvalid,
                    message: "\(name) names a credential, and a build VM never gets a "
                        + "credential. Remove credential from the rule.")
            }
            // Spec is silent on a request schema in a build rule. Schemas check model API
            // requests, which a build does not make, so a build rule may not name one.
            if rule.schema != nil {
                throw AviaryError(
                    .configInvalid,
                    message: "\(name) names a request schema, which a build rule cannot use. "
                        + "Remove schema from the rule.")
            }
            var plain = rule
            // Spec is silent: a rule without an id gets `allow-<n>`, n from 1, as a run's does.
            plain.id = rule.id ?? "allow-\(index + 1)"
            let made: GatewayRule
            do throws(AviaryError) {
                made = try AllowRules.gatewayRule(plain)
            } catch {
                throw AviaryError(
                    .configInvalid,
                    message: "\(name): "
                        + error.message.replacingOccurrences(
                            of: "The allow rule is not valid: ", with: ""))
            }
            guard ids.insert(made.id).inserted else {
                throw AviaryError(
                    .configInvalid,
                    message: "\(name) uses the id \"\(made.id)\", which another build rule has "
                        + "already. Give the rule an id of its own.")
            }
            rules.append(made)
        }
        return BuildNetworkPolicy(rules: rules)
    }

    /// The entry of `GatewayPlans` for build `build`: allowlist, these rules, no deny list, no
    /// private range, no credential, and a CA named after the build.
    public func entry(build: BuildID) -> GatewayPlanEntry {
        GatewayPlanEntry(mode: mode, rules: rules, caName: build.rawValue)
    }
}

// MARK: Build gateways

/// The network gateways of build VMs, as the build driver reaches them.
public protocol BuildGateways: Sendable {
    /// Registers what the VM of `build` enforces, before the VM boots. Throws `conflict` when
    /// the build has a plan already.
    func register(_ policy: BuildNetworkPolicy, build: BuildID) throws(AviaryError)
    /// The CA certificate in PEM of the build's gateway, once the VM booted. Nil when this setup
    /// has no build gateways. Throws when the build has a plan but no certificate.
    func caCertificate(build: BuildID) throws(AviaryError) -> String?
    /// The message of the build's gateway when it ended on its own ("network gateway stopped").
    func stoppedMessage(build: BuildID) -> String?
    /// Removes the plan and stops the gateway if it still runs. Safe to repeat.
    func release(build: BuildID) async
}

/// No build gateways of its own: the build VM gets the attacher's default plan
/// (`BuildNetwork.defaultPlan`, the base hosts) and `ConfigureBuild` carries no CA. Tests that
/// have no gateway use it.
public struct NoBuildGateways: BuildGateways {
    public init() {}
    public func register(_ policy: BuildNetworkPolicy, build: BuildID) throws(AviaryError) {}
    public func caCertificate(build: BuildID) throws(AviaryError) -> String? { nil }
    public func stoppedMessage(build: BuildID) -> String? { nil }
    public func release(build: BuildID) async {}
}

/// The gateways of build VMs over the plan registry of the VMs' network.
public struct LiveBuildGateways: BuildGateways {
    let plans: GatewayPlans
    let certificate: @Sendable (VMID) -> String?
    let stop: @Sendable (VMID) async -> Void

    /// - Parameters:
    ///   - plans: the registry the network attacher reads (`BuildNetwork.plans`).
    ///   - certificate: the CA certificate of the gateway of a VM; nil when none runs.
    ///   - stop: stops the gateway of a VM if it still runs.
    public init(
        plans: GatewayPlans, certificate: @escaping @Sendable (VMID) -> String?,
        stop: @escaping @Sendable (VMID) async -> Void
    ) {
        self.plans = plans
        self.certificate = certificate
        self.stop = stop
    }

    /// The gateways of `network`.
    public init(network: BuildNetwork) {
        self.init(
            plans: network.plans,
            certificate: { network.gateway(for: $0)?.caCertificatePEM },
            stop: { await network.gateway(for: $0)?.stop() })
    }

    public func register(_ policy: BuildNetworkPolicy, build: BuildID) throws(AviaryError) {
        try plans.register(policy.entry(build: build), for: .build(build.rawValue))
    }

    public func caCertificate(build: BuildID) throws(AviaryError) -> String? {
        guard let vm = plans.vm(of: .build(build.rawValue)) else {
            throw AviaryError(
                .imageBuildFailed,
                message: "The build VM did not get its network gateway, so the build has no CA "
                    + "certificate and cannot reach its hosts.")
        }
        guard let pem = certificate(vm), !pem.isEmpty else {
            throw AviaryError(
                .imageBuildFailed,
                message: "The build VM's network gateway gave no CA certificate, so the build "
                    + "cannot reach its hosts over HTTPS.")
        }
        return pem
    }

    public func stoppedMessage(build: BuildID) -> String? {
        plans.stoppedMessage(of: .build(build.rawValue))
    }

    public func release(build: BuildID) async {
        if let vm = plans.remove(.build(build.rawValue)) {
            await stop(vm)
        }
    }
}
