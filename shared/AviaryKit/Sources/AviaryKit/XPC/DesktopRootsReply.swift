import Foundation

/// The folders of the Desktop run (desktop SSH plan, D8): the answer of `desktopRoots` and
/// `setDesktopRoots`.
public struct DesktopRootsReply: Codable, Sendable, Equatable {
    /// The absolute paths the Desktop run shares (or would share at its next start).
    public var roots: [String]
    /// True when the person's own list (`desktop.json`) is in force; false for the default,
    /// the visible folders of the home folder.
    public var custom: Bool

    public init(roots: [String], custom: Bool) {
        self.roots = roots
        self.custom = custom
    }
}
