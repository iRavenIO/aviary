import Foundation

/// Another installed copy of Aviary. Every copy that uses the same configuration root shares
/// one launchd label and one Mach service, so a second copy can stop this copy's background
/// service when it quits or starts. The app names such a copy when its service is unreachable.
public enum OtherCopies {
    /// The places a person installs Aviary: `/Applications` and `~/Applications`.
    public static func candidates(home: URL) -> [URL] {
        [
            URL(fileURLWithPath: "/Applications/Aviary.app", isDirectory: true),
            home.appendingPathComponent("Applications/Aviary.app", isDirectory: true),
        ]
    }

    /// The copies among `candidates` that are not this bundle and carry this bundle id.
    /// `bundleIdentifier` reads a copy's id (nil when the copy is absent or unreadable).
    public static func find(
        thisBundle: URL, bundleId: String, candidates: [URL],
        bundleIdentifier: (URL) -> String?
    ) -> [URL] {
        let mine = thisBundle.standardizedFileURL.resolvingSymlinksInPath().path
        return candidates.filter { url in
            let path = url.standardizedFileURL.resolvingSymlinksInPath().path
            return path != mine && !bundleId.isEmpty && bundleIdentifier(url) == bundleId
        }
    }

    /// The sentence the app adds to the unreachable message, or nil when there is no other copy.
    public static func sentence(thisBundle: URL, others: [URL]) -> String? {
        guard let other = others.first else { return nil }
        return "Another copy of Aviary is installed at \(other.path); it can stop this copy's "
            + "background service. Quit it, remove it, then open Aviary from "
            + "\(thisBundle.deletingLastPathComponent().path)."
    }

    /// The bundle id in a copy's Info.plist, read fresh each time (`Bundle` caches, and a
    /// removed copy must stop being named).
    static func identifier(of app: URL) -> String? {
        let plist = app.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plist),
            let dict = try? PropertyListSerialization.propertyList(from: data, format: nil)
                as? [String: Any]
        else { return nil }
        return dict["CFBundleIdentifier"] as? String
    }
}
