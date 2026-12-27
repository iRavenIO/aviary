import AviaryCredentials
import AviaryImages
import AviaryKit
import Darwin
import Foundation

// A way that links to a sign-in file another program keeps
// in the home folder of this Mac, today only Codex's `~/.codex/auth.json`. Its slot
// holds only `HostKeychainLink.markerText`; the run start reads the file instead. Aviary keeps no
// copy: the token lives only in memory, in the run's gateway plan, like a Keychain link.
//
// The file is the boundary. It is opened one folder at a time from the home folder without
// following a link, must be a regular file of the user that no one else may read or write, and
// at most 64 KiB is read. No error, event or log holds a byte of the file.

extension RunAgentCredential.Choice {
    /// The allowed file and token prefix of a file link way, nil for any other way or for a
    /// file the daemon does not read.
    public var fileSource: (item: AgentDefinition.HostFileItem, tokenPrefix: String)? {
        guard case .hostFile(let item, let prefix) = setup,
            AgentDefinition.allowedHostFiles.contains(item)
        else { return nil }
        return (item, prefix)
    }
}

public enum RunHostFile {
    /// The values of the file that are not secret and that a placeholder sign-in file in the VM
    /// needs. None of them is the token.
    public struct Account: Sendable, Equatable {
        /// The value at the item's `accountPath`, nil when the item names none.
        public let accountId: String?
        /// The `chatgpt_account_id` claim of the token, nil when it has none.
        public let claimAccountId: String?
        /// The `chatgpt_plan_type` claim of the token, nil when it has none.
        public let planType: String?
    }

    /// The token read from a file, its expiry (the token's `exp` claim) and its account.
    public struct Token: Sendable {
        public let secret: Secret
        public let expiresAt: Date
        public let account: Account
    }

    /// The largest file read, in bytes. Codex's file is about 4 KiB.
    public static let maximumBytes = 64 * 1024
    /// The least time a token must still have, in seconds.
    public static let minimumLifetime: TimeInterval = 60
    /// The claim of an OpenAI token that holds the ChatGPT account and plan.
    static let authClaim = "https://api.openai.com/auth"
    /// The keys of the account and the plan inside that claim.
    static let accountClaim = "chatgpt_account_id"
    static let planClaim = "chatgpt_plan_type"

    /// Reads a sign-in file. The home folder, the owner a file must have and the clock are
    /// injected so tests use a temporary folder, never the real one.
    public struct Reader: Sendable {
        public var home: String
        public var owner: uid_t
        public var now: @Sendable () -> Date

        public init(home: String, owner: uid_t, now: @escaping @Sendable () -> Date = { Date() }) {
            self.home = home
            self.owner = owner
            self.now = now
        }

        /// The user's home folder from the user database, not `HOME`, which the environment sets.
        public static var live: Reader {
            let uid = getuid()
            var home = NSHomeDirectory()
            if let entry = getpwuid(uid), let dir = entry.pointee.pw_dir {
                home = String(cString: dir)
            }
            return Reader(home: home, owner: uid)
        }

        /// Reads the token of `item`. Refuses a file outside the allow list before any open.
        public func read(_ item: AgentDefinition.HostFileItem, tokenPrefix: String)
            throws(AviaryError) -> Token
        {
            guard AgentDefinition.allowedHostFiles.contains(item),
                let program = RunHostFile.program(item)
            else { throw RunHostFile.notAllowed() }
            var bytes = try RunHostFile.load(item.path, home: home, owner: owner, program: program)
            // The file's bytes are zeroed as soon as the parse is done, whatever its outcome.
            defer { RunHostFile.wipe(&bytes) }
            return try RunHostFile.parse(
                &bytes, item: item, tokenPrefix: tokenPrefix, program: program, now: now())
        }
    }

    // MARK: Messages. None quotes a value, a path of the file or an errno text.

    /// The program that keeps a file of the allow list, and the command that signs it in.
    struct Program: Equatable {
        let name: String
        let login: String
    }

    static func program(_ item: AgentDefinition.HostFileItem) -> Program? {
        item.path == "~/.codex/auth.json" ? Program(name: "Codex", login: "codex login") : nil
    }

