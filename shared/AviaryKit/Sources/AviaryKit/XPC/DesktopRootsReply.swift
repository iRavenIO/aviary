import Foundation

/// A folder the Desktop run leaves out, and why (review of group D, finding 3).
public struct DesktopSkippedFolder: Codable, Sendable, Equatable {
    public var path: String
    public var reason: String

    public init(path: String, reason: String) {
        self.path = path
        self.reason = reason
    }
}

/// The folders of the Desktop run (desktop SSH plan, D8): the answer of `desktopRoots` and
/// `setDesktopRoots`.
public struct DesktopRootsReply: Codable, Sendable, Equatable {
    /// The absolute paths the Desktop run shares (or would share at its next start).
    public var roots: [String]
    /// True when the person's own list (`desktop.json`) is in force; false for the default,
    /// the visible folders of the home folder.
    public var custom: Bool
    /// The folders left out, with the reason for each. From the running Desktop run when
    /// `running`; else from a cheap check (a folder, not held by another run), not a full walk.
    public var skipped: [DesktopSkippedFolder]
    /// True when `roots` and `skipped` are those the running Desktop run opened.
    public var running: Bool
    /// The folders Claude Desktop can always change (desktop SSH plan, 9.4), from `desktop.json`.
    public var writable: [String]

    public init(
        roots: [String], custom: Bool, skipped: [DesktopSkippedFolder] = [], running: Bool = false,
        writable: [String] = []
    ) {
        self.roots = roots
        self.custom = custom
        self.skipped = skipped
        self.running = running
        self.writable = writable
    }

    private enum CodingKeys: String, CodingKey { case roots, custom, skipped, running, writable }

    /// `skipped`, `running` and `writable` may be missing (an older daemon): the protocol stays 45.
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        roots = try values.decode([String].self, forKey: .roots)
        custom = try values.decode(Bool.self, forKey: .custom)
        skipped = try values.decodeIfPresent([DesktopSkippedFolder].self, forKey: .skipped) ?? []
        running = try values.decodeIfPresent(Bool.self, forKey: .running) ?? false
        writable = try values.decodeIfPresent([String].self, forKey: .writable) ?? []
    }
}
