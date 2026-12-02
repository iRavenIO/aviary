import Foundation

/// The two folders the preview build uses (plan M6 ruling S5). They are never the real
/// `~/.aviary` or `~/Library/Application Support/Aviary`.
public struct PreviewRoots: Sendable, Equatable {
    /// Why a root was refused.
    public struct Refusal: Error, Equatable, Sendable {
        /// A sentence for the person who set the variable.
        public var message: String
    }

    /// The configuration root (default `~/.aviary-preview`).
    public let configRoot: URL
    /// The data folder (default `~/Library/Application Support/Aviary Preview`).
    public let dataRoot: URL

    /// Builds roots from the given folders and refuses a folder that equals, lies inside, or
    /// contains one of the two real folders of `home`.
    public init(configRoot: URL, dataRoot: URL, home: URL) throws {
        let config = PreviewRoots.normalized(configRoot)
        let data = PreviewRoots.normalized(dataRoot)
        for (name, url) in [("configuration root", config), ("data folder", data)] {
            for real in PreviewRoots.realFolders(home: home) {
                if PreviewRoots.isInside(url, real) || PreviewRoots.isInside(real, url) {
                    throw Refusal(
                        message:
                            "The preview's \(name) \(url.path) is the real folder \(real.path), "
                            + "or lies inside it or around it. The preview never uses it.")
                }
            }
        }
        if PreviewRoots.isInside(config, data)
            || PreviewRoots.isInside(data, config)
        {
            throw Refusal(
                message: "The configuration root and the data folder must not contain each other.")
        }
        self.configRoot = config
        self.dataRoot = data
    }

    /// The roots for this process: `AVIARY_ROOT` and `AVIARY_DATA_ROOT` when set and not empty,
    /// else the preview defaults under `home`.
    public static func resolve(environment: [String: String], home: URL) throws -> PreviewRoots {
        func value(_ key: String) throws -> String? {
            guard let text = environment[key], !text.isEmpty else { return nil }
            guard text.hasPrefix("/") else {
                throw Refusal(message: "\(key) must be a full path that starts with /.")
            }
            return text
        }
        let config =
            try value("AVIARY_ROOT").map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? home.appendingPathComponent(".aviary-preview", isDirectory: true)
        let data =
            try value("AVIARY_DATA_ROOT").map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? home.appendingPathComponent(
                "Library/Application Support/Aviary Preview", isDirectory: true)
        return try PreviewRoots(configRoot: config, dataRoot: data, home: home)
    }

    /// The real folders the preview must never use.
    static func realFolders(home: URL) -> [URL] {
        [
            home.appendingPathComponent(".aviary", isDirectory: true),
            home.appendingPathComponent("Library/Application Support/Aviary", isDirectory: true),
        ].map(normalized)
    }

    /// The path with `.`, `..` and symbolic links resolved as far as the folders exist.
    static func normalized(_ url: URL) -> URL {
        url.standardizedFileURL.resolvingSymlinksInPath().standardizedFileURL
    }

    /// Whether `child` equals `parent` or lies inside it (whole path components). Letter case
    /// and the Unicode form are ignored, because the default volume of a Mac ignores them:
    /// `~/.AVIARY` is the real `~/.aviary` there.
    static func isInside(_ child: URL, _ parent: URL) -> Bool {
        func fold(_ url: URL) -> [String] {
            url.pathComponents.map { $0.precomposedStringWithCanonicalMapping.lowercased() }
        }
        let c = fold(child)
        let p = fold(parent)
        return c.count >= p.count && Array(c.prefix(p.count)) == p
    }
}
