import Foundation

/// Turns the bytes of a configuration file into a `ConfigDocument`: pass 1 of spec 13.7.
///
/// The YAML implementation (plan task 26) conforms to this. A conforming parser reads UTF-8
/// YAML 1.2 core schema, and every node it makes carries the mark of the value in the file,
/// every mapping key the mark of the key. It refuses, each with a diagnostic at the offending
/// position: a file over `ConfigDocument.maximumFileBytes`, text that is not UTF-8, duplicate
/// keys, custom tags, anchors and aliases.
public protocol DocumentParser: Sendable {
    /// Parses `data`, the exact bytes of the file at `fileURL`, into a document whose marks name
    /// `fileURL.path`. Throws `AviaryError.configInvalid` carrying the diagnostics of every
    /// problem found; never returns a partly parsed tree.
    func parse(_ data: Data, fileURL: URL) throws -> ConfigDocument
}
