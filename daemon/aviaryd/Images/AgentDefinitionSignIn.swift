import AviaryKit
import Foundation

// The `credentials` block of an agent definition (spec 12.1, wave 14 ruling N1): the one source
// of an agent's sign-in ways. Each slot lists the ways (choices) a person can sign in with.
// AviaryImages may not import AviaryCredentials, so the smallest checks of `SlotName` and
// `CredentialKind` are repeated here; the comments name the originals.

extension AgentDefinition {
    /// How the secret of a sign-in way reaches Aviary.
    public enum SignInSetup: Sendable, Equatable {
        /// The person pastes the secret.
        case paste
        /// The app runs `argv` on the Mac and reads a token that starts with `tokenPrefix` from
        /// its output.
        case hostCommand(argv: [String], tokenPrefix: String)
        /// The daemon reads the token from a Keychain item another program keeps on the Mac,
        /// each time a run starts (premium plan ruling G5). Only an item of
        /// `allowedHostKeychainItems`, with exactly its fields, is accepted.
        case hostKeychain(HostKeychainItem, tokenPrefix: String)
        /// The daemon reads the token from a file another program keeps in the home folder of
        /// this Mac, each time a run starts (next version plan, stage F). Only a file of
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
    /// The expiry is the `exp` claim of the token, a JWT (spike SF-1): there is no expiry field.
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

    /// The only files a definition may name (next version plan, F1). Any other file or field is
    /// refused when the definition loads, so a definition cannot make the daemon read another
    /// file of the home folder or another field of this one (such as the refresh token). The
    /// reader in AviaryRuns (`RunHostFile`) checks the same list again before it opens a file.
    public static let allowedHostFiles: [HostFileItem] = [
        HostFileItem(
            path: "~/.codex/auth.json", tokenPath: ["tokens", "access_token"],
            accountPath: ["tokens", "account_id"])
    ]

    /// The only Keychain items a definition may name (ruling G5). Any other service or field is
    /// refused when the definition loads, so a definition cannot make the daemon read another
    /// program's secret or another field of this one (such as `refreshToken`). The reader in
    /// AviaryCredentials (`HostKeychainSource.allowed`) holds the same list and refuses on its own.
    public static let allowedHostKeychainItems: [HostKeychainItem] = [
        HostKeychainItem(
            service: "Claude Code-credentials", tokenPath: ["claudeAiOauth", "accessToken"],
            expiresAtPath: ["claudeAiOauth", "expiresAt"])
    ]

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
        /// Arguments added after the launch `argv` when a run uses this way (next version plan,
        /// F4). Empty when the definition gives none.
        public let launchArgs: [String]

        public init(
            id: String, title: String, env: String, header: String, format: String,
            setup: SignInSetup, hint: String? = nil, launchArgs: [String] = []
        ) {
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

        public init(slot: String, hosts: [String], choices: [SignInChoice]) {
            self.slot = slot
            self.hosts = hosts
            self.choices = choices
        }
    }

    /// Limits of the block.
    public static let maxSignInChoices = 8
    static let signInSlotKeys: Set<String> = ["slot", "hosts", "choices"]
    static let signInChoiceKeys: Set<String> = [
        "id", "title", "env", "header", "format", "setup", "hint", "launchArgs",
    ]
    /// The most `launchArgs` a way may add.
    public static let maxSignInLaunchArgs = 16
    static let signInSetupKeys: Set<String> = ["hostCommand", "tokenPrefix"]
    static let signInLinkKeys: Set<String> = [
        "hostKeychain", "tokenPath", "expiresAtPath", "tokenPrefix",
    ]
    static let signInFileKeys: Set<String> = [
        "hostFile", "tokenPath", "accountPath", "tokenPrefix",
    ]

    /// Reads and checks `credentials`. Nil or missing gives an empty list.
    static func signInBlock(_ value: Any?) throws -> [SignInSlot] {
        guard let value else { return [] }
        guard let list = value as? [Any] else {
            throw invalid("\"credentials\" is not an array")
        }
        var seen = Set<String>()
        return try list.enumerated().map { index, item in
            let slot = try signInSlot(item, path: "credentials[\(index)]")
            guard seen.insert(slot.slot).inserted else {
                throw invalid("\"credentials\" names the slot \"\(slot.slot)\" twice")
            }
            return slot
        }
    }

