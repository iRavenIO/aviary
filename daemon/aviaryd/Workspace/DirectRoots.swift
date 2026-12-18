import AviaryKit
import Darwin
import Foundation

/// The check of the Mac folders of a Direct mount run of several roots (desktop SSH plan,
/// D5a, section 9.1). The single-root Direct run opens its one project root itself and is not
/// affected.
public enum DirectRoots {
    /// At most this many roots in one run.
    public static let maxRoots = ConfigureRun.maxDirectRoots

    /// Opens every root through `ShareRoot` and returns them in order, or refuses the whole
    /// request with one `shareRefused` message that names the first bad root. Nothing stays
    /// open on a refusal.
    ///
    /// Each path must be absolute and already normalised (no `.`, `..`, empty part or trailing
    /// `/`), below `base`, and equal to its real path, so it is no link and none of its parents
    /// is one. It must be a folder `ShareRoot.open` accepts, owned by the person (`uid`), and
    /// not inside `~/Library`, `~/bin` or a dot-folder of the home folder. No root may be, or
    /// lie inside, another.
    ///
    /// - Parameters:
    ///   - base: the folder every root lies strictly below. A parameter so that tests can run
    ///     under a temporary folder.
    ///   - uid: the owner every root must have; the daemon's own user by default.
    public static func open(
        paths: [String], forbidden: ForbiddenFolders,
        base: String = ConfigureRun.directRootsBase, uid: uid_t = getuid()
    ) throws(AviaryError) -> [ShareRoot] {
        guard !paths.isEmpty else {
            throw AviaryError(
                .shareRefused, message: "A Direct mount of several folders needs at least one.")
        }
        guard paths.count <= maxRoots else {
            throw AviaryError(
                .shareRefused,
                message: "A run may share at most \(maxRoots) folders, not \(paths.count).")
        }
        var opened: [ShareRoot] = []
        func refuse(_ path: String, _ why: String) -> AviaryError {
            for root in opened { root.close() }
            return AviaryError(.shareRefused, message: "\(path) \(why), so no folder was shared.")
        }
        for path in paths {
            guard path.hasPrefix("/"), isNormalised(path) else {
                throw refuse(path, "is not an absolute, normalised path")
            }
            let prefix = base.hasSuffix("/") ? base : base + "/"
            guard path.hasPrefix(prefix), path.utf8.count > prefix.utf8.count else {
                throw refuse(path, "is not below \(prefix)")
            }
            guard let real = ShareRoot.realPath(path), real == path else {
                throw refuse(path, "is not a real path (it is, or lies behind, a link)")
            }
            let root: ShareRoot
            do {
                root = try ShareRoot.open(path: path, forbidden: forbidden)
            } catch let error as AviaryError {
                throw refuse(path, "is refused: \(error.message)")
            } catch {
                throw refuse(path, "can't be opened: \(error)")
            }
            opened.append(root)
            var info = stat()
            guard fstat(root.descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else {
                throw refuse(path, "is not a folder")
            }
            guard info.st_uid == uid else {
                throw refuse(path, "is not owned by you")
            }
            if let folder = root.sensitiveHomeFolder {
                throw refuse(
                    path,
                    "is in \(folder), which holds keys, settings and programs that run with no command"
                )
            }
            if let other = opened.dropLast().first(where: {
                ConfigureRun.overlaps($0.url.path, root.url.path)
            }) {
                throw refuse(path, "overlaps \(other.url.path)")
            }
        }
        return opened
    }

    /// True for a path with no empty part, `.` or `..`, and no trailing `/` (except the root).
    static func isNormalised(_ path: String) -> Bool {
        guard path != "/" else { return true }
        return path.utf8.split(separator: 0x2F, omittingEmptySubsequences: false).dropFirst()
            .allSatisfy {
                !$0.isEmpty && !$0.elementsEqual([0x2E]) && !$0.elementsEqual([0x2E, 0x2E])
            }
    }
}
