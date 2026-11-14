import Foundation

public enum RuleProtocol: String, Sendable, Codable, CaseIterable {
    case http
    case tcp
}

/// Spec 10.4, one network rule. Rules live in configuration files and the app bundle, not in
/// the database.
public struct Rule: Sendable, Equatable, Codable {
    public var id: String
    public var name: String?
    /// `http` when absent.
    public var `protocol`: RuleProtocol?
    public var host: String
    public var port: Int?
    public var methods: [String]?
    public var paths: [String]?
    public var credential: String?
    public var maxRequestBytes: Int?
    public var websocket: Bool?
    public var schema: String?

    public init(
        id: String, name: String? = nil, protocol: RuleProtocol? = nil, host: String,
        port: Int? = nil, methods: [String]? = nil, paths: [String]? = nil,
        credential: String? = nil, maxRequestBytes: Int? = nil, websocket: Bool? = nil,
        schema: String? = nil
    ) {
        self.id = id
        self.name = name
        self.protocol = `protocol`
        self.host = host
        self.port = port
        self.methods = methods
        self.paths = paths
        self.credential = credential
        self.maxRequestBytes = maxRequestBytes
        self.websocket = websocket
        self.schema = schema
    }
}
