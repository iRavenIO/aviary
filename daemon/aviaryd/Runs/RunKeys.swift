import AviaryConfig
import AviaryCredentials
import AviaryGateway
import AviaryKit
import Foundation

/// The project of a run and the policy it starts with, for the keys of the person.
public struct RunKeyScope: Sendable, Equatable {
    public var project: String
    public var policy: PolicyDocument?
    /// The variables that the agent's start sets itself.
    public var variables: Set<String>
    /// Whether the policy lets an answer "always for this project" about a key count.
    public var keepsKeyAnswers = true

    public init(
        project: String, policy: PolicyDocument? = nil, variables: Set<String> = []
    ) {
        self.variables = variables
        self.project = project
        self.policy = policy
    }
}

/// The keys of the person in one run. They come from the key store alone, so a project's file can
/// neither add one nor give one a host.
enum RunKeys {
    struct Key: Equatable {
        var slot: CredentialSlot
        var use: KeyUse
        /// The hosts of this run the key may go to: those of the key that the policy leaves open.
        var hosts: [String]
        /// The hosts for which the person is not asked.
        var allowedHosts: Set<String> = []
    }

    struct Outcome: Equatable {
        var plan: RunNetworkPlan
        var keys: [Key] = []
        /// What the person should know: a host that got no key.
        var notes: [String] = []
    }

    /// `plan` with the rules of the keys that `scope` may use. A host that a rule of the
    /// configuration names keeps that rule's methods and paths; another host gets a rule of its
    /// own, when the policy lets one be added. The rules come first, so that the key's rule
    /// decides. A host of the agent's own sign-in, or of a model API rule, gets no key.
    static func add(
        _ slots: [CredentialSlot], to plan: RunNetworkPlan, scope: RunKeyScope,
        agentCredentials: [RunAgentCredential]
    ) throws(AviaryError) -> Outcome {
        var out = Outcome(plan: plan)
        let own = Set(
            agentCredentials.flatMap { credential in
                [credential.slot]
                    + credential.choices.map { RunSignIn.slot(of: credential, way: $0.id) }
            })
        let keys = slots.filter { $0.use != nil && !own.contains($0.name.rawValue) }
        for slot in keys where plan.slots.contains(slot.name.rawValue) {
            try check(slot, plan: plan, scope: scope)
        }
        let names = Set(keys.map(\.name.rawValue))
        out.plan.slots.removeAll(where: names.contains)
        let agentRules = plan.modeRules.allowlist + plan.modeRules.open
        let fixed = Set(agentRules.map(\.id) + plan.modeRules.mcp.ruleIds)
        var taken = Set(
            (plan.rules + agentRules).filter { rule in
                rule.schema != nil || plan.modeRules.mcp.ruleIds.contains(rule.id)
                    || rule.credential.map { !names.contains($0) } ?? false
            }.map(\.host))
        var added: [GatewayRule] = []
        let agentVariables = scope.variables.union(
            agentCredentials.flatMap(\.choices).map(\.environment))
        for slot in keys {
            guard let use = slot.use, use.includes(project: scope.project) else { continue }
            guard !agentVariables.contains(use.variable) else {
                out.notes.append(
                    "The key \(slot.label) is not used: the agent needs the variable "
                        + "\(use.variable) itself.")
                continue
            }
            var hosts: [String] = []
            for host in slot.hosts {
                guard !taken.contains(host) else {
                    out.notes.append(
                        "The key \(slot.label) is not used for \(host): another sign-in has it.")
                    continue
                }
                let named = out.plan.rules.filter { $0.host == host && !fixed.contains($0.id) }
                let bypassed = GatewayRule(id: "key", host: host, credential: slot.name.rawValue)
                guard (try? BypassList.refuseRules(plan.bypass, rules: [bypassed])) != nil else {
                    out.notes.append(
                        "The key \(slot.label) is not used for \(host): its traffic passes unread.")
                    continue
                }
                if named.isEmpty {
                    guard mayAdd(host, scope.policy) else {
                        out.notes.append(
                            "The key \(slot.label) is not used for \(host): the policy does not "
                                + "allow this host.")
                        continue
                    }
                    added.append(
                        GatewayRule(
                            id: "key-\(added.count + 1)", name: "Key \(slot.label)", host: host,
                            port: 443, methods: AllowRules.methods.sorted(),
                            credential: slot.name.rawValue,
                            maxRequestBytes: Int64(AllowRules.maximumRequestBytes)))
                } else {
                    out.plan.rules.removeAll { rule in named.contains { $0.id == rule.id } }
                    added += named.map { rule in
                        var rule = rule
                        rule.credential = slot.name.rawValue
                        return rule
                    }
                }
                taken.insert(host)
                hosts.append(host)
            }
            if !hosts.isEmpty { out.keys.append(Key(slot: slot, use: use, hosts: hosts)) }
        }
        let ids = Set(out.plan.rules.map(\.id))
        out.plan.rules =
            added.map { rule in
                var rule = rule
                while ids.contains(rule.id) { rule.id += "-k" }
                return rule
            } + out.plan.rules
        return out
    }

