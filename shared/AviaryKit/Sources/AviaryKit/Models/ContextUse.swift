import Foundation

/// The class of a model call: the value of the request header `x-claude-code-request-class`
/// the gateway read (amendment C44). A `context` event without it counts as `main`.
public enum RequestClass: String, Sendable, CaseIterable {
    case main
    case subagent
    case workflow
    case compaction
    case auxiliary
}

/// The share of one MCP server in the tool definitions of a request (amendment C44): the
/// server's name, the count of its tool definitions and their size in bytes. It carries no
/// description, schema or tool name. The group `other` holds the names that were not kept and
/// the servers beyond `maxCount`.
public struct MCPServerUse: Sendable, Equatable, Hashable {
    /// The most groups of one event.
    public static let maxCount = 32
    /// The longest server name, in bytes.
    public static let maxNameBytes = 64
    /// The fixed group of the names that were not kept.
    public static let other = "other"

    public var server: String
    public var tools: Int64
    public var bytes: Int64

    public init(server: String, tools: Int64, bytes: Int64) {
        self.server = server
        self.tools = tools
        self.bytes = bytes
    }

    /// 1 to `maxNameBytes` bytes of ASCII letters, digits, `-` and `_`.
    public static func isValidName(_ name: String) -> Bool {
        let bytes = name.utf8
        return !bytes.isEmpty && bytes.count <= maxNameBytes
            && bytes.allSatisfy {
                ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x5A)
                    || ($0 >= 0x61 && $0 <= 0x7A) || $0 == 0x5F || $0 == 0x2D
            }
    }

    /// Nil when `list` keeps every bound of `gateway/internal/wire/event.go` (`validateMCP`):
    /// 1 to `maxCount` groups, valid unique names, at least one tool each, bytes from 0 whose sum
    /// is `total`; else the rule it breaks.
    public static func violation(of list: [MCPServerUse], total: Int64?) -> String? {
        guard !list.isEmpty else { return "empty" }
        guard list.count <= maxCount else { return "more than \(maxCount) entries" }
        var seen = Set<String>()
        var sum: Int64 = 0
        for group in list {
            guard isValidName(group.server) else {
                return "a server name is not in the allowed form"
            }
            guard seen.insert(group.server).inserted else { return "duplicate server" }
            guard group.tools >= 1, group.bytes >= 0, group.bytes <= Int64.max - sum else {
                return "a count is out of range"
            }
            sum += group.bytes
        }
        guard sum == total else { return "the bytes do not sum to \(TraceKeys.mcpToolDefsBytes)" }
        return nil
    }
}

extension Event {
    /// The class of a `context` event's model call, or nil when the event has none or a value
    /// that is not one of the classes. A reader counts nil as `main`.
    /// The class is the agent's own word (amendment C44): use it for display only. Never drop
    /// or ignore an event because of it; the warn and act marks look at every request.
    public var requestClass: RequestClass? {
        guard kind == .context, case .object(let attrs)? = attrs,
            case .string(let text)? = attrs[TraceKeys.requestClass]
        else { return nil }
        return RequestClass(rawValue: text)
    }

    /// The MCP servers of a `context` event, largest first as stored, or empty when the event
    /// has none. A list that breaks any bound of `MCPServerUse.violation` is refused whole and
    /// gives empty, so a bad record cannot show a wrong share.
    public var mcpServers: [MCPServerUse] {
        guard kind == .context, case .object(let attrs)? = attrs,
            case .array(let items)? = attrs[TraceKeys.mcpServers],
            items.count <= MCPServerUse.maxCount
        else { return [] }
        var out: [MCPServerUse] = []
        for item in items {
            guard case .object(let fields) = item, fields.count == 3,
                case .string(let server)? = fields["server"],
                case .int(let tools)? = fields["tools"], case .int(let bytes)? = fields["bytes"]
            else { return [] }
            out.append(MCPServerUse(server: server, tools: tools, bytes: bytes))
        }
        guard case .int(let total)? = attrs[TraceKeys.mcpToolDefsBytes],
            MCPServerUse.violation(of: out, total: total) == nil
        else { return [] }
        return out
    }
}
