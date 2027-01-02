import AviaryKit
import Foundation

// The `credentials` block of an agent definition: the one source
// of an agent's sign-in ways. Each slot lists the ways (choices) a person can sign in with.
// The schema holds the forms of `SlotName` and `CredentialKind` (AviaryCredentials), which this
// module may not import.

extension AgentDefinition {
    /// How the secret of a sign-in way reaches Aviary.
    public enum SignInSetup: Sendable, Equatable {
        /// The person pastes the secret.
        case paste
        /// The app runs `argv` on the Mac and reads a token that starts with `tokenPrefix` from
        /// its output.
        case hostCommand(argv: [String], tokenPrefix: String)
        /// The daemon reads the token from a Keychain item another program keeps on the Mac,
        /// each time a run starts. Only an item of
        /// `allowedHostKeychainItems`, with exactly its fields, is accepted.
        case hostKeychain(HostKeychainItem, tokenPrefix: String)
        /// The daemon reads the token from a file another program keeps in the home folder of
        /// this Mac, each time a run starts. Only a file of
        /// `allowedHostFiles`, with exactly its fields, is accepted.
        case hostFile(HostFileItem, tokenPrefix: String)
    }

    /// A Keychain item a definition may link to, and the two fields read from its JSON secret.
    /// A path is a list of object keys from the top of the JSON.
    public struct HostKeychainItem: Sendable, Equatable {
        public let service: String
        public let tokenPath: [String]
        public let expiresAtPath: [String]

        public init(service: String, tokenPath: [String], expiresAtPath: [String]) {
            self.service = service
            self.tokenPath = tokenPath
            self.expiresAtPath = expiresAtPath
        }
    }

    /// A file in the home folder a definition may link to, and the fields read from its JSON.
    /// `path` starts with `~/`. A field path is a list of object keys from the top of the JSON.
    /// The expiry is the `exp` claim of the token, a JWT: there is no expiry field.
    public struct HostFileItem: Sendable, Equatable {
        public let path: String
        public let tokenPath: [String]
        /// The account id, sent beside the token. Nil when the file has none to read.
        public let accountPath: [String]?

        public init(path: String, tokenPath: [String], accountPath: [String]?) {
            self.path = path
            self.tokenPath = tokenPath
            self.accountPath = accountPath
        }
    }

    private static let hostFileEntries:
        [(item: HostFileItem, destination: SignInAllowed.TokenDestination)] = [
            (
                HostFileItem(
                    path: "~/.codex/auth.json", tokenPath: ["tokens", "access_token"],
                    accountPath: ["tokens", "account_id"]),
                SignInAllowed.signInFileToken
            )
        ]

    private static let keychainKey = "claudeAiOauth"

    private static let hostKeychainEntries:
        [(item: HostKeychainItem, destination: SignInAllowed.TokenDestination)] = [
            (
                HostKeychainItem(
                    service: "Claude Code-credentials",
                    tokenPath: [keychainKey, "accessToken"],
                    expiresAtPath: [keychainKey, "expiresAt"]),
                SignInAllowed.keychainToken
            )
        ]

    /// The only files a definition may name. Any other file or field is
    /// refused when the definition loads, so a definition cannot make the daemon read another
    /// file of the home folder or another field of this one (such as the refresh token). The
    /// reader in AviaryRuns (`RunHostFile`) checks the same list again before it opens a file.
    public static let allowedHostFiles: [HostFileItem] = hostFileEntries.map(\.item)

    /// The only Keychain items a definition may name. Any other service or field is
    /// refused when the definition loads, so a definition cannot make the daemon read another
    /// program's secret or another field of this one (such as `refreshToken`). The reader in
    /// AviaryCredentials (`HostKeychainSource.allowed`) holds the same list and refuses on its own.
    public static let allowedHostKeychainItems: [HostKeychainItem] = hostKeychainEntries.map(
        \.item)