    /// A rule that names a key may not give it a project or a host that the key does not list.
    private static func check(
        _ slot: CredentialSlot, plan: RunNetworkPlan, scope: RunKeyScope
    ) throws(AviaryError) {
        guard slot.use?.includes(project: scope.project) ?? false else {
            throw AviaryError(
                .configInvalid,
                message: "A rule names the key \(slot.name), which this project may not use.")
        }
        for rule in plan.rules where rule.credential == slot.name.rawValue {
            guard slot.hosts.contains(rule.host) else {
                throw AviaryError(
                    .configInvalid,
                    message: "The rule \(rule.id) sends the key \(slot.name) to a host the key "
                        + "does not list.")
            }
        }
    }

    private static func mayAdd(_ host: String, _ policy: PolicyDocument?) -> Bool {
        (try? PolicyGate.checkAddNetworkRule(host: host, under: policy)) != nil
    }

    /// The credential as the gateway takes it. A key of the authorization field works in each of
    /// its forms, so that one token serves an API and Git.
    static func credential(_ key: Key, placeholder: String, secret: Secret) -> GatewayCredential {
        var made = GatewayCredential(
            slot: key.slot.name.rawValue, kind: .authorization, placeholder: placeholder,
            secret: secret)
        if case .header(let header, _) = key.slot.kind, !isAuthorization(key.slot.kind) {
            made.kind = .header
            made.header = header.lowercased()
            made.prefix = key.slot.kind.formatPrefix
        }
        made.hosts = key.hosts
        made.askHosts = key.hosts.filter { !key.allowedHosts.contains($0) }
        return made
    }

    private static func isAuthorization(_ kind: CredentialKind) -> Bool {
        switch kind {
        case .basicAuth: true
        case .header(let name, let format):
            name.lowercased() == "authorization"
                && ["{secret}", "Bearer {secret}", "token {secret}"].contains(format)
        }
    }

    /// The variables that hold the placeholders, and the settings with which Git asks for the
    /// placeholder of a host over HTTPS.
    static func environment(_ keys: [(key: Key, placeholder: String)]) -> [String: String] {
        var out: [String: String] = [:]
        var git = 0
        for (key, placeholder) in keys {
            out[key.use.variable] = placeholder
            guard isAuthorization(key.slot.kind) else { continue }
            for host in key.hosts {
                out["GIT_CONFIG_KEY_\(git)"] = "credential.https://\(host).helper"
                out["GIT_CONFIG_VALUE_\(git)"] =
                    "!f() { test \"$1\" = get && echo username=x-access-token && "
                    + "echo \"password=$\(key.use.variable)\"; }; f"
                git += 1
            }
        }
        if git > 0 { out["GIT_CONFIG_COUNT"] = String(git) }
        return out
    }
}
