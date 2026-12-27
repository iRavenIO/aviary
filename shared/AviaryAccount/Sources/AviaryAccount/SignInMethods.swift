/// What a server offers in the answer of the sign-in start (`ways`).
public struct OfferedWays: Sendable, Equatable {
    public struct Provider: Sendable, Equatable {
        public let id: String
        public let name: String
        public let kind: String
        public init(id: String, name: String, kind: String) {
            self.id = id
            self.name = name
            self.kind = kind
        }
    }
    public let password: Bool
    public let emailCode: Bool
    public let passkey: Bool
    public let providers: [Provider]
    public init(password: Bool, emailCode: Bool, passkey: Bool, providers: [Provider]) {
        self.password = password
        self.emailCode = emailCode
        self.passkey = passkey
        self.providers = providers
    }
}

/// Who may make an account at the server.
public enum Registration: String, Sendable, Equatable {
    case open
    /// Only with an invitation, whose link opens the server's page in a browser.
    case invite
    case closed
}

/// What the server offers to somebody who is signed out.
public struct SignInOffer: Sendable, Equatable {
    public let methods: [SignInMethod]
    public let registration: Registration
}

/// A way of signing in that the app shows.
public enum SignInMethod: Sendable, Equatable {
    case password
    case apple(providerID: String)

    /// What the app shows, in order: the address with a password, and Apple. Everything else a server
    /// offers is hidden, a company's own `oidc` provider too.
    /// An empty list: this server has no sign-in the app can use.
    public static func shown(from ways: OfferedWays) -> [SignInMethod] {
        var result: [SignInMethod] = ways.password ? [.password] : []
        if let apple = ways.providers.first(where: { $0.kind == "apple" && isID($0.id) }) {
            result.append(.apple(providerID: apple.id))
        }
        return result
    }

    private static func isID(_ id: String) -> Bool {
        (1...64).contains(id.utf8.count)
            && id.utf8.allSatisfy { byte in
                (0x30...0x39).contains(byte) || (0x41...0x5A).contains(byte)
                    || (0x61...0x7A).contains(byte)
                    || byte == 0x5F || byte == 0x2D
            }
    }
}
