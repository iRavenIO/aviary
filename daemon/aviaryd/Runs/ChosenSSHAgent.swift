import AviaryCredentials
import AviaryKit
import Darwin
import Foundation
import Synchronization

/// The SSH agent of the runs: the key that the person chose, or else the Mac's own agent.
///
/// Aviary never reads the key file. For one signature it starts an `ssh-agent` of its own, lets
/// `ssh-add` load the file there, asks for the signature and ends the agent. Between two
/// signatures no process of Aviary holds the key.
public struct ChosenSSHAgent: SSHAgentClient {
    /// The choice and its passphrase, read anew for each message.
    public typealias Choice = @Sendable () async throws -> SSHKeyChoice?
    public typealias Passphrase = @Sendable () throws -> Data?

    let mac: any SSHAgentClient
    let choice: Choice
    let passphrase: Passphrase
    let keys: SSHKeyFile

    public init(
        mac: any SSHAgentClient, keys: SSHKeyFile = SSHKeyFile(), choice: @escaping Choice,
        passphrase: @escaping Passphrase
    ) {
        self.mac = mac
        self.keys = keys
        self.choice = choice
        self.passphrase = passphrase
    }

    public var isUsable: Bool { true }

    private static let unread = AviaryError(
        .internal, message: "The chosen SSH key could not be read from Aviary's store.")

    /// The public half of the key that runs use: the chosen one, or the only one of the Mac's agent.
    /// Nil when there is none, or several and the person chose none of them.
    public func onlyKey() async throws(AviaryError) -> Data? {
        let answer = try await exchange([SSHAgentWire.requestIdentities], limit: .seconds(10))
        guard let keys = SSHAgentWire.parseIdentities(answer), keys.count == 1 else { return nil }
        return Data(keys[0].blob)
    }

    public func exchange(_ message: [UInt8], limit: Duration) async throws(AviaryError)
        -> [UInt8]
    {
        let chosen: SSHKeyChoice?
        do { chosen = try await choice() } catch { throw Self.unread }
        guard let chosen else { return try await mac.exchange(message, limit: limit) }
        if SSHAgentWire.isListRequest(message) {
            guard SSHKeyFile.problem(chosen.path) == nil else {
                return SSHAgentWire.identitiesMessage([])
            }
            return SSHAgentWire.identitiesMessage([.init(blob: chosen.publicKey, comment: [])])
        }
        guard let request = SSHAgentWire.parseSignRequest(message),
            request.blob == chosen.publicKey
        else { throw AviaryError(.invalidState, message: "Only the chosen SSH key may sign.") }
        var words = Data()
        defer { words.resetBytes(in: words.startIndex..<words.endIndex) }
        if chosen.hasPassphrase {
            do { words = try passphrase() ?? Data() } catch { throw Self.unread }
        }
        return try await keys.exchange(
            message, path: chosen.path, passphrase: words, expected: chosen.publicKey,
            limit: limit)
    }
}

/// One key file of the person, used through the `ssh-agent` and `ssh-add` of macOS.
public struct SSHKeyFile: Sendable {
    static let needsPassphraseMessage = "This key has a passphrase. Type it."
    /// The agent drops the key by itself after this, should Aviary end in between.
    static let lifetimeSeconds = 30

    public init() {}

    /// The fingerprint as OpenSSH prints it.
    public static func fingerprint(_ blob: [UInt8]) -> String { SSHAgentWire.fingerprint(blob) }

    /// Whether `agent` holds a key.
    public static func hasKey(_ agent: any SSHAgentClient) async -> Bool {
        guard agent.isUsable else { return false }
        return await RunCoordinator.agentListsAKey(agent)
    }

    /// Why the file cannot be used, as one sentence; nil when it can be tried.
    public static func problem(_ path: String, user: uid_t = getuid()) -> String? {
        guard path.hasPrefix("/"), path.utf8.count < Int(PATH_MAX), !path.utf8.contains(0) else {
            return "The path of the SSH key is not valid."
        }
        var info = stat()
        guard stat(path, &info) == 0 else { return "The SSH key file is gone: \(path)" }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == user else {
            return "The SSH key is not a file of yours: \(path)"
        }
        guard info.st_mode & 0o077 == 0 else {
            return "Other users of this Mac can read the SSH key. Run: chmod 600 \(path)"
        }
        return nil
    }

    /// The public half of the key at `path`, after the key was loaded once. `needsPassphrase` is
    /// true when the file asks for one and `passphrase` is empty.
    public func publicKey(
        path: String, passphrase: Data
    ) async throws(AviaryError) -> (blob: [UInt8]?, needsPassphrase: Bool) {
        do throws(AviaryError) {
            let reply = try await exchange(
                [SSHAgentWire.requestIdentities], path: path, passphrase: passphrase,
                expected: nil, limit: .seconds(5))
            guard let first = SSHAgentWire.parseIdentities(reply)?.first,
                let type = SSHAgentWire.keyType(of: first.blob)
            else { throw AviaryError(.invalidState, message: "This is no SSH key for a run.") }
            guard !type.hasPrefix("sk-") else {
                throw AviaryError(
                    .invalidState,
                    message: "This key is on a hardware token. Load it with ssh-add; a run uses "
                        + "the keys of the Mac's agent when none is chosen here.")
            }
            return (first.blob, false)
        } catch {
            guard error.message == Self.needsPassphraseMessage else { throw error }
            return (nil, true)
        }
    }