    /// Where the token of a link or command way may go; nil for a pasted secret and for an item
    /// or a command that is not in the lists.
    public static func destination(of setup: SignInSetup) -> SignInAllowed.TokenDestination? {
        switch setup {
        case .paste: return nil
        case .hostCommand(let argv, _): return SignInAllowed.hostCommandEntries[argv]
        case .hostKeychain(let item, _):
            return hostKeychainEntries.first { $0.item == item }?.destination
        case .hostFile(let item, _):
            return hostFileEntries.first { $0.item == item }?.destination
        }
    }

    /// A sign-in file the VM gets for a way. It holds no secret.
    public struct SignInFile: Sendable, Equatable {
        /// Below the agent's home, for example `.config/tool/auth.json`.
        public let path: String
        public let form: ConfigAgentDefinition.CredentialsItem.ChoicesItem.SignInFile.Form

        public init(
            path: String, form: ConfigAgentDefinition.CredentialsItem.ChoicesItem.SignInFile.Form
        ) {
            self.path = path
            self.form = form
        }
    }

    /// A way that has a key for the model gateway of `run.agent.modelGateway.address`.
    /// `{gateway}` in the way's `launchArgs` is that address.
    public struct ModelGatewayWay: Sendable, Equatable {
        /// The variable that takes the address, or nil.
        public let variable: String?

        public init(variable: String? = nil) { self.variable = variable }
    }

    /// One way to sign in to an agent.
    public struct SignInChoice: Sendable, Equatable {
        /// The way's id, for example `api-key`. Its slot is `<slot>-<id>`.
        public let id: String
        /// The name shown to the person.
        public let title: String
        /// The variable the agent reads, for example `ANTHROPIC_API_KEY`.
        public let env: String
        /// The header the secret is sent in, as written.
        public let header: String
        /// `<prefix>{secret}`.
        public let format: String
        public let setup: SignInSetup
        /// One plain sentence for the person. Nil when the definition has none.
        public let hint: String?
        /// Arguments added after the launch `argv` when a run uses this way. Empty when the definition gives none.
        public let launchArgs: [String]
        /// The sign-in file the VM gets; nil for a way that has none.
        public let signInFile: SignInFile?
        /// Set for a way that signs in at the model gateway and not at the provider.
        public let modelGateway: ModelGatewayWay?

        public init(
            id: String, title: String, env: String, header: String, format: String,
            setup: SignInSetup, hint: String? = nil, launchArgs: [String] = [],
            signInFile: SignInFile? = nil, modelGateway: ModelGatewayWay? = nil
        ) {
            self.signInFile = signInFile
            self.modelGateway = modelGateway
            self.id = id
            self.title = title
            self.env = env
            self.header = header
            self.format = format
            self.setup = setup
            self.hint = hint
            self.launchArgs = launchArgs
        }
    }

    /// One `credentials` entry: a slot, the hosts it is for and the ways to fill it.
    public struct SignInSlot: Sendable, Equatable {
        public let slot: String
        public let hosts: [String]
        public let choices: [SignInChoice]
        /// The schema of the requests that carry the secret; nil when they are not decoded.
        public let schema: String?

        public init(slot: String, hosts: [String], choices: [SignInChoice], schema: String? = nil) {
            self.schema = schema
            self.slot = slot
            self.hosts = hosts
            self.choices = choices
        }
    }

    /// Limits of the block.
    public static let maxSignInChoices = 8
    /// The most `launchArgs` a way may add.
    public static let maxSignInLaunchArgs = 16

    /// Checks what the schema cannot say of `credentials`.
    static func signInBlock(_ list: [ConfigAgentDefinition.CredentialsItem]) throws -> [SignInSlot]
    {
        var seen = Set<String>()
        return try list.enumerated().map { index, item in
            let slot = try signInSlot(item, path: "credentials[\(index)]")
            guard seen.insert(slot.slot).inserted else {
                throw invalid("\"credentials\" names the slot \"\(slot.slot)\" twice")
            }
            return slot
        }
    }

