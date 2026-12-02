import AviaryKit
import Darwin

/// A system call of SafeFS that writes. A `FaultPoint` sees each one before it runs.
public enum SafeFSCall: String, Sendable, CaseIterable {
    case mkdir
    case createTemporary
    case clone
    /// The open by name of a file just cloned (review A-10).
    case reopen
    case write
    case fchmod
    case removexattr
    case setxattr
    case fsync
    case rename
    case unlink
    case rmdir
}

/// A hook called before each system call that writes (plan section 4: tests make a chosen call
/// fail). It returns `nil` to let the call run, or an errno that the call then fails with.
public struct FaultPoint: Sendable {
    public typealias Hook = @Sendable (_ call: SafeFSCall, _ path: String) -> Int32?

    let hook: Hook?

    public static let none = FaultPoint(nil)

    public init(_ hook: Hook?) {
        self.hook = hook
    }

    func before(_ call: SafeFSCall, _ path: String) throws {
        if let code = hook?(call, path) {
            throw SafeFSError.system(call: call.rawValue, path: path, errno: code)
        }
    }
}

/// Why a SafeFS operation refused or failed. Paths are relative to the project root.
public enum SafeFSError: Error, Equatable, Sendable {
    /// The root could not be opened, or is not a folder.
    case rootUnavailable(path: String, errno: Int32)
    /// The root's device and inode differ from the project's record (AI-17).
    case rootReplaced
    /// The root, or a folder reached from it, is a forbidden folder (A8).
    case forbidden(part: String)
    /// The path breaks a rule of `RelativePath` (AI-5).
    case invalidPath(reason: String)
    /// A part of the path is a symlink (AI-4).
    case symlink(part: String)
    /// A part of the path that must be a folder is something else.
    case notAFolder(part: String)
    /// A part of the path is on another volume than the root (mount point).
    case crossesMount(part: String)
    /// A folder on the path does not exist.
    case missing(part: String)
    /// The entry is not a regular file (A8, AI-14).
    case notRegular(path: String)
    /// A different name in the folder is equal after case folding and normalisation (AI-6).
    case collision(path: String, existing: String)
    /// The name already exists where a new one was expected.
    case exists(path: String)
    /// The folder to remove is not empty.
    case notEmpty(path: String)
    /// The copy does not hold the same bytes as its source.
    case hashMismatch(path: String)
    /// The file changed after it was checked: its hash, type or links differ from what was
    /// expected, or it went away. Aviary did not change what is under the name (review A-3).
    case changed(path: String)
    /// A failed delete or replace could not put the person's file back under its name: it is
    /// in the same folder under the temporary name `aside` (review A2-1). `cause` is the
    /// first error, as text.
    case strandedAside(path: String, aside: String, cause: String)
    /// A part of the path is `.git` in some letter case (H7, review A-4). Aviary never writes
    /// into a repository's own folder.
    case gitFolder(path: String)
    /// The regular file has more than one hard link (review A-11).
    case hardLinked(path: String)
    /// The file has no read bit for this user, so it can't be opened (review A-11).
    case unreadable(path: String)
    /// A system call failed.
    case system(call: String, path: String, errno: Int32)

    /// The error in the daemon's API terms: disk full is `capacity` (ADR 0007, H22), a race or
    /// a collision is `conflict`, the rest is `internal`.
    public var aviaryError: AviaryError {
        switch self {
        case .system(_, _, let code) where code == ENOSPC || code == EDQUOT:
            return AviaryError(.capacity, message: description)
        case .rootReplaced, .collision, .exists, .symlink, .notAFolder, .notRegular, .missing,
            .notEmpty, .hashMismatch, .changed, .hardLinked, .unreadable, .strandedAside:
            return AviaryError(.conflict, message: description)
        case .gitFolder:
            return AviaryError(.invalidState, message: description)
        default:
            return AviaryError(.internal, message: description)
        }
    }

    /// The text of any error, for the cause of `strandedAside`.
    static func text(_ error: Error) -> String {
        (error as? SafeFSError)?.description ?? "\(error)"
    }

    public var description: String {
        switch self {
        case .rootUnavailable(let path, let code):
            return "Can't open the project folder \(path): \(String(cString: strerror(code)))."
        case .rootReplaced:
            return "The project folder was moved or replaced since the run started."
        case .forbidden(let part):
            return "\(part) is a folder Aviary never writes into."
        case .invalidPath(let reason):
            return "Refused path: \(reason)."
        case .symlink(let part):
            return "\(part) is a symbolic link."
        case .notAFolder(let part):
            return "\(part) is not a folder."
        case .crossesMount(let part):
            return "\(part) is on another volume."
        case .missing(let part):
            return "\(part) does not exist."
        case .notRegular(let path):
            return "\(path) is not a regular file."
        case .collision(let path, let existing):
            return "\(path) has the same name as \(existing) on this volume."
        case .exists(let path):
            return "\(path) already exists."
        case .notEmpty(let path):
            return "\(path) is not empty."
        case .hashMismatch(let path):
            return "The copy of \(path) does not match the original."
        case .changed(let path):
            return "\(path) changed after Aviary checked it, so Aviary did not change it."
        case .strandedAside(let path, let aside, let cause):
            let folder = path.split(separator: "/").dropLast().joined(separator: "/")
            let place = folder.isEmpty ? aside : folder + "/" + aside
            return "Aviary could not put \(path) back under its name. Your file is at \(place) "
                + "in the project folder; rename it to restore it. Cause: \(cause)"
        case .gitFolder(let path):
            return "\(path) is inside a .git folder, which Aviary never changes."
        case .hardLinked(let path):
            return "\(path) has more than one hard link."
        case .unreadable(let path):
            return "\(path) can't be read: it has no read permission."
        case .system(let call, let path, let code):
            return "\(call) failed on \(path): \(String(cString: strerror(code)))."
        }
    }
}