    private static func signInSlot(_ item: Any, path: String) throws -> SignInSlot {
        guard let object = item as? [String: Any] else {
            throw invalid("\"\(path)\" is not an object")
        }
        try refuseUnknown(object, signInSlotKeys, path: path)
        let slot = try signInText(object, "slot", path: path)
        guard isSlotName(slot) else {
            throw invalid("\"\(path).slot\" is not a valid slot name")
        }
        guard let hostValues = object["hosts"] as? [Any], !hostValues.isEmpty else {
            throw invalid("\"\(path).hosts\" must be a list with at least one host")
        }
        let hosts: [String] = try hostValues.map {
            guard let host = $0 as? String, isHostName(host) else {
                throw invalid("\"\(path).hosts\" holds a value that is not a host name")
            }
            return host
        }
        guard let choiceValues = object["choices"] as? [Any],
            (1...maxSignInChoices).contains(choiceValues.count)
        else {
            throw invalid("\"\(path).choices\" must hold 1 to \(maxSignInChoices) entries")
        }
        var ids = Set<String>()
        let choices = try choiceValues.enumerated().map { index, entry in
            let choice = try signInChoice(entry, slot: slot, path: "\(path).choices[\(index)]")
            guard ids.insert(choice.id).inserted else {
                throw invalid("\"\(path).choices\" uses the id \"\(choice.id)\" twice")
            }
            return choice
        }
        return SignInSlot(slot: slot, hosts: hosts, choices: choices)
    }

    private static func signInChoice(_ item: Any, slot: String, path: String) throws
        -> SignInChoice
    {
        guard let object = item as? [String: Any] else {
            throw invalid("\"\(path)\" is not an object")
        }
        try refuseUnknown(object, signInChoiceKeys, path: path)
        let id = try signInText(object, "id", path: path)
        let idBytes = Array(id.utf8)
        guard (1...32).contains(idBytes.count),
            idBytes.allSatisfy({ isLowerAlnum($0) || $0 == UInt8(ascii: "-") }),
            isSlotName("\(slot)-\(id)")
        else {
            throw invalid(
                "\"\(path).id\" must be 1 to 32 lowercase letters, digits and hyphens, and "
                    + "\"\(slot)-\(id)\" must be a valid slot name")
        }
        let title = try signInText(object, "title", path: path)
        guard title.count <= 64, isPrintable(title) else {
            throw invalid("\"\(path).title\" must be 1 to 64 printable characters")
        }
        let env = try signInText(object, "env", path: path)
        guard isEnvName(env) else {
            throw invalid("\"\(path).env\" is not an environment variable name")
        }
        let header = try signInText(object, "header", path: path)
        guard isHeaderToken(header) else {
            throw invalid("\"\(path).header\" is not a header name")
        }
        let format = try signInText(object, "format", path: path)
        guard isSecretFormat(format) else {
            throw invalid(
                "\"\(path).format\" must be a prefix of at most 32 printable ASCII characters "
                    + "and then {secret} once")
        }
        var hint: String?
        if let raw = object["hint"] {
            guard let text = raw as? String, !text.isEmpty, text.count <= 200,
                isPrintable(text)
            else {
                throw invalid("\"\(path).hint\" must be 1 to 200 printable characters")
            }
            hint = text
        }
        var launchArgs: [String] = []
        if let raw = object["launchArgs"] {
            guard let list = raw as? [Any], list.count <= maxSignInLaunchArgs else {
                throw invalid(
                    "\"\(path).launchArgs\" must be a list of at most \(maxSignInLaunchArgs) "
                        + "entries")
            }
            launchArgs = try list.map {
                guard let word = $0 as? String, !word.isEmpty, word.utf8.count <= 1024,
                    isPrintable(word)
                else {
                    throw invalid(
                        "\"\(path).launchArgs\" holds an entry that is empty, too long or not "
                            + "printable text")
                }
                return word
            }
        }
        return SignInChoice(
            id: id, title: title, env: env, header: header, format: format,
            setup: try signInSetup(object["setup"], path: "\(path).setup"), hint: hint,
            launchArgs: launchArgs)
    }

