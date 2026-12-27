import AviaryKit
import CryptoKit
import Foundation

/// Which place a policy was read from: one of the two, or the server (ADR 0015).
public enum PolicySourceKind: String, Sendable, Equatable, Codable {
    /// `/Library/Application Support/Aviary/policy.yaml`, written by an administrator.
    case system
    /// `<config root>/policy.yaml`, a policy the person sets for themself.
    case person
    /// The document of the server somebody is signed in to (ADR 0015).
    case server
}

/// A valid policy in force.
public struct ActivePolicy: Sendable, Equatable {
    /// The policy.
    public let document: PolicyDocument
    /// Where it was read from.
    public let source: PolicySourceKind
    /// The file's path.
    public let path: String
    /// The SHA-384 of the exact bytes read, 96 lowercase hex characters.
    public let sha384: String
    /// What the person should know: a file that was ignored, and why.
    public let notices: [Diagnostic]

    /// When the server's document was fetched; nil for a file of this Mac.
    public var fetchedAt: EpochMicroseconds? = nil
    /// Every document that took part, strongest first; empty when `document` is the only one.
    public var documents: [PolicyPart] = []

    /// An active policy.
    public init(
        document: PolicyDocument, source: PolicySourceKind, path: String, sha384: String,
        notices: [Diagnostic]
    ) {
        self.document = document
        self.source = source
        self.path = path
        self.sha384 = sha384
        self.notices = notices
    }
}

/// One document of a policy that was merged of several (ADR 0014).
public struct PolicyPart: Sendable, Equatable, Codable {
    public let source: PolicySourceKind
    public let id: String
    public let version: Int
    public let sha384: String
    public let fetchedAt: EpochMicroseconds?

    public init(
        source: PolicySourceKind, id: String, version: Int, sha384: String,
        fetchedAt: EpochMicroseconds? = nil
    ) {
        self.source = source
        self.id = id
        self.version = version
        self.sha384 = sha384
        self.fetchedAt = fetchedAt
    }
}

/// The policy a snapshot of the configuration carries.
public enum PolicyState: Sendable, Equatable {
    /// No policy. `notices` lists a file that was there but ignored.
    case none(notices: [Diagnostic])
    /// A valid policy.
    case active(ActivePolicy)
    /// A policy file that exists and is not valid: it stops every new run.
    case invalid(path: String, diagnostics: [Diagnostic], notices: [Diagnostic])

    /// The server's policy cannot be read, or the policies cannot hold together: it stops every
    /// new run (ADR 0015).
    case refused(path: String, message: String, notices: [Diagnostic])

    /// No policy and nothing to say: the state of a Mac without a policy file.
    public static let absent = PolicyState.none(notices: [])

    /// The policy of a valid file. The checks do not ask here, since an invalid file gives nil
    /// too: they ask `ConfigSnapshot.policyInForce`.
    var document: PolicyDocument? {
        if case .active(let active) = self { return active.document }
        return nil
    }

    /// True when a new run must not start.
    public var stopsRuns: Bool {
        switch self {
        case .invalid, .refused: return true
        case .none, .active: return false
        }
    }

    /// The notices of any state.
    public var notices: [Diagnostic] {
        switch self {
        case .none(let notices): return notices
        case .active(let active): return active.notices
        case .invalid(_, _, let notices): return notices
        case .refused(_, _, let notices): return notices
        }
    }
}

/// Reads the policy from the two places. Both paths are injected; Aviary
/// only reads them, never writes them, and never asks for `sudo`.
///
/// The system file counts only when it and its folder are owned by root, are not writable by
/// group or others, are not links, and have no access list entry that grants write; it is read
/// without following a link, from a descriptor whose owner, mode and identity are checked
/// again. A system file that
/// fails that check is ignored with a notice and the person's file applies; one
/// whose folder or itself cannot be examined stops new runs. When
/// the system file counts, the person's file is ignored with a notice.
public struct PolicySource: Sendable {
    /// The administrator's file, or `nil` when no system place is read (a test).
    public let systemPath: String?
    /// The person's file.
    public let personPath: String
    /// The file system.
    public let fileSystem: any ConfigFileSystem

    /// A source over `fileSystem`.
    public init(
        systemPath: String? = nil, personPath: String,
        fileSystem: any ConfigFileSystem
    ) {
        self.systemPath = systemPath
        self.personPath = personPath
        self.fileSystem = fileSystem
    }