    /// The floor: a definition names only a known schema, and a slot or a
    /// host of the fixed list keeps the schema the code names. The refusal never quotes the text.
    private static func checkSlotSchema(
        _ schema: String?, slot: String, hosts: [String], path: String
    ) throws {
        if let schema, !ModelSchemas.isKnown(schema: schema) {
            throw invalid("\"\(path).schema\" names no request schema Aviary knows")
        }
        let fixed = ModelSchemas.fixed(slot: slot, hosts: hosts)
        guard fixed.allSatisfy({ $0.schema == schema }) else {
            throw invalid(
                "\"\(path).schema\" must be the schema Aviary names for this sign-in: "
                    + fixed.map(\.schema).joined(separator: ", "))
        }
    }

    private static func signInSlot(
        _ item: ConfigAgentDefinition.CredentialsItem, path: String
    ) throws -> SignInSlot {
        let slot = item.slot ?? ""
        guard let hosts = item.hosts, !hosts.isEmpty,
            hosts.allSatisfy({ $0.utf8.count <= 253 })
        else {
            throw invalid("\"\(path).hosts\" must be a list with at least one host")
        }
        let given = item.choices ?? []
        guard (1...maxSignInChoices).contains(given.count) else {
            throw invalid("\"\(path).choices\" must hold 1 to \(maxSignInChoices) entries")
        }
        var ids = Set<String>()
        let choices = try given.enumerated().map { index, entry in
            let choice = try signInChoice(
                entry, slot: slot, hosts: hosts, path: "\(path).choices[\(index)]")
            guard ids.insert(choice.id).inserted else {
                throw invalid("\"\(path).choices\" uses the id \"\(choice.id)\" twice")
            }
            return choice
        }
        try checkSlotSchema(item.schema, slot: slot, hosts: hosts, path: path)
        return SignInSlot(slot: slot, hosts: hosts, choices: choices, schema: item.schema)
    }

    private static func signInChoice(
        _ item: ConfigAgentDefinition.CredentialsItem.ChoicesItem, slot: String, hosts: [String],
        path: String
    ) throws -> SignInChoice {
        let id = item.id ?? ""
        guard "\(slot)-\(id)".utf8.count <= 64 else {
            throw invalid("\"\(path).id\" makes a slot name of more than 64 characters")
        }
        let launchArgs = item.launchArgs ?? []
        guard launchArgs.count <= maxSignInLaunchArgs,
            launchArgs.allSatisfy({ $0.utf8.count <= 1024 })
        else {
            throw invalid(
                "\"\(path).launchArgs\" must hold at most \(maxSignInLaunchArgs) entries of at "
                    + "most 1024 bytes")
        }
        let header = item.header ?? ""
        let format = item.format ?? ""
        let setup = try signInSetup(item.setup, path: "\(path).setup")
        if let destination = destination(of: setup),
            !destination.allows(hosts: hosts, header: header, format: format)
        {
            throw invalid(
                "\"\(path)\" may only be sent to \(destination.hosts.sorted().joined(separator: ", ")) "
                    + "in the header \(destination.header)")
        }
        if item.modelGateway != nil, setup != .paste {
            throw invalid("\"\(path).modelGateway\" goes only with \"setup.paste\"")
        }
        return SignInChoice(
            id: id, title: item.title ?? "", env: item.env ?? "", header: header,
            format: format, setup: setup, hint: item.hint, launchArgs: launchArgs,
            signInFile: try signInFile(item.signInFile, setup: setup, path: "\(path).signInFile"),
            modelGateway: item.modelGateway.map { ModelGatewayWay(variable: $0.variable) })
    }

