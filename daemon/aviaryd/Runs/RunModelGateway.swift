import AviaryConfig
import AviaryGateway
import AviaryKit
import AviaryStorage
import Foundation

/// `run.agent.modelGateway`: a server in the place of the agent's provider, which holds the keys of
/// the provider and the ceilings of cost. With an address the agent signs in with a key for that
/// address, and its providers are closed.
public struct RunModelGateway: Sendable, Equatable {
    /// `https://<host>[/<base>]`.
    public var address: String
    public var host: String
    /// Empty, or a path without a slash at its end.
    public var base: String
    /// What one run may cost, in the unit of the gateway.
    public var ceiling: Int64?

    /// nil for a text that is no address with `https` on port 443.
    public init?(address: String, ceiling: Int? = nil) {
        guard let url = URLComponents(string: address), url.scheme == "https",
            let host = url.host, !host.isEmpty, url.port == nil, url.user == nil,
            url.query == nil, url.fragment == nil, !url.path.hasSuffix("/")
        else { return nil }
        self.address = address
        self.host = host
        self.base = url.path
        self.ceiling = ceiling.map(Int64.init)
    }

    /// The setting of a resolved configuration.
    static func read(
        _ agent: ConfigRun.Agent?, policy: PolicyDocument?
    ) throws(AviaryError) -> RunModelGateway? {
        guard let address = agent?.modelGateway?.address else { return nil }
        let path = KeyPath(keys: "run", "agent", "modelGateway", "ceiling")
        let ceiling = try PolicyChoice.number(policy, path, want: agent?.modelGateway?.ceiling)
        guard let gateway = RunModelGateway(address: address, ceiling: ceiling) else {
            throw AviaryError(
                .configInvalid,
                message: "run.agent.modelGateway.address must be an https address on port 443.")
        }
        return gateway
    }

    /// The ways to sign in that count: without an address those at a provider, and with one the
    /// way with a key for it, which then is for the host of the gateway alone.
    public static func ways(
        _ credentials: [RunAgentCredential], through gateway: RunModelGateway?
    ) -> [RunAgentCredential] {
        credentials.compactMap { credential in
            var credential = credential
            credential.choices.removeAll { ($0.modelGateway == nil) != (gateway == nil) }
            guard let gateway else { return credential }
            credential.hosts = [gateway.host]
            for index in credential.choices.indices {
                credential.choices[index].hint =
                    "The model calls of your runs go to \(gateway.address) with this key, and "
                    + "no longer to the provider. That gateway pays for them."
            }
            return credential.choices.isEmpty ? nil : credential
        }
    }

    /// Puts the gateway in the place of the provider in what the run starts with. `nil` only takes
    /// the ways away that need one.
    static func apply(
        _ gateway: RunModelGateway?, to launch: inout RunAgentLaunch,
        config: inout FrozenRunConfig, desktop: Bool
    ) throws(AviaryError) {
        let all = launch.credentials
        if let wanted = config.agentSignIn {
            let way = all.flatMap(\.choices).first { $0.id == wanted }
            if way?.modelGateway != nil, gateway == nil {
                throw AviaryError(
                    .configInvalid,
                    message: "The sign-in way \(wanted) needs the address of a model gateway. Set "
                        + "run.agent.modelGateway.address.")
            }
            if way != nil, way?.modelGateway == nil, let gateway {
                throw AviaryError(
                    .configInvalid,
                    message: "This run sends its model calls to the gateway \(gateway.address), so "
                        + "it cannot sign in with \(wanted). Remove run.agent.signIn, or "
                        + "run.agent.modelGateway.address.")
            }
        }
        launch.credentials = ways(all, through: gateway)
        guard let gateway else { return }
        guard !desktop else {
            throw AviaryError(
                .configInvalid,
                message: "run.agent.modelGateway.address is set, and this app signs in by itself. "
                    + "It cannot send its calls to a model gateway.")
        }
        guard !all.isEmpty else { return }
        guard let way = launch.credentials.first?.choices.first else {
            throw AviaryError(
                .configInvalid,
                message: "\(launch.displayName) cannot send its calls to a model gateway.")
        }
        let providers = all.flatMap(\.hosts)
        guard !providers.contains(gateway.host) else {
            throw AviaryError(
                .configInvalid,
                message: "run.agent.modelGateway.address is the address of the provider itself. "
                    + "Remove it, and sign in with a key of the provider.")
        }
        config.agentSignIn = way.id
        if let variable = way.modelGateway?.variable {
            launch.environment[variable] = gateway.address
        }
        for index in launch.credentials.indices {
            for choice in launch.credentials[index].choices.indices {
                launch.credentials[index].choices[choice].launchArgs = launch.credentials[index]
                    .choices[choice].launchArgs.map {
                        $0.replacingOccurrences(of: "{gateway}", with: gateway.address)
                    }
            }
        }
        let slots = Set(launch.credentials.map(\.slot))
        // What a provider has for its own tools alone, such as the settings of an account, no
        // gateway has.
        launch.rules = launch.rules.compactMap { rule in
            guard providers.contains(rule.host) else { return rule }
            guard let slot = rule.credential, slots.contains(slot), rule.schema != nil else {
                return nil
            }
            var rule = rule
            rule.modelGateway = GatewayModelGateway(
                provider: rule.host, base: gateway.base, run: "", ceiling: gateway.ceiling)
            rule.host = gateway.host
            rule.paths = rule.paths.map { gateway.base + $0 }
            return rule
        }
        let closed = config.network.deny ?? []
        config.network.deny = closed + providers.filter { !closed.contains($0) }
    }

    /// The rules with the id of the run that their calls name.
    static func named(_ rules: [GatewayRule], run: String) -> [GatewayRule] {
        rules.map { rule in
            var rule = rule
            rule.modelGateway?.run = run
            return rule
        }
    }

    // MARK: Ceilings. The gateway counts and refuses; the run then ends as a Stop ends it.

    /// The member of `runs.stats` that says a ceiling ended the run, with whose it is.
    static let member = "modelGatewayCeiling"
    /// The ceiling of the run itself.
    static let ofRun = "run"

    static func reached(_ run: Run) -> String? {
        guard case .object(let stats)? = run.stats, case .string(let of)? = stats[member]
        else { return nil }
        return of
    }

    static func reason(_ of: String) -> String {
        "the model gateway lets it cost no more" + whose(of)
    }

    static func refused(_ of: String) -> String {
        "The model gateway refused a call, because a ceiling of cost is reached" + whose(of) + "."
    }

    private static func whose(_ of: String) -> String { of.isEmpty ? "" : " (ceiling: \(of))" }
}
