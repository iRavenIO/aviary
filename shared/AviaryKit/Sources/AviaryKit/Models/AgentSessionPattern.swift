import Foundation

/// Where an agent keeps its session files and how the session id is read from a path: the
/// `sessions` block of an agent definition. A file that matches holds a
/// session, and nothing about the agent itself is known here.
///
/// `root` is a folder below the agent's home. `pattern` is the path below it, part by part. Text
/// stands for itself, and these stand for more:
///
/// - `{session}`: the id, a canonical lowercase UUID (`AgentSessionId`). Once, in the last part.
/// - `{folder}`: a whole part with any name.
/// - `{digits:N}`: exactly N digits, 1 to 9.
/// - `{stamp}`: one or more of `0-9`, `T`, `:`, `.` and `-`. At most once in a part.
public struct AgentSessionPattern: Sendable, Equatable {
    /// The folder below the agent's home, clean and relative, for example `.agent/sessions`.
    public let root: String
    /// The pattern as written.
    public let pattern: String
    private let parts: [[Token]]

    private enum Token: Sendable, Equatable {
        case text([UInt8])
        case digits(Int)
        case stamp, session, folder

        /// The bytes it takes, or nil when that differs from path to path.
        var length: Int? {
            switch self {
            case .text(let bytes): bytes.count
            case .digits(let count): count
            case .session: AgentSessionId.length
            case .stamp, .folder: nil
            }
        }
    }

    /// The most bytes in `root` and in `pattern`.
    public static let maxBytes = 255
    /// The longest path a session file may have.
    public static let maxPathBytes = 4096

    /// Nil when `root` is not a clean relative path or `pattern` is not of the form above.
    public init?(root: String, pattern: String) {
        for text in [root, pattern] {
            guard text.utf8.count <= Self.maxBytes, !text.utf8.contains(0),
                text.split(separator: "/", omittingEmptySubsequences: false)
                    .allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." })
            else { return nil }
        }
        var parts: [[Token]] = []
        for part in pattern.split(separator: "/") {
            guard let tokens = Self.tokens(part) else { return nil }
            parts.append(tokens)
        }
        guard parts.last?.contains(.session) == true,
            parts.joined().filter({ $0 == .session }).count == 1
        else { return nil }
        self.root = root
        self.pattern = pattern
        self.parts = parts
    }

    private static func tokens(_ part: Substring) -> [Token]? {
        var tokens: [Token] = []
        var rest = part
        while let open = rest.firstIndex(where: { $0 == "{" || $0 == "}" }) {
            guard rest[open] == "{", let close = rest[open...].firstIndex(of: "}") else {
                return nil
            }
            if open > rest.startIndex { tokens.append(.text(Array(rest[..<open].utf8))) }
            let name = rest[rest.index(after: open)..<close]
            switch name {
            case "session": tokens.append(.session)
            case "folder": tokens.append(.folder)
            case "stamp": tokens.append(.stamp)
            default:
                guard name.hasPrefix("digits:"), name.utf8.count == 8,
                    let count = name.last?.wholeNumberValue, (1...9).contains(count)
                else { return nil }
                tokens.append(.digits(count))
            }
            rest = rest[rest.index(after: close)...]
        }
        if !rest.isEmpty { tokens.append(.text(Array(rest.utf8))) }
        // `{folder}` stands alone, and with one open length at most a part is read from both ends
        // and never tried twice.
        guard tokens.filter({ $0.length == nil }).count <= 1,
            !tokens.contains(.folder) || tokens.count == 1
        else { return nil }
        return tokens
    }

    /// The session id that `path`, relative to the agent's home, names; nil when it is no session
    /// file. The path comes from the guest: `..`, an absolute path, a long path, another number of
    /// parts or another spelling of the id give nil.
    public func sessionId(inPath path: String) -> String? {
        guard path.utf8.count <= Self.maxPathBytes, path.hasPrefix(root + "/") else { return nil }
        let given = path.dropFirst(root.count + 1).split(
            separator: "/", omittingEmptySubsequences: false)
        guard given.count == parts.count else { return nil }
        var id: String?
        for (tokens, text) in zip(parts, given) {
            guard Self.match(tokens, text, session: &id) else { return nil }
        }
        return id
    }

    private static func match(_ tokens: [Token], _ text: Substring, session: inout String?) -> Bool
    {
        if tokens == [.folder] { return !text.isEmpty && text != "." && text != ".." }
        var bytes = Array(text.utf8)[...]
        let open = tokens.firstIndex(of: .stamp) ?? tokens.count
        for token in tokens[..<open] {
            guard let count = token.length, bytes.count >= count,
                take(token, bytes.prefix(count), &session)
            else { return false }
            bytes = bytes.dropFirst(count)
        }
        guard open < tokens.count else { return bytes.isEmpty }
        for token in tokens[(open + 1)...].reversed() {
            guard let count = token.length, bytes.count >= count,
                take(token, bytes.suffix(count), &session)
            else { return false }
            bytes = bytes.dropLast(count)
        }
        return !bytes.isEmpty && bytes.allSatisfy { stampBytes.contains($0) }
    }

    private static let stampBytes = Set("0123456789T:.-".utf8)

    private static func take(
        _ token: Token, _ bytes: ArraySlice<UInt8>, _ session: inout String?
    ) -> Bool {
        switch token {
        case .text(let text): return bytes.elementsEqual(text)
        case .digits: return bytes.allSatisfy { $0 >= 0x30 && $0 <= 0x39 }
        case .session:
            guard let id = String(bytes: bytes, encoding: .utf8), AgentSessionId.isValid(id) else {
                return false
            }
            session = id
            return true
        case .stamp, .folder: return false
        }
    }
}