    /// The policy state now.
    public func load() -> PolicyState {
        var notices: [Diagnostic] = []
        var untrusted: (path: String, reason: String)?
        switch systemTrust() {
        case .absent:
            break
        case .untrusted(let path, let reason):
            untrusted = (path, reason)
        case .blocked(let path, let reason):
            return Self.blocked(path, reason)
        case .trusted(let path):
            let system = readSystem(path)
            if system.blocked { return Self.blocked(path, system.problem ?? "it cannot be read") }
            if let problem = system.problem {
                untrusted = (path, problem)
                break
            }
            if fileSystem.linkKind(atPath: personPath) != .missing {
                notices.append(
                    Self.notice(
                        personPath,
                        "this policy file is ignored: the administrator's policy applies",
                        hint: nil))
            }
            return read(path, source: .system, notices: notices, given: system.read)
        }
        if let untrusted {
            notices.append(
                Self.notice(
                    untrusted.path,
                    "this policy file is ignored: \(untrusted.reason), so it is not the "
                        + "administrator's",
                    hint: "an administrator must own the file and its folder (root, no write "
                        + "for group or others, no links, no access list that grants write)"))
        }
        let folder = (personPath as NSString).deletingLastPathComponent
        if let problem = ConfigRoot.firstProblem(
            file: personPath, folders: [folder], fileSystem: fileSystem)
        {
            // A linked root with no policy file holds no policy; the
            // Global file's own diagnostic speaks for the link.
            if problem.kind == .symbolicLink, !problem.isFile,
                fileSystem.linkKind(atPath: personPath) == .missing
            {
                return .none(notices: notices)
            }
            if problem.isFile || problem.kind == .symbolicLink {
                let what =
                    problem.kind == .symbolicLink
                    ? (problem.isFile
                        ? "the file is a symbolic link" : "its folder is a symbolic link")
                    : "it is not a regular file"
                return .invalid(
                    path: personPath,
                    diagnostics: [
                        Self.error(
                            personPath, what + "; Aviary does not follow links to a policy",
                            hint: "replace it with a regular file, or remove it")
                    ], notices: notices)
            }
            return .none(notices: notices)
        }
        if fileSystem.linkKind(atPath: personPath) == .missing { return .none(notices: notices) }
        return read(personPath, source: .person, notices: notices)
    }

    private static func blocked(_ path: String, _ reason: String) -> PolicyState {
        .invalid(
            path: path,
            diagnostics: [
                error(
                    path, "the administrator's policy may be there and cannot be used: \(reason)",
                    hint: "an administrator makes the folder readable (mode 755) and the file "
                        + "readable (mode 644)")
            ], notices: [])
    }

    // MARK: The system file's ownership

    enum Trust: Equatable {
        case absent
        case untrusted(path: String, reason: String)
        /// The folder or the file cannot be examined: nothing starts.
        case blocked(path: String, reason: String)
        case trusted(path: String)
    }

    func systemTrust() -> Trust {
        guard let systemPath, fileSystem.linkKind(atPath: systemPath) != .missing else {
            return .absent
        }
        let folder = (systemPath as NSString).deletingLastPathComponent
        // Only "it is not there" counts as absent: what cannot be examined may be the
        // administrator's, so nothing starts.
        func cannotBeTold(_ reason: String) -> Trust {
            if fileSystem.linkKind(atPath: systemPath) == .missing { return .absent }
            return .blocked(path: systemPath, reason: reason)
        }
        guard let parent = fileSystem.ownership(atPath: folder) else {
            return cannotBeTold("its folder cannot be examined")
        }
        if let reason = Self.problem(parent, expected: .directory) {
            return .untrusted(path: systemPath, reason: "its folder " + reason)
        }
        // An access list may grant write that the mode bits do not show.
        switch fileSystem.accessList(atPath: folder) {
        case .noWriteGrant:
            break
        case .grantsWrite:
            return .untrusted(
                path: systemPath, reason: "its folder has an access list that grants write")
        case .unknown:
            return cannotBeTold("its folder's access list cannot be examined")
        }
        // From here only root changes the folder, so what cannot be examined is the
        // administrator's and is not left aside.
        guard let file = fileSystem.ownership(atPath: systemPath) else {
            if fileSystem.linkKind(atPath: systemPath) == .missing { return .absent }
            return .blocked(path: systemPath, reason: "the file cannot be examined")
        }
        if file.kind != .file, file.kind != .symbolicLink {
            return .blocked(path: systemPath, reason: "the file is not a regular file")
        }
        if let reason = Self.problem(file, expected: .file) {
            return .untrusted(path: systemPath, reason: "the file " + reason)
        }
        switch fileSystem.accessList(atPath: systemPath) {
        case .noWriteGrant:
            break
        case .grantsWrite:
            return .untrusted(
                path: systemPath, reason: "the file has an access list that grants write")
        case .unknown:
            return .blocked(path: systemPath, reason: "the file's access list cannot be examined")
        }
        return .trusted(path: systemPath)
    }

