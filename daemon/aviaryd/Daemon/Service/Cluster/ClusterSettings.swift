import AviaryKit
import Foundation

/// The settings of a run on a cluster: one JSON object with the names of the policy contract as its
/// keys. It holds what this Mac asked for; the policy of the cluster can hold the run to less.
struct ClusterSettings: Sendable, Equatable {
    static let mode = "run.network.mode"
    static let allow = "run.network.allow"

    private(set) var members: [String: RecordJSON]

    init(_ data: Data) {
        if case .object(let all)? = try? JSONDecoder().decode(RecordJSON.self, from: data) {
            members = all
        } else {
            members = [:]
        }
    }

    /// The keys a cluster carries out, or refuses by their name so that the person hears of it.
    private static let sent = [
        mode, allow, "run.network.deny", "run.network.blockAddresses",
        "run.network.blockCountries", "run.maxMinutes", "run.maxModelCalls",
        "run.agent.skipPermissions", "run.agent.model", "run.agent.effort", "run.agent.args",
        "run.agent.subagents", "run.agent.modelGateway.address", "run.agent.modelGateway.ceiling",
    ]

    /// Settings that open something or hand something over, and that a cluster has nothing for.
    private static let onlyHere = [
        "run.network.allowPrivate", "run.network.tlsPassthrough", "run.filesystem.volumes",
        "run.ports", "run.agent.mcp.allow",
    ]

    /// What a run is asked for, out of the configuration that the files of this Mac give.
    /// `unused` names the settings that somebody made and that have no effect on a cluster.
    static func of(_ config: RecordJSON) -> (settings: ClusterSettings, unused: [String]) {
        func value(_ key: String) -> RecordJSON? {
            var at: RecordJSON? = config
            for name in key.split(separator: ".") {
                guard case .object(let members)? = at else { return nil }
                at = members[String(name)]
            }
            switch at {
            case .null?, .array([])?, .object([:])?, .string("")?: return nil
            default: return at
            }
        }
        var out = ClusterSettings(Data())
        for key in sent { out.members[key] = value(key) }
        return (out, onlyHere.filter { value($0) != nil })
    }

    var data: Data { (try? JSONEncoder().encode(RecordJSON.object(members))) ?? Data("{}".utf8) }

    var mode: NetworkMode {
        if case .string(let text)? = members[Self.mode], let mode = NetworkMode(rawValue: text) {
            return mode
        }
        return .allowlist
    }

    var skipsPermissions: Bool { members["run.agent.skipPermissions"] == .bool(true) }

    func text(_ key: String) -> String? {
        if case .string(let text)? = members[key] { return text }
        return nil
    }

    private var entries: [RecordJSON] {
        if case .array(let all)? = members[Self.allow] { return all }
        return []
    }

    /// The rules with an id each. One that has none gets its place as the id.
    var rules: [RunPolicyRule] {
        entries.enumerated().compactMap { index, entry in
            switch entry {
            case .string(let host):
                return RunPolicyRule(
                    id: Self.place(index), host: host, methods: [], paths: [], hasCredential: false)
            case .object(let members):
                guard case .string(let host)? = members["host"] else { return nil }
                var port: Int?
                if case .int(let number)? = members["port"] { port = Int(exactly: number) }
                return RunPolicyRule(
                    id: Self.id(members, index), host: host, port: port,
                    methods: Self.texts(members["methods"]), paths: Self.texts(members["paths"]),
                    hasCredential: members["credential"].map { $0 != .null } ?? false)
            default: return nil
            }
        }
    }

    private static func place(_ index: Int) -> String { "rule-\(index + 1)" }

    private static func id(_ members: [String: RecordJSON], _ index: Int) -> String {
        if case .string(let id)? = members["id"] { return id }
        return place(index)
    }

    private static func texts(_ value: RecordJSON?) -> [String] {
        guard case .array(let all)? = value else { return [] }
        return all.compactMap { if case .string(let text) = $0 { text } else { nil } }
    }

    /// The change that adds a rule: the whole new list, as the API of a run wants it.
    func adding(_ rule: ConfigRule) throws -> Data {
        let new = try JSONDecoder().decode(RecordJSON.self, from: JSONEncoder().encode(rule))
        return try Self.change(Self.allow, .array(entries + [new]))
    }

    /// The change that takes a rule out. Nil when there is none with this id.
    func removing(_ rule: String) throws -> Data? {
        let left = entries.enumerated().filter { index, entry in
            if case .object(let members) = entry { return Self.id(members, index) != rule }
            return Self.place(index) != rule
        }.map(\.element)
        return left.count == entries.count ? nil : try Self.change(Self.allow, .array(left))
    }

    static func change(_ key: String, _ value: RecordJSON) throws -> Data {
        try JSONEncoder().encode(RecordJSON.object([key: value]))
    }
}