    /// Only a way that reads a sign-in file of the Mac has one for the VM, at a path below the
    /// agent's home. An error never quotes the path.
    private static func signInFile(
        _ given: ConfigAgentDefinition.CredentialsItem.ChoicesItem.SignInFile?, setup: SignInSetup,
        path: String
    ) throws -> SignInFile? {
        guard let given else { return nil }
        guard case .hostFile = setup else {
            throw invalid("\"\(path)\" goes only with \"setup.hostFile\"")
        }
        guard let place = given.path, let form = given.form, !place.hasPrefix("/"),
            !place.hasPrefix("~"), isValidGuidePath("~/" + place)
        else {
            throw invalid(
                "\"\(path).path\" must be a path below the agent's home, with no \"..\" part")
        }
        return SignInFile(path: place, form: form)
    }

    /// The one way `setup` names, with no key of another way beside it. An error never quotes an
    /// item, a file or a path in one.
    private static func signInSetup(
        _ setup: ConfigAgentDefinition.CredentialsItem.ChoicesItem.Setup?, path: String
    ) throws -> SignInSetup {
        guard let setup else { throw invalid("\"\(path)\" is missing") }
        func prefix(_ least: Int) throws -> String {
            guard let prefix = setup.tokenPrefix, prefix.utf8.count >= least else {
                throw invalid(
                    "\"\(path).tokenPrefix\" must be \(least) to 32 printable ASCII characters")
            }
            return prefix
        }
        func keys(_ text: String?) -> [String]? {
            text?.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        }
        func only(_ way: String, _ others: [(String, Bool)]) throws {
            for (key, given) in others where given {
                throw invalid("\"\(path).\(key)\" does not go with \"\(way)\"")
            }
        }
        let paste = ("paste", setup.paste != nil)
        let command = ("hostCommand", setup.hostCommand != nil)
        let file = ("hostFile", setup.hostFile != nil)
        let token = ("tokenPath", setup.tokenPath != nil)
        let expiry = ("expiresAtPath", setup.expiresAtPath != nil)
        let account = ("accountPath", setup.accountPath != nil)
        if let service = setup.hostKeychain {
            try only("hostKeychain", [paste, command, file, account])
            guard let tokenPath = keys(setup.tokenPath), let expiresAt = keys(setup.expiresAtPath)
            else {
                throw invalid("\"\(path)\" needs \"tokenPath\" and \"expiresAtPath\"")
            }
            let item = HostKeychainItem(
                service: service, tokenPath: tokenPath, expiresAtPath: expiresAt)
            guard allowedHostKeychainItems.contains(item) else {
                throw invalid(
                    "\"\(path).hostKeychain\" names a Keychain item or a field Aviary does "
                        + "not read")
            }
            return .hostKeychain(item, tokenPrefix: try prefix(4))
        }
        if let name = setup.hostFile {
            try only("hostFile", [paste, command, expiry])
            guard let tokenPath = keys(setup.tokenPath) else {
                throw invalid("\"\(path)\" needs \"tokenPath\"")
            }
            let item = HostFileItem(
                path: name, tokenPath: tokenPath, accountPath: keys(setup.accountPath))
            guard allowedHostFiles.contains(item) else {
                throw invalid("\"\(path).hostFile\" names a file or a field Aviary does not read")
            }
            return .hostFile(item, tokenPrefix: try prefix(3))
        }
        try only(command.1 ? "hostCommand" : "paste", [token, expiry, account])
        if let argv = setup.hostCommand {
            try only("hostCommand", [paste])
            guard SignInAllowed.allowedHostCommands.contains(argv) else {
                throw invalid("\"\(path).hostCommand\" names a command Aviary does not run")
            }
            return .hostCommand(argv: argv, tokenPrefix: try prefix(4))
        }
        guard setup.paste == true, setup.tokenPrefix == nil else {
            throw invalid(
                "\"\(path)\" must hold one of paste, hostCommand, hostKeychain and hostFile")
        }
        return .paste
    }
}