    /// The bytes of the trusted system file, when the opened descriptor is still a regular file
    /// only root may change, and the item the path named when it was checked. Otherwise why not.
    func readSystem(_ path: String) -> (read: ConfigFileRead?, problem: String?, blocked: Bool) {
        // Read once more when the file changed while it was read.
        for _ in 0..<2 {
            let owned = fileSystem.readFileWithOwnership(atPath: path)
            guard case .contents = owned.read else { return (owned.read, nil, false) }
            if let reason = Self.problem(owned.owner, expected: .file) {
                return (nil, "the opened file " + reason, false)
            }
            let checked = fileSystem.ownership(atPath: path)?.identity
            if checked != nil, checked == owned.owner?.identity { return (owned.read, nil, false) }
        }
        return (nil, "the file changed while it was read", true)
    }

    /// Why an item is not root's only, or `nil` when it is.
    static func problem(_ ownership: FileOwnership?, expected: StoreItemKind) -> String? {
        guard let ownership else { return "cannot be examined" }
        if ownership.kind == .symbolicLink { return "is a symbolic link" }
        if ownership.kind != expected {
            return expected == .directory ? "is not a folder" : "is not a regular file"
        }
        if ownership.ownerID != 0 { return "is not owned by root" }
        if ownership.permissions & 0o020 != 0 { return "is writable by its group" }
        if ownership.permissions & 0o002 != 0 { return "is writable by others" }
        return nil
    }

    // MARK: Reading

    /// The state of the policy file at `path`; `given` is a read already made.
    func read(
        _ path: String, source: PolicySourceKind, notices: [Diagnostic],
        given: ConfigFileRead? = nil
    ) -> PolicyState {
        let data: Data
        switch given ?? fileSystem.readFileWithoutFollowingLinks(atPath: path) {
        case .missing:
            return .none(notices: notices)
        case .unreadable(let reason):
            return .invalid(
                path: path,
                diagnostics: [
                    Self.error(
                        path, "the policy file cannot be read: \(reason)",
                        hint: "make the file readable, or remove it")
                ], notices: notices)
        case .contents(let bytes):
            data = bytes
        }
        return Self.parse(data, path: path, source: source, notices: notices)
    }

    /// The state of the exact bytes of a policy.
    static func parse(
        _ data: Data, path: String, source: PolicySourceKind, notices: [Diagnostic] = []
    ) -> PolicyState {
        let document: ConfigDocument
        switch YAMLPass.run(data, fileURL: URL(fileURLWithPath: path)) {
        case .invalid(let diagnostics):
            return .invalid(path: path, diagnostics: diagnostics, notices: notices)
        case .document(let parsed):
            document = parsed
        }
        let schema = SchemaPass.check(document, expectedKind: .policy)
        if !schema.isEmpty {
            return .invalid(path: path, diagnostics: schema, notices: notices)
        }
        let parsed = PolicyDocument.parse(document)
        guard let policy = parsed.document, parsed.diagnostics.isEmpty else {
            return .invalid(path: path, diagnostics: parsed.diagnostics, notices: notices)
        }
        return .active(
            ActivePolicy(
                document: policy, source: source, path: path, sha384: Self.sha384Hex(data),
                notices: notices + parsed.warnings))
    }

    /// The SHA-384 of `data` as 96 lowercase hex characters.
    static func sha384Hex(_ data: Data) -> String {
        SHA384.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func notice(_ path: String, _ problem: String, hint: String?) -> Diagnostic {
        Diagnostic(
            filePath: path, line: 1, column: 1, keyPath: "", problem: problem, hint: hint,
            severity: .warning)
    }

    static func error(_ path: String, _ problem: String, hint: String) -> Diagnostic {
        Diagnostic(filePath: path, line: 1, column: 1, keyPath: "", problem: problem, hint: hint)
    }
}