    private static func signInSetup(_ value: Any?, path: String) throws -> SignInSetup {
        if let text = value as? String {
            guard text == "paste" else {
                throw invalid("\"\(path)\" must be \"paste\" or an object")
            }
            return .paste
        }
        guard let object = value as? [String: Any] else {
            throw invalid("\"\(path)\" is missing or not \"paste\" or an object")
        }
        if object["hostKeychain"] != nil {
            return try signInLink(object, path: path)
        }
        if object["hostFile"] != nil {
            return try signInFile(object, path: path)
        }
        try refuseUnknown(object, signInSetupKeys, path: path)
        guard let argv = object["hostCommand"] as? [Any], (1...8).contains(argv.count) else {
            throw invalid("\"\(path).hostCommand\" must hold 1 to 8 entries")
        }
        let words: [String] = try argv.map {
            guard let word = $0 as? String, !word.isEmpty, isPrintable(word) else {
                throw invalid("\"\(path).hostCommand\" holds an empty entry or a control character")
            }
            return word
        }
        guard !words[0].contains("/") else {
            throw invalid("\"\(path).hostCommand\" must start with a bare program name")
        }
        guard let prefix = object["tokenPrefix"] as? String,
            (4...32).contains(prefix.utf8.count),
            prefix.utf8.allSatisfy({ $0 >= 0x20 && $0 <= 0x7E })
        else {
            throw invalid("\"\(path).tokenPrefix\" must be 4 to 32 printable ASCII characters")
        }
        return .hostCommand(argv: words, tokenPrefix: prefix)
    }

    /// A `hostKeychain` setup: the service and both paths must be one entry of
    /// `allowedHostKeychainItems`. The error never quotes the service or a path.
    private static func signInLink(_ object: [String: Any], path: String) throws -> SignInSetup {
        try refuseUnknown(object, signInLinkKeys, path: path)
        guard let service = object["hostKeychain"] as? String,
            let token = (object["tokenPath"] as? String)?.split(
                separator: ".", omittingEmptySubsequences: false
            ).map(String.init),
            let expiresAt = (object["expiresAtPath"] as? String)?.split(
                separator: ".", omittingEmptySubsequences: false
            ).map(String.init)
        else {
            throw invalid(
                "\"\(path)\" needs \"hostKeychain\", \"tokenPath\" and \"expiresAtPath\" as text")
        }
        let item = HostKeychainItem(service: service, tokenPath: token, expiresAtPath: expiresAt)
        guard allowedHostKeychainItems.contains(item) else {
            throw invalid(
                "\"\(path).hostKeychain\" names a Keychain item or a field Aviary does not read")
        }
        guard let prefix = object["tokenPrefix"] as? String,
            (4...32).contains(prefix.utf8.count),
            prefix.utf8.allSatisfy({ $0 >= 0x20 && $0 <= 0x7E })
        else {
            throw invalid("\"\(path).tokenPrefix\" must be 4 to 32 printable ASCII characters")
        }
        return .hostKeychain(item, tokenPrefix: prefix)
    }

    /// A `hostFile` setup: the file and its paths must be one entry of `allowedHostFiles`. The
    /// error never quotes the file or a path.
    private static func signInFile(_ object: [String: Any], path: String) throws -> SignInSetup {
        try refuseUnknown(object, signInFileKeys, path: path)
        func keyPath(_ key: String) -> [String]? {
            (object[key] as? String)?.split(separator: ".", omittingEmptySubsequences: false)
                .map(String.init)
        }
        guard let file = object["hostFile"] as? String, let token = keyPath("tokenPath") else {
            throw invalid("\"\(path)\" needs \"hostFile\" and \"tokenPath\" as text")
        }
        var account: [String]?
        if object["accountPath"] != nil {
            guard let value = keyPath("accountPath") else {
                throw invalid("\"\(path).accountPath\" is not text")
            }
            account = value
        }
        let item = HostFileItem(path: file, tokenPath: token, accountPath: account)
        guard allowedHostFiles.contains(item) else {
            throw invalid("\"\(path).hostFile\" names a file or a field Aviary does not read")
        }
        guard let prefix = object["tokenPrefix"] as? String,
            (3...32).contains(prefix.utf8.count),
            prefix.utf8.allSatisfy({ $0 >= 0x20 && $0 <= 0x7E })
        else {
            throw invalid("\"\(path).tokenPrefix\" must be 3 to 32 printable ASCII characters")
        }
        return .hostFile(item, tokenPrefix: prefix)
    }

