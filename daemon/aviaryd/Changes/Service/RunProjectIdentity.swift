import AviaryKit
import AviaryStorage
import Darwin
import Foundation

/// The identity of the project folder a run was started on (plan M4 ruling H36). The run path
/// writes it to `runs/<id>/project-root.json` when it builds the workspace; apply, Undo and
/// resume check the folder against it, so a change set is only ever written into the folder
/// its run was made from.
public enum RunProjectIdentity {
    public static let fileName = "project-root.json"
    static let maxBytes = 256

    private struct Stored: Codable {
        var v: Int
        var device: String
        var inode: String
    }

    static func file(_ data: DataFolder, _ run: RunID) -> URL {
        data.runFolder(run).appendingPathComponent(fileName, isDirectory: false)
    }

    /// Writes the file once, with mode 0600. The run folder must exist.
    public static func write(_ identity: FolderIdentity, data: DataFolder, run: RunID) throws {
        let stored = Stored(v: 1, device: String(identity.device), inode: String(identity.inode))
        let bytes = try JSONEncoder().encode(stored)
        let path = file(data, run).path
        let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw AviaryError(
                .internal,
                message: "Can't record the project folder of the run: "
                    + String(cString: strerror(errno)))
        }
        defer { close(fd) }
        let written = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        guard written == bytes.count, fsync(fd) == 0 else {
            throw AviaryError(.internal, message: "Can't record the project folder of the run.")
        }
    }

    /// The recorded identity, or nil when the run has no file (a run made before H36). A file
    /// that is there but cannot be understood is an error: nothing may be written on a guess.
    public static func read(data: DataFolder, run: RunID) throws(AviaryError) -> FolderIdentity? {
        let path = file(data, run).path
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 {
            if errno == ENOENT { return nil }
            throw damaged()
        }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_size > 0,
            st.st_size <= off_t(maxBytes)
        else { throw damaged() }
        var buffer = [UInt8](repeating: 0, count: Int(st.st_size))
        let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
        guard count == buffer.count,
            let stored = try? JSONDecoder().decode(Stored.self, from: Data(buffer)),
            stored.v == 1, let device = UInt64(stored.device), let inode = UInt64(stored.inode)
        else { throw damaged() }
        return FolderIdentity(device: device, inode: inode)
    }

    private static func damaged() -> AviaryError {
        AviaryError(
            .invalidState,
            message: "The record of this run's project folder is damaged, so Aviary can't check "
                + "that it writes to the right folder. Nothing was written.")
    }
}