    static func notAllowed() -> AviaryError {
        AviaryError(.configInvalid, message: "Aviary does not read this sign-in file.")
    }

    static func notSignedIn(_ program: Program) -> AviaryError {
        AviaryError(
            .credentialMissing,
            message: "\(program.name) is not signed in on this Mac. Run `\(program.login)` on "
                + "the Mac and start again.")
    }

    static func link(_ program: Program) -> AviaryError {
        AviaryError(
            .invalidState,
            message: "The \(program.name) sign-in file on this Mac is a link or lies under one, "
                + "so Aviary does not read it.")
    }

    static func notPrivate(_ program: Program) -> AviaryError {
        AviaryError(
            .invalidState,
            message: "The \(program.name) sign-in file on this Mac is not a plain file that only "
                + "you can read, so Aviary does not read it. Make it yours with mode 600, then "
                + "start again.")
    }

    static func unreadable(_ program: Program) -> AviaryError {
        AviaryError(
            .invalidState,
            message: "The \(program.name) sign-in file on this Mac could not be read.")
    }

    static func malformed(_ program: Program) -> AviaryError {
        AviaryError(
            .invalidState,
            message: "The \(program.name) sign-in on this Mac is not in a form Aviary can read.")
    }

    static func wrongPrefix(_ program: Program) -> AviaryError {
        AviaryError(
            .invalidState,
            message: "The \(program.name) sign-in on this Mac does not hold the kind of token "
                + "this way needs.")
    }

    static func expired(_ program: Program) -> AviaryError {
        AviaryError(
            .credentialMissing,
            message: "The \(program.name) sign-in on this Mac has expired. Run "
                + "`\(program.login)` on the Mac and start again.")
    }

    // MARK: Open and read

