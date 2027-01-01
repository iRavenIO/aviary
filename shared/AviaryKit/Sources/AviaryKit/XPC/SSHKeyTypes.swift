import Foundation

/// What a call of `sshKey` asks for. Protocol 68.
public enum SSHKeyAction: String, Codable, Sendable {
    case state
    /// Keeps the key file at `path` as the key of the runs, after it was loaded once.
    case choose
    case remove
}

/// `sshKey(SSHKeyRequest, passphrase) -> SSHKeyState`. Protocol 68.
public struct SSHKeyRequest: Codable, Sendable, Equatable {
    public var action: SSHKeyAction
    /// Only for `choose`.
    public var path: String?
    /// Only for `state`: the folder whose Git remotes are looked at.
    public var project: String?

    public init(_ action: SSHKeyAction, path: String? = nil, project: String? = nil) {
        self.action = action
        self.path = path
        self.project = project
    }
}

/// The SSH key that runs may use. The key and its passphrase are in no field.
public struct SSHKeyState: Codable, Sendable, Equatable {
    /// The chosen file; nil when none is chosen.
    public var path: String?
    public var fingerprint: String?
    public var hasPassphrase: Bool
    /// Why the chosen file cannot be used now.
    public var problem: String?
    /// The answer to `choose` for a file with a passphrase when none was given. Nothing was kept.
    public var needsPassphrase: Bool
    /// The Mac's own SSH agent holds a key. It is used when no file is chosen.
    public var macHasKey: Bool
    /// The project of the request has a remote over SSH.
    public var projectUsesSSH: Bool

    /// A run can sign in to a server over SSH.
    public var isReady: Bool { path == nil ? macHasKey : problem == nil }

    public init(
        path: String? = nil, fingerprint: String? = nil, hasPassphrase: Bool = false,
        problem: String? = nil, needsPassphrase: Bool = false, macHasKey: Bool = false,
        projectUsesSSH: Bool = false
    ) {
        self.path = path
        self.fingerprint = fingerprint
        self.hasPassphrase = hasPassphrase
        self.problem = problem
        self.needsPassphrase = needsPassphrase
        self.macHasKey = macHasKey
        self.projectUsesSSH = projectUsesSSH
    }
}
