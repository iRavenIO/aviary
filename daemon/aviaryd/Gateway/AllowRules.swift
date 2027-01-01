import AviaryCredentials
import AviaryKit
import Foundation

/// Pushes one allow rule to the network gateway of a running run. The runs task supplies the real one, over `RunGateway.push(allowRule:)`.
public protocol RunGatewayPushing: Sendable {
    /// Sends `allowRule` to the gateway of `run`. Throws when the run has no gateway or the
    /// gateway refused or did not take the rule; the rule is then not in force.
    func push(allowRule: GatewayRule, run: RunID) async throws(AviaryError)
    /// Takes the rule `removeRule` out of the gateway of `run`. Throws when the
    /// run has no gateway, the id is not held, the rule is a start rule or has a credential, or
    /// a helper did not take the message (the gateway then fails closed).
    func push(removeRule: String, run: RunID) async throws(AviaryError)
    /// Answers a key question of the gateway of `run`.
    func push(keyAnswer: GatewayKeyAnswer, id: UInt64, run: RunID) async throws(AviaryError)
    /// Switches the live network mode of `run` and returns the mode it replaces.
    func push(setMode: GatewayMode, run: RunID) async throws(AviaryError) -> GatewayMode
    /// The rules and the mode in force in the gateway of `run`; nil when it has none.
    func livePolicy(run: RunID) -> RunGateway.LivePolicy?
    /// Gives av-injector of `run` a password fake of the agent browser and its real value. Throws when the run has no gateway or av-injector did not take it.
    func push(browserSecret: GatewayBrowserSecret, run: RunID) async throws(AviaryError)
    /// Gives av-injector of `run` cookies of a browser data scope. Throws when the run
    /// has no gateway or av-injector did not take them.
    func push(browserCookies: [GatewayBrowserCookies], run: RunID) async throws(AviaryError)
    /// Drops the cookies and password fakes of a scope, or of some of its sites, from
    /// av-injector of `run`. Throws when the run has no gateway or
    /// av-injector did not take it.
    func push(clearBrowserScope: GatewayBrowserClear, run: RunID) async throws(AviaryError)
    /// Sets where the cookies sites set in `run` go: the encrypted store of its scope.
    func setBrowserCookieSink(
        run: RunID, _ sink: (@Sendable (GatewayBrowserCookieSeen) -> Void)?)
}

extension RunGatewayPushing {
    public func push(keyAnswer: GatewayKeyAnswer, id: UInt64, run: RunID) async throws(AviaryError)
    {
        throw AviaryError(
            .invalidState, message: "The run \(run.rawValue) has no network gateway.")
    }

    public func push(removeRule: String, run: RunID) async throws(AviaryError) {
        throw AviaryError(
            .invalidState,
            message: "The run \(run.rawValue) has no network gateway, so no rule can be removed.")
    }

    public func push(setMode: GatewayMode, run: RunID) async throws(AviaryError) -> GatewayMode {
        throw AviaryError(
            .invalidState,
            message: "The run \(run.rawValue) has no network gateway, so its mode cannot change.")
    }

    public func livePolicy(run: RunID) -> RunGateway.LivePolicy? { nil }

    public func push(browserSecret: GatewayBrowserSecret, run: RunID) async throws(AviaryError) {
        throw AviaryError(
            .invalidState,
            message: "The run \(run.rawValue) has no network gateway, so the typed password "
                + "cannot be used.")
    }

    public func push(browserCookies: [GatewayBrowserCookies], run: RunID) async throws(AviaryError)
    {
        throw AviaryError(
            .invalidState,
            message: "The run \(run.rawValue) has no network gateway, so no sign-in can be used.")
    }

    public func push(clearBrowserScope: GatewayBrowserClear, run: RunID) async throws(AviaryError) {
        throw AviaryError(
            .invalidState,
            message: "The run \(run.rawValue) has no network gateway, so it holds no sign-in.")
    }

    public func setBrowserCookieSink(
        run: RunID, _ sink: (@Sendable (GatewayBrowserCookieSeen) -> Void)?
    ) {}
}

/// The pusher until the runs task wires the real one: every push is refused.
public struct NoRunGateway: RunGatewayPushing {
    public init() {}

    public func push(allowRule: GatewayRule, run: RunID) async throws(AviaryError) {
        throw AviaryError(
            .invalidState,
            message: "The run \(run.rawValue) has no network gateway, so the rule cannot be "
                + "added to it.")
    }
}