    /// Opens `path` (`~/` and folder names) one part at a time from `home`, never following a
    /// link, checks the file and reads it. The home folder itself may be a link.
    static func load(_ path: String, home: String, owner: uid_t, program: Program)
        throws(AviaryError) -> [UInt8]
    {
        guard path.hasPrefix("~/") else { throw notAllowed() }
        let parts = path.dropFirst(2).split(separator: "/", omittingEmptySubsequences: false)
            .map(String.init)
        guard !parts.isEmpty, parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw notAllowed()
        }
        var folder = open(home, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard folder >= 0 else { throw unreadable(program) }
        defer { close(folder) }
        for name in parts.dropLast() {
            let next = openat(folder, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard next >= 0 else { throw openFailure(errno, program: program) }
            close(folder)
            folder = next
        }
        // O_NONBLOCK: a FIFO in the file's place does not hang the start; fstat refuses it.
        let file = openat(
            folder, parts[parts.count - 1], O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard file >= 0 else { throw openFailure(errno, program: program) }
        defer { close(file) }
        var info = stat()
        guard fstat(file, &info) == 0 else { throw unreadable(program) }
        try check(info, owner: owner, program: program)
        return try readAll(file, program: program)
    }

    /// A regular file of `owner` that no group or other user may read or write.
    static func check(_ info: stat, owner: uid_t, program: Program) throws(AviaryError) {
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == owner,
            info.st_mode & 0o077 == 0
        else { throw notPrivate(program) }
        guard info.st_size <= off_t(maximumBytes) else { throw malformed(program) }
    }

    /// `ENOENT` is a Mac that is not signed in; `ELOOP` (O_NOFOLLOW on a link) and `ENOTDIR`
    /// (a link or file where a folder should be) are a link.
    private static func openFailure(_ code: Int32, program: Program) -> AviaryError {
        switch code {
        case ENOENT: return notSignedIn(program)
        case ELOOP, ENOTDIR: return link(program)
        default: return unreadable(program)
        }
    }

    /// Reads at most `maximumBytes`; one byte more refuses the file (it may grow after fstat).
    private static func readAll(_ file: Int32, program: Program) throws(AviaryError) -> [UInt8] {
        var buffer = [UInt8](repeating: 0, count: maximumBytes + 1)
        var total = 0
        while total < buffer.count {
            let got = buffer.withUnsafeMutableBytes { raw in
                Darwin.read(file, raw.baseAddress! + total, raw.count - total)
            }
            if got < 0 {
                if errno == EINTR { continue }
                wipe(&buffer)
                throw unreadable(program)
            }
            if got == 0 { break }
            total += got
        }
        guard total <= maximumBytes else {
            wipe(&buffer)
            throw malformed(program)
        }
        // Zero the tail before it is dropped, then keep only what was read.
        let bytes = Array(buffer[0..<total])
        wipe(&buffer)
        return bytes
    }

    static func wipe(_ bytes: inout [UInt8]) {
        bytes.withUnsafeMutableBytes { raw in
            if let base = raw.baseAddress { _ = memset_s(base, raw.count, 0, raw.count) }
        }
    }

    // MARK: Parse

    /// Takes the token by `tokenPath`, the account by `accountPath` and the token's `exp` claim.
    /// `JSONFieldScanner` is internal to
    /// AviaryCredentials, so Foundation's parser reads the bytes in place; the strings it makes
    /// live only for this call.
    static func parse(
        _ bytes: inout [UInt8], item: AgentDefinition.HostFileItem, tokenPrefix: String,
        program: Program, now: Date
    ) throws(AviaryError) -> Token {
        let object: Any? = bytes.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress, raw.count > 0 else { return nil }
            let data = Data(bytesNoCopy: base, count: raw.count, deallocator: .none)
            return try? JSONSerialization.jsonObject(with: data)
        }
        guard let root = object as? [String: Any],
            let token = value(at: item.tokenPath, in: root) as? String
        else { throw malformed(program) }
        var accountId: String?
        if let accountPath = item.accountPath {
            guard let account = value(at: accountPath, in: root) as? String, isPlainId(account)
            else { throw malformed(program) }
            accountId = account
        }
        guard token.count > tokenPrefix.count, token.hasPrefix(tokenPrefix) else {
            throw wrongPrefix(program)
        }
        guard let claims = jwtPayload(token), let exp = number(claims["exp"]) else {
            throw malformed(program)
        }
        let expiresAt = Date(timeIntervalSince1970: exp)
        // A token that ends within `minimumLifetime` would fail early in the run.
        guard expiresAt > now.addingTimeInterval(minimumLifetime) else { throw expired(program) }
        let auth = claims[authClaim] as? [String: Any]
        let secret: Secret
        do {
            secret = try Secret(text: token)
        } catch {
            throw malformed(program)
        }
        return Token(
            secret: secret, expiresAt: expiresAt,
            account: Account(
                accountId: accountId,
                claimAccountId: (auth?[accountClaim] as? String).flatMap(plainId),
                planType: (auth?[planClaim] as? String).flatMap(plainId)))
    }

    private static func value(at path: [String], in root: [String: Any]) -> Any? {
        var current: Any? = root
        for key in path {
            guard let object = current as? [String: Any] else { return nil }
            current = object[key]
        }
        return current
    }

    /// The payload of a JWT: three non-empty base64url parts. The signature is not checked; the
    /// payload is read only for `exp` and the account claims.
    static func jwtPayload(_ token: String) -> [String: Any]? {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, parts.allSatisfy({ !$0.isEmpty }) else { return nil }
        var text = String(parts[1]).replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while text.count % 4 != 0 { text += "=" }
        guard let data = Data(base64Encoded: text) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// A finite JSON number, not a Boolean.
    private static func number(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID()
        else { return nil }
        let double = number.doubleValue
        return double.isFinite ? double : nil
    }

    /// An id fit for a header and a file: 1 to 128 letters, digits, `-`, `_` and `.`.
    static func isPlainId(_ text: String) -> Bool {
        (1...128).contains(text.utf8.count)
            && text.utf8.allSatisfy {
                ($0 >= UInt8(ascii: "a") && $0 <= UInt8(ascii: "z"))
                    || ($0 >= UInt8(ascii: "A") && $0 <= UInt8(ascii: "Z"))
                    || ($0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9"))
                    || $0 == UInt8(ascii: "-") || $0 == UInt8(ascii: "_") || $0 == UInt8(ascii: ".")
            }
    }

    private static func plainId(_ text: String) -> String? {
        isPlainId(text) ? text : nil
    }
}
