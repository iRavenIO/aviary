import AviaryKit
import Foundation

// Which server is in force (ADR 0015): the one of `managed.yaml`, else the person's own, else the
// default. The address and the client id come from the same one of the three.

public enum ServerDefaults {
    /// The server of a person who set none. No other place in the programs holds it.
    public static let address = "https://aviary.iraven.io"
    /// The client of the app at that server. It is public, no secret.
    public static let clientId = "cli_aviary_app"
}

public enum ServerSource: String, Sendable, Equatable {
    case managed
    case person
    case standard = "default"
}

public struct ServerSetting: Sendable, Equatable {
    /// The server in force; nil when it cannot be told.
    public var address: String?
    public var clientId: String?
    public var source: ServerSource
    /// The administrator asks for a sign-in before anything starts.
    public var signInRequired: Bool
    /// Why the administrator's file, which counts, cannot be read.
    public var problem: String?
    /// The administrator's file that was ignored, and why.
    public var notices: [Diagnostic]

    public init(
        address: String? = ServerDefaults.address, clientId: String? = nil,
        source: ServerSource = .standard, signInRequired: Bool = false, problem: String? = nil,
        notices: [Diagnostic] = []
    ) {
        self.address = address
        self.clientId =
            clientId ?? (address == ServerDefaults.address ? ServerDefaults.clientId : nil)
        self.source = source
        self.signInRequired = signInRequired
        self.problem = problem
        self.notices = notices
    }
}

/// Why nothing new starts, apart from the policy itself.
public struct StartRefusal: Sendable, Equatable {
    public let path: String
    public let message: String
    public let hint: String
}

/// Reads `managed.yaml` and the Global file. The path is injected; only the daemon and the
/// command of this Mac name the real one, and nothing of the person's moves it.
public struct ServerSettingSource: Sendable {
    /// `/Library/Application Support/Aviary/managed.yaml`, written by an administrator.
    public static let managedPath = "/Library/Application Support/Aviary/managed.yaml"

    public let managedPath: String?
    public let fileSystem: any ConfigFileSystem

    public init(managedPath: String?, fileSystem: any ConfigFileSystem) {
        self.managedPath = managedPath
        self.fileSystem = fileSystem
    }

    private enum Managed {
        case absent
        case ignored(Diagnostic)
        case invalid(String)
        case set(address: String, clientId: String?, signInRequired: Bool)
    }

    /// `global` is the Global file as loaded.
    public func setting(global: LoadedFile) -> ServerSetting {
        var notices: [Diagnostic] = []
        switch managed() {
        case .absent: break
        case .ignored(let notice): notices = [notice]
        case .invalid(let problem):
            return ServerSetting(
                address: nil, source: .managed, signInRequired: true, problem: problem)
        case .set(let address, let clientId, let required):
            return ServerSetting(
                address: address, clientId: clientId, source: .managed, signInRequired: required)
        }
        if global.isInvalid {
            return ServerSetting(address: nil, notices: notices)
        }
        func text(_ key: String) -> String? {
            global.document?.node(at: KeyPath(keys: "server", key))?.string
        }
        let address = text("address")
        let clientId = text("clientId")
        guard address != nil || clientId != nil else { return ServerSetting(notices: notices) }
        return ServerSetting(
            address: address.map { ServerPolicyJudge.address($0) } ?? ServerDefaults.address,
            clientId: clientId, source: .person, notices: notices)
    }

    private func managed() -> Managed {
        guard let managedPath else { return .absent }
        // The same checks of owner, mode, links and access lists as for the system policy.
        let source = PolicySource(
            systemPath: managedPath, personPath: managedPath, fileSystem: fileSystem)
        func ignored(_ reason: String) -> Managed {
            .ignored(
                PolicySource.notice(
                    managedPath,
                    "this file is ignored: \(reason), so it is not the administrator's",
                    hint: "an administrator must own the file and its folder (root, no write "
                        + "for group or others, no links, no access list that grants write)"))
        }
        switch source.systemTrust() {
        case .absent: return .absent
        case .untrusted(_, let reason): return ignored(reason)
        case .blocked(_, let reason): return .invalid(reason)
        case .trusted: break
        }
        let read = source.readSystem(managedPath)
        if let problem = read.problem { return read.blocked ? .invalid(problem) : ignored(problem) }
        switch read.read ?? .missing {
        case .missing: return .absent
        case .unreadable(let reason): return .invalid("it cannot be read: \(reason)")
        case .contents(let data): return parse(data, path: managedPath)
        }
    }

    private func parse(_ data: Data, path: String) -> Managed {
        guard
            case .document(let document) = YAMLPass.run(data, fileURL: URL(fileURLWithPath: path))
        else { return .invalid("it is not valid YAML") }
        func keys(_ node: ConfigNode?, _ known: Set<String>) -> Bool {
            guard let entries = node?.entries else { return false }
            return entries.allSatisfy { known.contains($0.key) }
        }
        let root = document.root
        guard keys(root, ["schema", "kind", "server"]) else {
            return .invalid("it holds schema, kind and server, and nothing else")
        }
        guard root["schema"]?.int == 1, root["kind"]?.string == "Managed" else {
            return .invalid("it must say schema: 1 and kind: Managed")
        }
        let server = root["server"]
        guard keys(server, ["address", "clientId", "signInRequired"]) else {
            return .invalid("server holds address, clientId and signInRequired, and nothing else")
        }
        guard let text = server?["address"]?.string,
            let address = ServerPolicyJudge.address(text)
        else { return .invalid("server.address must be an https address of a server") }
        var clientId: String?
        if let node = server?["clientId"] {
            guard let value = node.string, Self.isClientId(value) else {
                return .invalid("server.clientId must be 1 to 128 letters, digits, _ or -")
            }
            clientId = value
        }
        var required = false
        if let node = server?["signInRequired"] {
            guard let value = node.bool else {
                return .invalid("server.signInRequired must be true or false")
            }
            required = value
        }
        return .set(address: address, clientId: clientId, signInRequired: required)
    }

    static func isClientId(_ text: String) -> Bool {
        (1...128).contains(text.utf8.count)
            && text.utf8.allSatisfy {
                ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x61 && $0 <= 0x7A)
                    || ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x5F || $0 == 0x2D
            }
    }

    /// Why nothing new starts under `setting` with `signedIn` as the address signed in to.
    func refusal(_ setting: ServerSetting, signedIn: String?) -> StartRefusal? {
        guard let managedPath else { return nil }
        if let problem = setting.problem {
            return StartRefusal(
                path: managedPath,
                message: "Nothing new can start: the administrator's file \(managedPath) is not "
                    + "usable: \(problem). Ask your administrator to correct it.",
                hint: "ask your administrator")
        }
        guard setting.signInRequired, let address = setting.address, signedIn != address else {
            return nil
        }
        return StartRefusal(
            path: managedPath,
            message: "Nothing new can start: your administrator asks you to sign in to "
                + "\(address). Open Aviary and sign in there.",
            hint: "sign in to \(address)")
    }
}