/// The checks of an allow rule that a person adds to a running run, before anything is written
/// or pushed. The whole-file checks of the configuration (schema, unique ids, path grammar) run on the edited project file afterwards, in the daemon.
public enum AllowRules {
    /// The longest rule id, as a credential slot name (schema `identifier`). Starting value.
    public static let maximumIDLength = SlotName.maximumLength
    /// The longest rule name. Starting value.
    public static let maximumNameLength = 128
    /// The most methods and the most paths of one rule. Starting values.
    public static let maximumMethods = 16
    public static let maximumPaths = 64
    /// The longest path pattern, in bytes. Starting value.
    public static let maximumPathLength = 1024
    /// The largest `maxRequestBytes` one rule may set (1 GiB). Spec is silent.
    public static let maximumRequestBytes = 1 << 30
    /// The methods a rule may name (`schemas/rule.schema.json`).
    public static let methods: Set<String> = [
        "GET", "HEAD", "POST", "PUT", "PATCH", "DELETE", "OPTIONS",
    ]

    /// `rule` as the gateway takes it, or the reason it is refused. The error text never
    /// repeats a value the client sent.
    ///
    /// Refused: a rule without an id or a host; a rule that names a credential (`av-injector` refuses such an allow rule) or a request schema; protocol `tcp`; a host that is not a lowercase host name or `*.` and one, by the host rules of
    /// the policy, which also refuses an address, `localhost` and every name
    /// under it; a port outside 1 to 65535; an unknown method; a path that does not start
    /// with `/`.
    public static func gatewayRule(_ rule: ConfigRule) throws(AviaryError) -> GatewayRule {
        guard let id = rule.id, SlotName.isValid(id) else {
            throw refuse(
                "the id uses lowercase letters, digits and hyphens, starts with a letter or "
                    + "digit and has at most \(maximumIDLength) characters")
        }
        // The ids of the Mac loopback forward.
        guard !id.hasPrefix(GatewayWire.loopbackRulePrefix) else {
            throw refuse(
                "the id may not start with \(GatewayWire.loopbackRulePrefix), which Aviary keeps")
        }
        if rule.credential != nil {
            throw refuse(
                "a rule added with Allow cannot name a credential; add it to the project's "
                    + "configuration file instead")
        }
        if rule.schema != nil {
            throw refuse("a rule added with Allow cannot name a request schema")
        }
        if let networkProtocol = rule.protocol, networkProtocol != .http {
            throw refuse("only protocol http is in this version of Aviary")
        }
        guard let host = rule.host, isValid(host: host) else {
            throw refuse(
                "the host is a lowercase host name, or *. followed by one; not an address and "
                    + "not localhost")
        }
        if let name = rule.name {
            guard !name.isEmpty, name.count <= maximumNameLength,
                !name.unicodeScalars.contains(where: { $0.properties.generalCategory == .control })
            else { throw refuse("the name has 1 to \(maximumNameLength) characters") }
        }
        if let port = rule.port, !(1...65535).contains(port) {
            throw refuse("the port is 1 to 65535")
        }
        let methods = rule.methods ?? []
        guard methods.count <= maximumMethods, methods.allSatisfy(Self.methods.contains) else {
            throw refuse("the methods are among \(Self.methods.sorted().joined(separator: ", "))")
        }
        let paths = rule.paths ?? []
        guard paths.count <= maximumPaths,
            paths.allSatisfy({
                $0.hasPrefix("/") && $0.utf8.count <= maximumPathLength
                    && !$0.unicodeScalars.contains(where: { $0.value <= 0x20 || $0.value == 0x7F })
            })
        else {
            throw refuse(
                "at most \(maximumPaths) paths, each starting with / and without spaces or "
                    + "control characters")
        }
        if let bytes = rule.maxRequestBytes, !(0...maximumRequestBytes).contains(bytes) {
            throw refuse("maxRequestBytes is 0 to \(maximumRequestBytes)")
        }
        return GatewayRule(
            id: id, name: rule.name, host: host, port: rule.port, methods: methods,
            paths: paths,
            maxRequestBytes: rule.maxRequestBytes.map(Int64.init)
                ?? GatewayRule.defaultMaxRequestBytes,
            websocket: rule.websocket ?? false)
    }

    /// An exact host name by the policy's rules, or `*.` and one.
    static func isValid(host: String) -> Bool {
        if host.hasPrefix("*.") {
            let base = String(host.dropFirst(2))
            return base.contains(".") && CredentialStore.isValid(host: base)
        }
        return CredentialStore.isValid(host: host)
    }

    private static func refuse(_ reason: String) -> AviaryError {
        AviaryError(.invalidState, message: "The allow rule is not valid: \(reason).")
    }
}
