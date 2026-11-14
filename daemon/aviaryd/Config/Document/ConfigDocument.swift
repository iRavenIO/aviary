import AviaryKit
import Foundation

/// A parsed configuration file: where it came from, its tree and the hash of its bytes.
///
/// The hash is what a save carries as "the version I edited from" (spec 13.7), so it is taken
/// from the raw bytes, never from the tree.
public struct ConfigDocument: Sendable, Equatable {
    /// The largest file the YAML pass accepts: 1 MiB (spec 13.7).
    public static let maximumFileBytes = 1_048_576

    /// The file the text was read from.
    public let fileURL: URL
    /// The root node. Its marks name `fileURL.path`.
    public let root: ConfigNode
    /// SHA-256 of the raw file bytes, 64 lowercase hex characters.
    public let textHash: String

    /// A document with a known hash (for example one stored beside a saved version).
    public init(fileURL: URL, root: ConfigNode, textHash: String) {
        precondition(
            ContentHash.isSHA256Hex(textHash), "textHash must be 64 lowercase hex characters")
        self.fileURL = fileURL
        self.root = root
        self.textHash = textHash
    }

    /// A document whose hash is computed from `rawText`, the exact bytes of the file.
    public init(fileURL: URL, root: ConfigNode, rawText: Data) {
        self.init(fileURL: fileURL, root: root, textHash: ContentHash.sha256Hex(rawText))
    }

    /// The node at `path` with the mark of its key, or `nil` when it is not there.
    public func locate(_ path: KeyPath) -> ConfigNode.Located? { root.locate(path) }

    /// The node at `path`, or `nil` when it is not there.
    public func node(at path: KeyPath) -> ConfigNode? { root.node(at: path) }
}
