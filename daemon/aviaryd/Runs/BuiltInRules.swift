import AviaryConfig
import AviaryGateway
import AviaryKit
import Foundation

/// The rules of each rule id an agent definition may name, read from the app's
/// `Contents/Resources/built-in-rules/rules.json`. The file is one
/// JSON object: each key is a rule id a definition names, each value the list of rules it
/// brings. Every rule is checked by `schemas/rule.schema.json`. A file that cannot be read or
/// fails a check is refused whole: a run never starts with no rules or with part of them.
public struct BuiltInRules: Sendable, Equatable {
    /// The rules of each rule id, in file order within a list.
    public let table: [String: [GatewayRule]]
    /// The decoder each rule names, by the rule's id.
    public let decoders: [String: String]

    public init(table: [String: [GatewayRule]], decoders: [String: String] = [:]) {
        self.table = table
        self.decoders = decoders
    }

    /// The file name inside the `built-in-rules` folder.
    public static let fileName = "rules.json"

    /// The table of the file at `url`, or a plain message that says why it cannot be used.
    public static func load(contentsOf url: URL) throws(AviaryError) -> BuiltInRules {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw refuse(url, "it is missing or cannot be read")
        }
        return try parse(data, file: url)
    }

    /// The table of `data`, the bytes of the file at `url`.
    static func parse(_ data: Data, file url: URL) throws(AviaryError) -> BuiltInRules {
        guard data.count <= ConfigDocument.maximumFileBytes else {
            throw refuse(url, "it is larger than \(ConfigDocument.maximumFileBytes) bytes")
        }
        guard (try? JSONSerialization.jsonObject(with: data)) is [String: Any] else {
            throw refuse(url, "it is not a JSON object")
        }
        let root: ConfigNode
        do {
            root = try YamsParser().parse(data, fileURL: url).root
        } catch {
            throw refuse(url, "it is not a JSON object")
        }
        guard let entries = root.entries, !entries.isEmpty else {
            throw refuse(url, "it names no rules")
        }
        var table: [String: [GatewayRule]] = [:]
        var seen = Set<String>()
        var decoders: [String: String] = [:]
        for entry in entries {
            guard entry.key.wholeMatch(of: #/[a-z0-9][a-z0-9-]*/#) != nil else {
                throw refuse(
                    url,
                    "the rule id \"\(entry.key)\" is not lowercase letters, "
                        + "digits and hyphens")
            }
            guard let items = entry.value.sequence, !items.isEmpty else {
                throw refuse(url, "the rule id \(entry.key) has no list of rules")
            }
            var rules: [GatewayRule] = []
            for (index, item) in items.enumerated() {
                let path = KeyPath(keys: entry.key).appending(index: index)
                // `decoder` is no key of a rule of the configuration, so it is read first.
                let named = item.entries?.first { $0.key == "decoder" }?.value
                let plain =
                    item.entries.map { entries in
                        ConfigNode(
                            .mapping(entries.filter { $0.key != "decoder" }), mark: item.mark)
                    } ?? item
                if let first = SchemaPass.checkRule(plain, at: path).first {
                    throw refuse(
                        url,
                        "\(first.keyPath): \(first.problem)"
                            + (first.hint.map { " (\($0))" } ?? ""))
                }
                let rule = try gatewayRule(plain, url: url, place: path.description)
                do {
                    // The table is read for no agent, so there are no slots to give. The floor
                    // goes by the rule's own host, which is where its secret goes. A run holds
                    // the same rules again to its agent's slots (`RunNetworkPlan.make`).
                    let own = rule.credential.map {
                        RunAgentCredential(slot: $0, hosts: [rule.host], choices: [])
                    }
                    try AgentRules.checkCredentialSchema(
                        rule, agentCredentials: own.map { [$0] } ?? [],
                        where: "The rule \(rule.id)")
                } catch {
                    throw refuse(url, error.message)
                }
                if let problem = decoderProblem(named?.string, given: named != nil, rule: rule) {
                    throw refuse(url, problem)
                }
                decoders[rule.id] = named?.string
                guard seen.insert(rule.id).inserted else {
                    throw refuse(url, "the rule \(rule.id) appears more than once")
                }
                rules.append(rule)
            }
            table[entry.key] = rules
        }
        return BuiltInRules(table: table, decoders: decoders)
    }

    /// The rule of `node`, which passed the schema check.
    /// A rule whose schema the gateway decodes names that decoder; any other rule names none.
    private static func decoderProblem(_ named: String?, given: Bool, rule: GatewayRule)
        -> String?
    {
        let place = "the rule \(rule.id)"
        if let schema = rule.schema, !ModelSchemas.isKnown(schema: schema) {
            return "\(place) names a request schema Aviary does not know"
        }
        if given, named.map({ !ModelSchemas.schemaDecoders.values.contains($0) }) ?? true {
            return "\(place).decoder names a decoder Aviary does not know"
        }
        guard named == rule.schema.flatMap({ ModelSchemas.schemaDecoders[$0] }) else {
            return "\(place) does not name the decoder of its request schema"
        }
        return nil
    }

    private static func gatewayRule(_ node: ConfigNode, url: URL, place: String)
        throws(AviaryError) -> GatewayRule
    {
        func value(_ key: String) -> ConfigNode? {
            node.entries?.first { $0.key == key }?.value
        }
        guard let id = value("id")?.string, let host = value("host")?.string else {
            throw refuse(url, "\(place) has no id or host")
        }
        let networkProtocol = value("protocol")?.string ?? "http"
        guard networkProtocol == "http" else {
            throw refuse(url, "the rule \(id) is not an http rule")
        }
        return GatewayRule(
            id: id, name: value("name")?.string, networkProtocol: networkProtocol,
            host: host, port: value("port")?.wholeNumber,
            methods: value("methods")?.sequence?.compactMap(\.string) ?? [],
            paths: value("paths")?.sequence?.compactMap(\.string) ?? [],
            credential: value("credential")?.string,
            maxRequestBytes: value("maxRequestBytes")?.wholeNumber.map(Int64.init)
                ?? GatewayRule.defaultMaxRequestBytes,
            websocket: value("websocket")?.bool ?? false,
            schema: value("schema")?.string)
    }

    private static func refuse(_ url: URL, _ reason: String) -> AviaryError {
        AviaryError(
            .internal,
            message: "The built-in rules file \(url.path) cannot be used: \(reason). "
                + "Reinstall Aviary.")
    }
}
