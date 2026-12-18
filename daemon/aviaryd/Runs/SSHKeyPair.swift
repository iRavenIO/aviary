import AviaryKit
import Darwin
import Foundation

/// The person's SSH key pair for the SSH gate of a run (desktop SSH plan, D3b): one ed25519
/// pair per user at `<dataRoot>/ssh/id_ed25519` and `.pub`. The public key goes into a run's
/// `configureRun`; the private key never leaves this Mac.
///
/// The folder is mode 0700 and the private key 0600. A symlink, or an entry that is not owned
/// by this user, is refused and never followed.
public struct SSHKeyPair: Sendable {
    /// Makes the pair: gets the private key's path; it must leave `<path>` and `<path>.pub`.
    public typealias Generator = @Sendable (_ privateKeyPath: String) throws(AviaryError) -> Void

    private static let lock = NSLock()

    public let folder: String
    private let generate: Generator
    private let owner: uid_t

    public var privateKeyPath: String { folder + "/id_ed25519" }
    public var publicKeyPath: String { privateKeyPath + ".pub" }

    /// - Parameters:
    ///   - dataRoot: the daemon's data folder; the pair lives in its `ssh` folder.
    ///   - owner: the user that must own the entries; the daemon's own by default.
    ///   - generate: makes the pair; the default runs `/usr/bin/ssh-keygen`.
    public init(
        dataRoot: String, owner: uid_t = getuid(), generate: @escaping Generator = Self.keygen
    ) {
        self.folder = dataRoot + "/ssh"
        self.owner = owner
        self.generate = generate
    }

    /// The public key line, `ssh-ed25519 <key> aviary`. Makes the pair when it is missing.
    public func publicKey() throws(AviaryError) -> String {
        // One check-and-make at a time in this process, whatever copy of the value asks: the
        // coordinator and the XPC side must not both run ssh-keygen (review finding 10).
        Self.lock.lock()
        defer { Self.lock.unlock() }
        try prepareFolder()
        let hasPrivate = try exists(privateKeyPath)
        let hasPublic = try exists(publicKeyPath)
        if !(hasPrivate && hasPublic) {
            // A half pair is made again whole; each entry is checked before it is removed.
            try remove(privateKeyPath)
            try remove(publicKeyPath)
            try generate(privateKeyPath)
        }
        try checkFile(privateKeyPath, mode: 0o600)
        try checkFile(publicKeyPath, mode: nil)
        return try readPublicKey()
    }

    /// The private key's path, after the pair is made when it was missing (desktop SSH plan,
    /// D4). The checks of `publicKey()` apply; the key's bytes are not read out.
    public func privateKeyPathMakingPair() throws(AviaryError) -> String {
        _ = try publicKey()
        return privateKeyPath
    }

    // MARK: Checks

    private func refuse(_ what: String) -> AviaryError {
        AviaryError(.invalidState, message: "The SSH key folder is not safe: \(what).")
    }

    private func status(_ path: String) -> stat? {
        var info = stat()
        return lstat(path, &info) == 0 ? info : nil
    }

    private func prepareFolder() throws(AviaryError) {
        if let info = status(folder) {
            guard info.st_mode & S_IFMT == S_IFDIR else {
                throw refuse("\(folder) is not a folder")
            }
            guard info.st_uid == owner else { throw refuse("\(folder) is owned by another user") }
            if info.st_mode & 0o777 != 0o700 {
                guard chmod(folder, 0o700) == 0 else {
                    throw refuse("\(folder) could not be set to 0700")
                }
            }
            return
        }
        do {
            try FileManager.default.createDirectory(
                atPath: folder, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
        } catch {
            throw AviaryError(.internal, message: "The SSH key folder could not be made.")
        }
        // The folder was made now; check it as an existing one is.
        guard let info = status(folder), info.st_mode & S_IFMT == S_IFDIR,
            info.st_uid == owner
        else {
            throw refuse("\(folder) is not a folder of this user")
        }
        _ = chmod(folder, 0o700)
    }

    private func exists(_ path: String) throws(AviaryError) -> Bool {
        guard let info = status(path) else { return false }
        guard info.st_mode & S_IFMT == S_IFREG else { throw refuse("\(path) is not a plain file") }
        guard info.st_uid == owner else { throw refuse("\(path) is owned by another user") }
        return true
    }

    private func remove(_ path: String) throws(AviaryError) {
        guard try exists(path) else { return }
        unlink(path)
    }

    private func checkFile(_ path: String, mode: mode_t?) throws(AviaryError) {
        guard try exists(path), let info = status(path) else {
            throw refuse("\(path) was not made")
        }
        if let mode, info.st_mode & 0o777 != mode {
            guard chmod(path, mode) == 0 else { throw refuse("\(path) could not be set") }
        }
    }

    private func readPublicKey() throws(AviaryError) -> String {
        let descriptor = open(publicKeyPath, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw refuse("\(publicKeyPath) could not be read") }
        defer { close(descriptor) }
        var bytes = [UInt8](repeating: 0, count: ConfigureRunSSH.maxKeyBytes + 1)
        let count = read(descriptor, &bytes, bytes.count)
        guard count > 0, let text = String(bytes: bytes[0..<count], encoding: .utf8) else {
            throw refuse("\(publicKeyPath) is empty or not text")
        }
        let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard line.hasPrefix(ConfigureRunSSH.keyPrefix),
            line.utf8.count <= ConfigureRunSSH.maxKeyBytes,
            !line.contains("\n"), !line.unicodeScalars.contains(where: { $0.value < 0x20 })
        else {
            throw refuse("\(publicKeyPath) is not one ed25519 key line")
        }
        return line
    }

    // MARK: The real generator

    /// Runs `/usr/bin/ssh-keygen -q -t ed25519 -N "" -C aviary -f <path>`.
    public static let keygen: Generator = { path throws(AviaryError) in
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
        process.arguments = ["-q", "-t", "ed25519", "-N", "", "-C", "aviary", "-f", path]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            throw AviaryError(.internal, message: "ssh-keygen could not be started.")
        }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw AviaryError(.internal, message: "ssh-keygen failed to make the SSH key.")
        }
    }
}