    // MARK: Checks

    private static func refuseUnknown(
        _ object: [String: Any], _ known: Set<String>, path: String
    ) throws {
        if let unknown = object.keys.filter({ !known.contains($0) }).sorted().first {
            throw invalid("the key \"\(path).\(unknown)\" is not known")
        }
    }

    private static func signInText(_ object: [String: Any], _ key: String, path: String) throws
        -> String
    {
        guard let value = object[key] as? String,
            !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            throw invalid("\"\(path).\(key)\" is missing, empty or not a string")
        }
        return value
    }

    private static func isLowerAlnum(_ byte: UInt8) -> Bool {
        (byte >= UInt8(ascii: "a") && byte <= UInt8(ascii: "z"))
            || (byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9"))
    }

    /// The rule of `SlotName.isValid` (AviaryCredentials): `^[a-z0-9][a-z0-9-]*$`, at most 64.
    private static func isSlotName(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        guard let first = bytes.first, bytes.count <= 64, isLowerAlnum(first) else { return false }
        return bytes.allSatisfy { isLowerAlnum($0) || $0 == UInt8(ascii: "-") }
    }

    /// Spec is silent on host syntax here: letters, digits, `.` and `-`, no empty label.
    private static func isHostName(_ text: String) -> Bool {
        guard !text.isEmpty, text.utf8.count <= 253 else { return false }
        return text.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { label in
            !label.isEmpty
                && label.utf8.allSatisfy {
                    isLowerAlnum($0) || $0 == UInt8(ascii: "-")
                        || ($0 >= UInt8(ascii: "A") && $0 <= UInt8(ascii: "Z"))
                }
        }
    }

    /// Capital letters, digits and `_`, not starting with a digit, at most 64 bytes.
    private static func isEnvName(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        guard let first = bytes.first, bytes.count <= 64 else { return false }
        let capital = { (b: UInt8) in b >= UInt8(ascii: "A") && b <= UInt8(ascii: "Z") }
        let digit = { (b: UInt8) in b >= UInt8(ascii: "0") && b <= UInt8(ascii: "9") }
        guard capital(first) || first == UInt8(ascii: "_") else { return false }
        return bytes.allSatisfy { capital($0) || digit($0) || $0 == UInt8(ascii: "_") }
    }

    /// The header name rule of `CredentialKind.validate` (AviaryCredentials): an RFC 9110 token.
    private static func isHeaderToken(_ text: String) -> Bool {
        guard !text.isEmpty, text.utf8.count <= 256 else { return false }
        return text.utf8.allSatisfy { byte in
            switch byte {
            case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
                UInt8(ascii: "0")...UInt8(ascii: "9"):
                return true
            default:
                return Array("!#$%&'*+-.^_`|~".utf8).contains(byte)
            }
        }
    }

    /// The rule of `CredentialKind.isValidFormat` (AviaryCredentials): a printable ASCII prefix
    /// of at most 32 bytes, then `{secret}` once, at the end.
    private static func isSecretFormat(_ text: String) -> Bool {
        let marker = "{secret}"
        guard text.hasSuffix(marker) else { return false }
        let prefix = String(text.dropLast(marker.count))
        return prefix.utf8.count <= 32 && !prefix.contains(marker)
            && prefix.utf8.allSatisfy { $0 >= 0x20 && $0 <= 0x7E }
    }

    private static func isPrintable(_ text: String) -> Bool {
        !text.isEmpty
            && text.unicodeScalars.allSatisfy {
                $0.properties.generalCategory != .control
                    && $0.properties.generalCategory != .format
                    && $0.properties.generalCategory != .lineSeparator
                    && $0.properties.generalCategory != .paragraphSeparator
            }
    }
}
