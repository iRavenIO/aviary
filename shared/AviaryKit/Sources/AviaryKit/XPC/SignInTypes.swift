import Foundation

// Protocol 21 (wave 14, rulings N5, N7, N9): a client asks which ways an agent's definition gives
// to sign in, and which of them hold a secret. Nothing here holds a secret, a placeholder or a
// part of one. Protocol 24 (premium plan ruling G5): a way can link to a sign-in kept on this
// Mac, `link` chooses it, and a way can carry a note.

/// `signInWays(SignInWaysRequest) -> SignInWaysReply`.
public struct SignInWaysRequest: Codable, Sendable, Equatable {
    public var agentId: String
    /// The id of a way of kind `hostKeychain` to choose before the ways are listed, nil to
    /// only list. The daemon reads the linked item once (so macOS asks while the person is
    /// looking) and then stores only the fact that the way is chosen, never a secret.
    public var link: String?

    public init(agentId: String, link: String? = nil) {
        self.agentId = agentId
        self.link = link
    }
}

/// How the person sets a way up (ruling N9), from the agent's definition.
public enum SignInWaySetup: Codable, Sendable, Equatable {
    /// The person pastes the secret.
    case paste
    /// The app runs `argv` on the Mac and reads a token that starts with `tokenPrefix`.
    case hostCommand(argv: [String], tokenPrefix: String)
    /// The daemon reads the token from the Keychain item `service` that another program on the
    /// Mac keeps, each time a run starts (ruling G5). Aviary stores no secret for this way.
    case hostKeychain(service: String, tokenPrefix: String)
    /// The daemon reads the token from the sign-in file `path` (in the home folder, `~/...`)
    /// that another program on the Mac keeps, each time a run starts (next version plan, F4).
    /// Aviary stores no secret for this way.
    case hostFile(path: String, tokenPrefix: String)

    /// True for a way that links to a sign-in another program keeps on this Mac: the person
    /// chooses it, and pastes nothing.
    public var isLink: Bool {
        switch self {
        case .hostKeychain, .hostFile: return true
        case .paste, .hostCommand: return false
        }
    }

    private enum Key: String, CodingKey {
        case kind, argv, service, path, tokenPrefix
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        switch try container.decode(String.self, forKey: .kind) {
        case "paste":
            self = .paste
        case "hostCommand":
            self = .hostCommand(
                argv: try container.decode([String].self, forKey: .argv),
                tokenPrefix: try container.decode(String.self, forKey: .tokenPrefix))
        case "hostKeychain":
            self = .hostKeychain(
                service: try container.decode(String.self, forKey: .service),
                tokenPrefix: try container.decode(String.self, forKey: .tokenPrefix))
        case "hostFile":
            self = .hostFile(
                path: try container.decode(String.self, forKey: .path),
                tokenPrefix: try container.decode(String.self, forKey: .tokenPrefix))
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .kind, in: container, debugDescription: "Unknown setup kind.")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: Key.self)
        switch self {
        case .paste:
            try container.encode("paste", forKey: .kind)
        case .hostCommand(let argv, let tokenPrefix):
            try container.encode("hostCommand", forKey: .kind)
            try container.encode(argv, forKey: .argv)
            try container.encode(tokenPrefix, forKey: .tokenPrefix)
        case .hostKeychain(let service, let tokenPrefix):
            try container.encode("hostKeychain", forKey: .kind)
            try container.encode(service, forKey: .service)
            try container.encode(tokenPrefix, forKey: .tokenPrefix)
        case .hostFile(let path, let tokenPrefix):
            try container.encode("hostFile", forKey: .kind)
            try container.encode(path, forKey: .path)
            try container.encode(tokenPrefix, forKey: .tokenPrefix)
        }
    }
}

/// Whether a way holds a secret, and where.
public enum SignInWayState: String, Codable, Sendable, Equatable {
    /// The way's own slot has a secret.
    case stored
    /// The bare slot counts for this way (ruling N5).
    case storedInOldSlot
    case empty
}

/// One way to sign in to an agent.
public struct SignInWay: Codable, Sendable, Equatable {
    /// The definition's slot, for example `anthropic`.
    public var credential: String
    /// The way's id, for example `api-key`.
    public var id: String
    public var title: String
    public var hint: String?
    public var setup: SignInWaySetup
    /// The name to store this way under: `<credential>-<id>`.
    public var slot: String
    /// The header the agent's request carries, lower case.
    public var header: String
    /// `<prefix>{secret}`.
    public var format: String
    public var hosts: [String]
    public var state: SignInWayState
    /// One plain sentence when the last read of a linked sign-in failed, for example "Open
    /// Claude Code on this Mac once, then try again." Nil otherwise. Never holds a secret.
    public var note: String?

    public init(
        credential: String, id: String, title: String, hint: String? = nil,
        setup: SignInWaySetup, slot: String, header: String, format: String, hosts: [String],
        state: SignInWayState, note: String? = nil
    ) {
        self.credential = credential
        self.id = id
        self.title = title
        self.hint = hint
        self.setup = setup
        self.slot = slot
        self.header = header
        self.format = format
        self.hosts = hosts
        self.state = state
        self.note = note
    }
}

/// The reply of `signInWays`.
public struct SignInWaysReply: Codable, Sendable, Equatable {
    /// Every way of the agent, in the definition's order.
    public var ways: [SignInWay]
    /// The id of the way a run takes with no value set (ruling N7). Nil when no way holds a
    /// secret or the daemon would refuse the pick.
    public var current: String?

    public init(ways: [SignInWay], current: String? = nil) {
        self.ways = ways
        self.current = current
    }
}