    /// Loads the key into an agent of its own, sends `message` and ends the agent.
    func exchange(
        _ message: [UInt8], path: String, passphrase: Data, expected: [UInt8]?, limit: Duration
    ) async throws(AviaryError) -> [UInt8] {
        if let problem = Self.problem(path) {
            throw AviaryError(.invalidState, message: problem)
        }
        let folder = try Self.makeFolder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let socket = folder + "/s"
        let agent = Process()
        agent.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-agent")
        agent.arguments = ["-D", "-a", socket]
        agent.environment = [:]
        agent.standardInput = FileHandle.nullDevice
        agent.standardOutput = FileHandle.nullDevice
        agent.standardError = FileHandle.nullDevice
        do { try agent.run() } catch {
            throw AviaryError(.internal, message: "ssh-agent could not be started.")
        }
        defer { agent.terminate() }
        let client = MacSSHAgent(path: socket)
        for _ in 0..<200 where !client.isUsable && agent.isRunning {
            try? await Task.sleep(for: .milliseconds(10))
        }
        try await Self.load(path, passphrase: passphrase, folder: folder, socket: socket)
        if let expected {
            let reply = try await client.exchange([SSHAgentWire.requestIdentities], limit: limit)
            guard
                SSHAgentWire.parseIdentities(reply)?.contains(where: { $0.blob == expected })
                    == true
            else {
                throw AviaryError(
                    .invalidState,
                    message: "The SSH key file holds another key now. Choose it again in "
                        + "Settings, Keys.")
            }
        }
        return try await client.exchange(message, limit: limit)
    }

    private static func makeFolder() throws(AviaryError) -> String {
        var template = Array((NSTemporaryDirectory() + "av-ssh.XXXXXX").utf8CString)
        guard mkdtemp(&template) != nil else {
            throw AviaryError(.internal, message: "The folder of the SSH agent was not made.")
        }
        return String(decoding: template.dropLast().map(UInt8.init(bitPattern:)), as: UTF8.self)
    }

    /// Runs `ssh-add`. The passphrase goes through its standard input to a helper that hands on
    /// one line, so it stands in no file, no argument and no environment.
    private static func load(
        _ path: String, passphrase: Data, folder: String, socket: String
    ) async throws(AviaryError) {
        let helper = folder + "/ask"
        guard
            FileManager.default.createFile(
                atPath: helper, contents: Data("#!/bin/sh\nexec /usr/bin/head -n 1\n".utf8),
                attributes: [.posixPermissions: 0o700])
        else { throw AviaryError(.internal, message: "The helper of ssh-add was not made.") }
        let add = Process()
        let input = Pipe()
        let errors = Pipe()
        add.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-add")
        add.arguments = ["-q", "-t", "\(lifetimeSeconds)", path]
        add.environment = [
            "SSH_AUTH_SOCK": socket, "SSH_ASKPASS": helper, "SSH_ASKPASS_REQUIRE": "force",
            "LC_ALL": "C",
        ]
        add.standardInput = input
        add.standardOutput = FileHandle.nullDevice
        add.standardError = errors
        let (ended, end) = AsyncStream.makeStream(of: Int32.self)
        // `waitUntilExit` can miss the end of a program on a thread without a run loop.
        add.terminationHandler = {
            end.yield($0.terminationStatus)
            end.finish()
        }
        do { try add.run() } catch {
            throw AviaryError(.internal, message: "ssh-add could not be started.")
        }
        // A program that ended already must not end the daemon with a signal.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        if !passphrase.isEmpty {
            try? input.fileHandleForWriting.write(contentsOf: passphrase + Data("\n".utf8))
        }
        try? input.fileHandleForWriting.close()
        let guardTask = Task {
            try await Task.sleep(for: .seconds(10))
            add.terminate()
        }
        defer { guardTask.cancel() }
        var status: Int32 = -1
        for await value in ended { status = value }
        guard status != 0 else { return }
        // Two short lines at most, so they wait in the pipe.
        let text = (try? errors.fileHandleForReading.read(upToCount: 4096)) ?? Data()
        let said = String(decoding: text, as: UTF8.self)
        if said.contains("Error loading") {
            throw AviaryError(.invalidState, message: "This file is no SSH key: \(path)")
        }
        throw AviaryError(
            .invalidState,
            message: passphrase.isEmpty
                ? needsPassphraseMessage : "The passphrase of the SSH key is wrong.")
    }
}
