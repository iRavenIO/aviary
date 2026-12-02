/// A path inside the project root, from an untrusted source (H7, H20, AI-5). It is checked
/// once, here: not empty, not absolute, no `.` or `..` part, no empty part, no NUL, at most 255
/// bytes per part and 4096 bytes in total.
public struct RelativePath: Hashable, Sendable, CustomStringConvertible {
    public static let maxPartBytes = 255
    public static let maxBytes = 4096

    /// The parts, root first. Never empty.
    public let parts: [String]

    public init(_ text: String) throws {
        let bytes = Array(text.utf8)
        guard !bytes.isEmpty else { throw SafeFSError.invalidPath(reason: "empty") }
        guard bytes.count <= Self.maxBytes else {
            throw SafeFSError.invalidPath(reason: "longer than \(Self.maxBytes) bytes")
        }
        guard !bytes.contains(0) else { throw SafeFSError.invalidPath(reason: "contains NUL") }
        guard bytes.first != UInt8(ascii: "/") else {
            throw SafeFSError.invalidPath(reason: "absolute")
        }
        let split = bytes.split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: false)
        var parts: [String] = []
        for raw in split {
            guard !raw.isEmpty else { throw SafeFSError.invalidPath(reason: "empty part") }
            guard raw.count <= Self.maxPartBytes else {
                throw SafeFSError.invalidPath(reason: "a part is longer than 255 bytes")
            }
            guard raw.elementsEqual(".".utf8) == false, raw.elementsEqual("..".utf8) == false
            else {
                throw SafeFSError.invalidPath(reason: "contains . or ..")
            }
            // The bytes came from a String, so they are valid UTF-8.
            parts.append(String(decoding: raw, as: UTF8.self))
        }
        self.parts = parts
    }

    /// The last part.
    public var name: String { parts[parts.count - 1] }

    /// The folder parts above the last one.
    public var folderParts: ArraySlice<String> { parts.dropLast() }

    public var description: String { parts.joined(separator: "/") }

    /// The first `count` parts joined, for error messages.
    func prefix(_ count: Int) -> String {
        parts.prefix(count).joined(separator: "/")
    }
}
