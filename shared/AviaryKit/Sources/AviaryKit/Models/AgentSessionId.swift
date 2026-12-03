import Foundation

/// The id of an agent's own session (ruling E81). The name comes from a file the agent wrote
/// inside the VM, so it is untrusted: only a canonical lowercase UUID is accepted, and it goes
/// into an argument list only through the `{session}` placeholder of the agent's definition.
public enum AgentSessionId {
    /// A canonical UUID is 36 characters.
    public static let length = 36

    /// True for `^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$` and nothing else. Checked by
    /// bytes, so no other character, no `/`, no `..` and no extra length passes.
    public static func isValid(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        guard bytes.count == length else { return false }
        for (index, byte) in bytes.enumerated() {
            if [8, 13, 18, 23].contains(index) {
                if byte != UInt8(ascii: "-") { return false }
            } else if !((byte >= 0x30 && byte <= 0x39) || (byte >= 0x61 && byte <= 0x66)) {
                return false
            }
        }
        return true
    }

    /// `argv` with `{session}` replaced by `sessionId`, or nil when the id is not valid. Each
    /// element stays one argument, whatever it holds.
    public static func substitute(
        _ arguments: [String], placeholder: String = "{session}", sessionId: String
    ) -> [String]? {
        guard isValid(sessionId) else { return nil }
        return arguments.map { $0.replacingOccurrences(of: placeholder, with: sessionId) }
    }
}
