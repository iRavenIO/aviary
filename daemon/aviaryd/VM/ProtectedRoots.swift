import AviaryKit
import Darwin
import Foundation
import Synchronization

/// The project roots of Direct mount runs (spec 9.12), which no delete of Aviary may reach.
///
/// `DiskOps.deleteFolder` asks this list before it deletes anything: a folder that is a
/// registered root, lies inside one, or contains one is refused. Paths are compared after
/// `realpath`, by whole components, so a link or a `..` does not hide a root.
public final class ProtectedRoots: Sendable {
    /// The list of the daemon.
    public static let shared = ProtectedRoots()

    private let roots = Mutex<[String: Int]>([:])

    public init() {}

    /// Adds `path`. Each `protect` needs one `release`; a root protected twice stays until the
    /// second release.
    public func protect(_ path: String) {
        let key = Self.resolved(path)
        roots.withLock { $0[key, default: 0] += 1 }
    }

    /// Takes away one `protect` of `path`.
    public func release(_ path: String) {
        let key = Self.resolved(path)
        roots.withLock {
            guard let count = $0[key] else { return }
            $0[key] = count > 1 ? count - 1 : nil
        }
    }

    /// The protected roots, resolved.
    public var current: [String] { roots.withLock { Array($0.keys).sorted() } }

    /// Throws `shareRefused` when deleting `folder` would delete a protected root or a part of
    /// one.
    public func refuseDelete(_ folder: URL) throws(AviaryError) {
        let target = Self.resolved(folder.path)
        for root in current where Self.overlaps(target, root) {
            throw AviaryError(
                .shareRefused,
                message: "Aviary refused to delete \(folder.path): it is or holds the project "
                    + "\(root) of a Direct mount run.")
        }
    }

    /// True when `a` and `b` are equal or one lies below the other, by whole components.
    static func overlaps(_ a: String, _ b: String) -> Bool {
        let x = a.split(separator: "/")
        let y = b.split(separator: "/")
        let n = min(x.count, y.count)
        return Array(x.prefix(n)) == Array(y.prefix(n))
    }

    /// `realpath` of `path`, or of its nearest existing parent with the rest appended, so a
    /// folder that is gone still compares by its real place.
    static func resolved(_ path: String) -> String {
        var rest: [String] = []
        var current = (path as NSString).standardizingPath
        while true {
            if let raw = realpath(current, nil) {
                defer { free(raw) }
                let base = String(cString: raw)
                return rest.isEmpty
                    ? base
                    : (base == "/" ? "" : base) + "/" + rest.reversed().joined(separator: "/")
            }
            let parent = (current as NSString).deletingLastPathComponent
            if parent == current || parent.isEmpty { return path }
            rest.append((current as NSString).lastPathComponent)
            current = parent
        }
    }
}
